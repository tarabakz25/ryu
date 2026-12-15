/// Writes `RYUPAIR1` tables (with an empty trie, which this package never
/// reads). Used by tests; the real tables come from `ryu table` / `ryu fit`.
public struct TableWriter {
    public struct Entry {
        public let surface: String
        public let cost: Float
        public let flags: UInt8
        public init(_ surface: String, cost: Float, flags: UInt8 = 0) {
            self.surface = surface; self.cost = cost; self.flags = flags
        }
    }

    let words: [Entry]
    public let scale: Float
    var pairs: [(a: UInt32, key: UInt32, value: Int8)] = []

    /// Entries are sorted by UTF-8 bytes; ids are positions in that order.
    public init(words: [Entry], scale: Float = 1.0 / 16) {
        self.words = words.sorted { Array($0.surface.utf8).lexicographicallyPrecedes(Array($1.surface.utf8)) }
        self.scale = scale
    }

    public func id(_ surface: String) -> UInt32 { UInt32(words.firstIndex { $0.surface == surface }!) }

    public mutating func add(_ a: String, _ b: String, bucket: Int, weight: Float) {
        let q = Int8((weight / scale).rounded().clamped(-127, 127))
        if q != 0 { pairs.append((id(a), id(b) << 3 | UInt32(bucket), q)) }
    }

    public func finish() -> [UInt8] {
        let pairs = pairs.sorted { ($0.a, $0.key) < ($1.a, $1.key) }
        var w = Writer()
        w.bytes("RYUPAIR1".utf8)
        w.u32(1)
        w.u32(scale.bitPattern)
        w.u32(UInt32(pairs.count))
        // Vocabulary section.
        var strings: [UInt8] = [], offsets: [UInt32] = [0]
        for word in words {
            strings.append(contentsOf: word.surface.utf8)
            offsets.append(UInt32(strings.count))
        }
        w.bytes("RYUVOCB1".utf8)
        w.u32(1)
        w.u32(UInt32(words.count))
        w.u32(UInt32(strings.count))
        offsets.forEach { w.u32($0) }
        words.forEach { w.u32($0.cost.bitPattern) }
        w.bytes(words.map(\.flags))
        w.pad4()
        w.bytes(strings)
        w.pad4()
        w.u32(0)
        // Rows over left words.
        var rows: [UInt32] = [0]
        for a in 0..<UInt32(words.count) {
            rows.append(rows.last! + UInt32(pairs.count { $0.a == a }))
        }
        rows.forEach { w.u32($0) }
        for pair in pairs { w.bytes([UInt8(pair.key & 0xFF), UInt8(pair.key >> 8 & 0xFF), UInt8(pair.key >> 16)]) }
        w.bytes(pairs.map { UInt8(bitPattern: $0.value) })
        w.seal()
        return w.data
    }
}

extension Float {
    fileprivate func clamped(_ low: Float, _ high: Float) -> Float { Swift.min(Swift.max(self, low), high) }
}
