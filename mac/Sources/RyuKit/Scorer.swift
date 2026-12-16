import Foundation

/// resolve.rs: homophone slots and whole candidates ranked by the pair table,
/// `λ Σ m[bucket(d)] · T[left, right, bucket(d)]` over words within 16 positions.
/// Arithmetic follows the Rust order so both sides choose the same candidate.

public struct Word: Equatable, Sendable {
    public var surface: String
    public var reading: String
    /// Dictionary log score; larger is more likely.
    public var value: Float
    public init(surface: String, reading: String, value: Float) {
        self.surface = surface; self.reading = reading; self.value = value
    }
}

/// One reading span and its interchangeable spellings, dictionary order first.
public struct Slot: Equatable, Sendable {
    public var alternatives: [Word]
    public init(_ alternatives: [Word]) { self.alternatives = alternatives }
}

public struct Candidate: Equatable, Sendable {
    public var text: String
    public var words: [Word]
    public var value: Float
    public init(text: String, words: [Word], value: Float) {
        self.text = text; self.words = words; self.value = value
    }
}

public struct Params: Codable, Equatable, Sendable {
    public var lambda: Float = 0.5
    public var multipliers: [Float] = [1, 1, 1, 1, 1, 1]
    public var scale: Float = 5
    public var decisive: Float = 1
    public var margin: Float = 0.1
    public var rounds: Int = 4
    public var slotOnlyRank = false
    public var kanaNeutral = false

    enum CodingKeys: String, CodingKey {
        case lambda, multipliers, scale, decisive, margin, rounds
        case slotOnlyRank = "slot_only_rank", kanaNeutral = "kana_neutral"
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lambda = try c.decode(Float.self, forKey: .lambda)
        multipliers = try c.decode([Float].self, forKey: .multipliers)
        scale = try c.decode(Float.self, forKey: .scale)
        decisive = try c.decode(Float.self, forKey: .decisive)
        margin = try c.decode(Float.self, forKey: .margin)
        rounds = try c.decode(Int.self, forKey: .rounds)
        slotOnlyRank = try c.decodeIfPresent(Bool.self, forKey: .slotOnlyRank) ?? false
        kanaNeutral = try c.decodeIfPresent(Bool.self, forKey: .kanaNeutral) ?? false
        guard multipliers.count == Bucket.count else {
            throw DecodingError.dataCorruptedError(forKey: .multipliers, in: c, debugDescription: "need 6 multipliers")
        }
    }

    public static func load(_ url: URL) throws -> Params {
        try JSONDecoder().decode(Params.self, from: Data(contentsOf: url))
    }
}

public enum Decision: Sendable { case fixed, left, right, both, mutual, undecided }

/// Tokenised surroundings: at most 16 ids on each side.
public struct Context: Sendable {
    public var left: [UInt32?]
    public var right: [UInt32?]
}

enum Bucket {
    static let count = 6
    static let maxDistance = 16

    /// 1, 2, 3, 4–5, 6–8, 9–16.
    @inline(__always) static func of(_ distance: Int) -> Int? {
        switch distance {
        case 1: 0
        case 2: 1
        case 3: 2
        case 4...5: 3
        case 6...8: 4
        case 9...16: 5
        default: nil
        }
    }
}

/// Descending by Rust's `total_cmp` (−0.0 sorts below +0.0), ties by index.
func descending(_ values: [Float]) -> [Int] {
    values.indices.sorted { a, b in
        let (x, y) = (values[a], values[b])
        if !x.isTotallyOrdered(belowOrEqualTo: y) { return true }
        if !y.isTotallyOrdered(belowOrEqualTo: x) { return false }
        return a < b
    }
}

func leader(_ values: [Float]) -> (index: Int, gap: Float) {
    let order = descending(values)
    let gap = order.count > 1 ? values[order[0]] - values[order[1]] : .infinity
    return (order[0], gap)
}

func softmax(_ values: [Float]) -> [Float] {
    let peak = values.reduce(-Float.infinity) { max($0, $1) }
    let powers = values.map { exp($0 - peak) }
    let sum = powers.reduce(Float(0), +)
    return powers.map { $0 / sum }
}

public struct Scorer: Sendable {
    public let table: PairTable
    public let tokenizer: Tokenizer
    public var params: Params
    /// The user's learned residuals; empty leaves every score as the table gives it.
    public var user = UserWeights()

    public init(table: PairTable, params: Params) {
        self.table = table
        self.tokenizer = Tokenizer(vocab: table.vocab)
        self.params = params
    }

    public func context(left: String, right: String) -> Context {
        var left = tokenizer.ids(left)
        if left.count > Bucket.maxDistance { left.removeFirst(left.count - Bucket.maxDistance) }
        var right = tokenizer.ids(right)
        if right.count > Bucket.maxDistance { right.removeLast(right.count - Bucket.maxDistance) }
        return Context(left: left, right: right)
    }

    /// A whole dictionary word as one table id, if the vocabulary has it.
    public func wordID(_ surface: String) -> UInt32? {
        if let id = table.vocab.get(normalize(surface)) { return id }
        let tokens = tokenizer.tokens(surface)
        return tokens.count == 1 ? tokens[0].id : nil
    }

    /// Positions a fixed word occupies: itself if known, else its segments.
    func wordIDs(_ surface: String) -> [UInt32?] {
        if let id = table.vocab.get(normalize(surface)) { return [id] }
        return tokenizer.ids(surface)
    }

    @inline(__always) func pair(_ a: UInt32, _ b: UInt32, _ distance: Int) -> Float {
        guard let k = Bucket.of(distance) else { return 0 }
        if !user.pairs.isEmpty, let extra = user.pair(a, b, k) {
            return params.multipliers[k] * (table.get(a, b, k) + extra)
        }
        return params.multipliers[k] * table.get(a, b, k)
    }

    private enum Cell { case word(UInt32?), slot(Int) }

    /// Choose one alternative per slot. Slots settled by one side alone are
    /// fixed first; the rest estimate each other forwards then backwards.
    public func resolve(_ slots: [Slot], _ context: Context) -> [(index: Int, decision: Decision)] {
        var cells: [Cell] = context.left.map { .word($0) }
        var position = [Int](repeating: .max, count: slots.count)
        var ids = [[UInt32?]](repeating: [], count: slots.count)
        var result: [(index: Int, decision: Decision)] = []
        for (index, slot) in slots.enumerated() {
            if slot.alternatives.count < 2 {
                if let word = slot.alternatives.first {
                    cells.append(contentsOf: wordIDs(word.surface).map { .word($0) })
                }
                result.append((0, .fixed))
            } else {
                position[index] = cells.count
                cells.append(.slot(index))
                ids[index] = slot.alternatives.map { wordID($0.surface) }
                result.append((0, .undecided))
            }
        }
        cells.append(contentsOf: context.right.map { .word($0) })
        var beliefs: [[Float]] = slots.map {
            $0.alternatives.count < 2 ? [1] : [Float](repeating: 0, count: $0.alternatives.count)
        }

        func evidence(_ beliefs: [[Float]], _ p: Int, _ x: UInt32, left: Bool) -> Float {
            let range = left ? max(p - Bucket.maxDistance, 0)..<p : (p + 1)..<min(p + 1 + Bucket.maxDistance, cells.count)
            var total: Float = 0
            for q in range {
                let distance = abs(p - q)
                func score(_ y: UInt32) -> Float { left ? pair(y, x, distance) : pair(x, y, distance) }
                switch cells[q] {
                case .word(let y?): total += score(y)
                case .word(nil): break
                case .slot(let t):
                    for (alternative, belief) in beliefs[t].enumerated() where belief > 0.01 {
                        if let y = ids[t][alternative] { total += belief * score(y) }
                    }
                }
            }
            return total
        }
        func utilities(_ beliefs: [[Float]], _ slot: Int, left: Bool, right: Bool) -> ([Float], Bool) {
            let alternatives = slots[slot].alternatives
            let best = alternatives.reduce(-Float.infinity) { max($0, $1.value) }
            var present = false
            let values = alternatives.enumerated().map { index, word -> Float in
                var utility = -max(best - word.value, 0) / params.scale
                if let x = ids[slot][index] {
                    var found: Float = 0
                    if left { found += evidence(beliefs, position[slot], x, left: true) }
                    if right { found += evidence(beliefs, position[slot], x, left: false) }
                    present = present || found != 0
                    utility += params.lambda * found
                }
                return utility
            }
            return (values, present)
        }

        for slot in slots.indices where result[slot].decision == .undecided {
            let (fromLeft, leftPresent) = utilities(beliefs, slot, left: true, right: false)
            let (fromRight, rightPresent) = utilities(beliefs, slot, left: false, right: true)
            let (leftIndex, leftGap) = leader(fromLeft)
            let (rightIndex, rightGap) = leader(fromRight)
            let leftDecides = leftPresent && leftGap >= params.decisive
            let rightDecides = rightPresent && rightGap >= params.decisive
            switch (leftDecides, rightDecides) {
            case (true, true) where leftIndex == rightIndex: result[slot] = (leftIndex, .both)
            case (true, false): result[slot] = (leftIndex, .left)
            case (false, true): result[slot] = (rightIndex, .right)
            default: continue
            }
            beliefs[slot][result[slot].index] = 1
        }
        let unresolved = slots.indices.filter { result[$0].decision == .undecided }
        if unresolved.isEmpty { return result }
        for slot in unresolved {
            beliefs[slot] = softmax(utilities(beliefs, slot, left: false, right: false).0)
        }
        for _ in 0..<params.rounds {
            let previous = beliefs
            for order in [unresolved, unresolved.reversed()] {
                for slot in order {
                    beliefs[slot] = softmax(utilities(beliefs, slot, left: true, right: true).0)
                }
            }
            var change: Float = 0
            for slot in unresolved {
                for (a, b) in zip(beliefs[slot], previous[slot]) { change = max(change, abs(a - b)) }
            }
            if change < 0.01 { break }
        }
        for slot in unresolved {
            let (values, _) = utilities(beliefs, slot, left: true, right: true)
            let (best, gap) = leader(values)
            // Without a clear winner the dictionary's own order stands.
            let clear = best == 0 ? gap > params.margin : values[best] - values[0] > params.margin
            if clear { result[slot] = (best, .mutual) }
        }
        return result
    }

    static func isKana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x3041...0x3096).contains($0.value) || $0 == "ー" }
    }

    /// Table score of whole candidates plus the dictionary prior; with
    /// `focus`, a pair counts only when one candidate-side word is in it.
    public func candidateScores(_ candidates: [Candidate], _ context: Context, focus: Set<UInt32>? = nil) -> [Float] {
        func focused(_ id: UInt32, _ inside: Bool) -> Bool { inside && (focus?.contains(id) ?? true) }
        var kanaReadings = Set<String>()
        if params.kanaNeutral {
            for word in candidates.flatMap(\.words) where Self.isKana(word.surface) && word.surface == word.reading {
                kanaReadings.insert(word.reading)
            }
        }
        let best = candidates.reduce(-Float.infinity) { max($0, $1.value) }
        return candidates.map { candidate in
            var cells = context.left
            let begin = cells.count
            for word in candidate.words {
                let neutral = !kanaReadings.isEmpty && !Self.isKana(word.surface) && kanaReadings.contains(word.reading)
                let ids = wordIDs(word.surface)
                cells.append(contentsOf: neutral ? ids.map { _ in nil } : ids)
            }
            if candidate.words.isEmpty { cells.append(contentsOf: tokenizer.ids(candidate.text)) }
            let end = cells.count
            cells.append(contentsOf: context.right)
            var evidence: Float = 0
            for r in begin..<cells.count {
                guard let b = cells[r] else { continue }
                for q in max(r - Bucket.maxDistance, 0)..<r {
                    // Pairs entirely inside the context are the same for every candidate.
                    if q < begin && r >= end { continue }
                    if let a = cells[q], focused(a, q >= begin && q < end) || focused(b, r < end) {
                        evidence += pair(a, b, r - q)
                    }
                }
            }
            return -max(best - candidate.value, 0) / params.scale + params.lambda * evidence
        }
    }

    /// Stable order of whole candidates; the dictionary's first stays first
    /// unless another beats it by more than `margin`.
    public func rank(_ candidates: [Candidate], _ context: Context, focus: Set<UInt32>? = nil) -> [Int] {
        guard candidates.count >= 2 else { return Array(candidates.indices) }
        let scores = candidateScores(candidates, context, focus: focus)
        var order = descending(scores)
        if order[0] != 0, scores[order[0]] - scores[0] <= params.margin {
            order.removeAll { $0 == 0 }
            order.insert(0, at: 0)
        }
        return order
    }

    /// Pairs (a, b, bucket) behind a candidate's table evidence, as
    /// `candidateScores` counts them (resolve.rs `candidate_pairs`);
    /// `outside`: one of the two is a context word.
    public func candidatePairs(_ candidate: Candidate, _ context: Context) -> [(a: UInt32, b: UInt32, k: Int, outside: Bool)] {
        var cells = context.left
        let begin = cells.count
        for word in candidate.words { cells.append(contentsOf: wordIDs(word.surface)) }
        if candidate.words.isEmpty { cells.append(contentsOf: tokenizer.ids(candidate.text)) }
        let end = cells.count
        cells.append(contentsOf: context.right)
        var pairs: [(a: UInt32, b: UInt32, k: Int, outside: Bool)] = []
        for r in begin..<cells.count {
            guard let b = cells[r] else { continue }
            for q in max(r - Bucket.maxDistance, 0)..<r {
                if q < begin && r >= end { continue }
                if let a = cells[q], let k = Bucket.of(r - q) { pairs.append((a, b, k, q < begin || r >= end)) }
            }
        }
        return pairs
    }

    /// MoodConversion.rank for one span: resolve the slots, add the jointly
    /// chosen sentence to the pool if new, then order the pool.
    public func convert(pool: [Candidate], slots: [Slot], context: Context) -> [String] {
        let (pool, order) = convertPool(pool: pool, slots: slots, context: context)
        return order.map { pool[$0].text }
    }

    /// As `convert`, returning the pool (with the joint choice added) and its order.
    public func convertPool(pool: [Candidate], slots: [Slot], context: Context) -> (pool: [Candidate], order: [Int]) {
        var pool = pool
        if !slots.isEmpty {
            let decisions = resolve(slots, context)
            let words = zip(slots, decisions).map { $0.alternatives[$1.index] }
            let text = words.map(\.surface).joined()
            if !pool.contains(where: { $0.text == text }), let best = pool.first {
                var change: Float = 0
                for (slot, word) in zip(slots, words) { change += word.value - slot.alternatives[0].value }
                pool.append(Candidate(text: text, words: words, value: best.value + change))
            }
        }
        var focus: Set<UInt32>?
        if params.slotOnlyRank {
            focus = Set(slots.filter { $0.alternatives.count > 1 }.flatMap { $0.alternatives.compactMap { wordID($0.surface) } })
        }
        return (pool, rank(pool, context, focus: focus))
    }
}
