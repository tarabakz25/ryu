/// lattice.rs `convert`: a lattice over the reading, Viterbi forward costs,
/// then exact N-best by backward A* (forward costs are the heuristic).
/// Node and state numbering follow the Rust code so ties break the same way.

public struct Node: Equatable, Sendable {
    public var surface: String
    public var reading: String
    public var lid: UInt16
    public var rid: UInt16
    public var cost: Int32
}

/// A whole-reading conversion and its total cost (words + connections).
public struct Conversion: Sendable {
    public var nodes: [Node]
    public var cost: Int32
    public var text: String { nodes.map(\.surface).joined() }
}

extension MozcDictionary {
    /// Mozc costs are about 500 × −ln p.
    public static let costPerNat: Float = 500
    static let maxWordChars = 24
    static let unknownCost: Int32 = 12000

    /// Up to `limit` distinct whole-reading conversions, cheapest first.
    /// `user`'s registered words join the lattice after the dictionary's
    /// words at each position; with none, the lattice is exactly lattice.rs's.
    public func convert(_ reading: String, limit: Int, user: UserWords = .empty) -> [Conversion] {
        let chars = Array(reading.unicodeScalars)
        let n = chars.count
        guard n > 0 else { return [] }
        // Lattice nodes; `entry` is -1 for an unknown single character or a
        // registered word, which carries its own `surface`.
        struct LatticeNode {
            let start: Int; let end: Int; let entry: Int; let lid: UInt16; let rid: UInt16; let cost: Int32
            var surface: String? = nil
        }
        var nodes: [LatticeNode] = []
        var ends = [[Int]](repeating: [], count: n + 1)
        for start in 0..<n {
            var found = false
            prefixes(of: chars[start...], limit: Self.maxWordChars) { length, range in
                for entry in range {
                    found = true
                    ends[start + length].append(nodes.count)
                    nodes.append(LatticeNode(start: start, end: start + length, entry: entry,
                                             lid: lid(entry), rid: rid(entry), cost: Int32(cost(entry))))
                }
            }
            if !user.isEmpty {
                for length in 1...min(user.longest, n - start) {
                    let reading = String(String.UnicodeScalarView(chars[start..<(start + length)]))
                    let entries = user.entries(reading)
                    if entries.isEmpty { continue }
                    let cost = userCost(reading)
                    for word in entries {
                        found = true
                        let id = id(for: word.pos)
                        ends[start + length].append(nodes.count)
                        nodes.append(LatticeNode(start: start, end: start + length, entry: -1,
                                                 lid: id, rid: id, cost: cost, surface: word.surface))
                    }
                }
            }
            if !found {
                ends[start + 1].append(nodes.count)
                nodes.append(LatticeNode(start: start, end: start + 1, entry: -1,
                                         lid: unknownID, rid: unknownID, cost: Self.unknownCost))
            }
        }
        // Forward: best cost from BOS through each node (inclusive). Nodes are
        // already in start order.
        var forward = [Int32](repeating: .max, count: nodes.count)
        for i in nodes.indices {
            let node = nodes[i]
            var best = Int32.max
            if node.start == 0 {
                best = connection(0, node.lid)
            } else {
                for p in ends[node.start] where forward[p] != .max {
                    best = min(best, forward[p] + connection(nodes[p].rid, node.lid))
                }
            }
            if best != .max { forward[i] = best + node.cost }
        }

        struct State { let f: Int32; let g: Int32; let node: Int; let next: Int?; let complete: Bool }
        var states: [State] = []
        var heap = MinHeap()
        for i in ends[n] where forward[i] != .max {
            let g = connection(nodes[i].rid, 0) + nodes[i].cost
            let f = forward[i] + g - nodes[i].cost
            heap.push(f, states.count)
            states.append(State(f: f, g: g, node: i, next: nil, complete: false))
        }
        func materialize(_ index: Int) -> Node {
            let node = nodes[index]
            let reading = String(String.UnicodeScalarView(chars[node.start..<node.end]))
            let surface = node.surface ?? (node.entry >= 0 ? self.surface(node.entry) : reading)
            return Node(surface: surface, reading: reading, lid: node.lid, rid: node.rid, cost: node.cost)
        }
        var out: [Conversion] = []
        var seen = Set<String>()
        var pops = 0
        while let s = heap.pop() {
            pops += 1
            if pops > 50_000 || out.count >= limit { break }
            let state = states[s]
            if state.complete {
                var path: [Node] = []
                var cursor: Int? = s
                while let c = cursor {
                    path.append(materialize(states[c].node))
                    cursor = states[c].next
                }
                let conversion = Conversion(nodes: path, cost: state.f)
                if seen.insert(conversion.text).inserted { out.append(conversion) }
                continue
            }
            let current = nodes[state.node]
            if current.start == 0 {
                let total = state.g + connection(0, current.lid)
                heap.push(total, states.count)
                states.append(State(f: total, g: total, node: state.node, next: state.next, complete: true))
                continue
            }
            for p in ends[current.start] where forward[p] != .max {
                let previous = nodes[p]
                let g2 = state.g + connection(previous.rid, current.lid) + previous.cost
                let f = forward[p] + g2 - previous.cost
                heap.push(f, states.count)
                states.append(State(f: f, g: g2, node: p, next: s, complete: false))
            }
        }
        return out
    }
}

/// Binary min-heap of (priority, state), ties by the smaller state index,
/// matching the Rust `Item` ordering.
struct MinHeap {
    private var items: [(Int32, Int)] = []

    @inline(__always) private static func less(_ a: (Int32, Int), _ b: (Int32, Int)) -> Bool {
        a.0 != b.0 ? a.0 < b.0 : a.1 < b.1
    }

    mutating func push(_ priority: Int32, _ value: Int) {
        items.append((priority, value))
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard Self.less(items[child], items[parent]) else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Int? {
        guard let top = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var parent = 0
            while true {
                let left = 2 * parent + 1, right = left + 1
                var smallest = parent
                if left < items.count, Self.less(items[left], items[smallest]) { smallest = left }
                if right < items.count, Self.less(items[right], items[smallest]) { smallest = right }
                if smallest == parent { break }
                items.swapAt(parent, smallest)
                parent = smallest
            }
        }
        return top.1
    }
}
