import Foundation

/// record.rs `span`: the candidate pool and homophone slots for one reading.
/// Up to eight whole-reading conversions; for the best one, at most four
/// content words (2–8 kana) get their same-reading, same-POS homophones as a
/// slot, and each single substitution joins the pool.
public struct Span: Sendable {
    public var reading: String
    /// Whole-reading conversions in dictionary order.
    public var ordinary: [String]
    public var pool: [Candidate]
    public var slots: [Slot]
}

extension MozcDictionary {
    static let candidates = 8
    static let slotLookups = 4
    static let alternatives = 8

    @inline(__always) static func value(_ cost: Int32) -> Float { -Float(cost) / costPerNat }

    static func word(_ node: Node) -> Word { Word(surface: node.surface, reading: node.reading, value: value(node.cost)) }

    static func hasKanji(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || $0 == "々" }
    }

    /// Stand-in for MoodConversion.isTopical: a self-standing content word in kanji.
    func topical(_ node: Node) -> Bool {
        let (pos1, pos2) = pos(node.lid)
        let content: Bool
        switch pos1 {
        case "名詞": content = !["非自立", "代名詞", "数", "接尾"].contains(pos2)
        case "動詞", "形容詞": content = pos2 == "自立"
        default: content = false
        }
        return content && Self.hasKanji(node.surface)
    }

    /// `user`: registered words, which join the lattice and the slots.
    public func span(_ reading: String, user: UserWords = .empty) -> Span {
        let paths = convert(reading, limit: Self.candidates, user: user)
        let ordinary = paths.map(\.text)
        var pool = paths.map { Candidate(text: $0.text, words: $0.nodes.map(Self.word), value: Self.value($0.cost)) }
        var slots: [[Node]] = []
        if let best = paths.first, best.nodes.count <= 24 {
            var lookups = 0
            for node in best.nodes {
                var alternatives = [node]
                let length = node.reading.unicodeScalars.count
                if lookups < Self.slotLookups, (2...8).contains(length), topical(node) {
                    lookups += 1
                    for entry in lookup(node.reading) {
                        if alternatives.count >= Self.alternatives { break }
                        if entry.lid == node.lid, entry.rid == node.rid,
                           !alternatives.contains(where: { $0.surface == entry.surface }) {
                            alternatives.append(Node(surface: entry.surface, reading: node.reading,
                                                     lid: entry.lid, rid: entry.rid, cost: Int32(entry.cost)))
                        }
                    }
                    for word in user.entries(node.reading) {
                        if alternatives.count >= Self.alternatives { break }
                        let id = id(for: word.pos)
                        if id == node.lid, id == node.rid, !alternatives.contains(where: { $0.surface == word.surface }) {
                            alternatives.append(Node(surface: word.surface, reading: node.reading,
                                                     lid: id, rid: id, cost: userCost(node.reading)))
                        }
                    }
                }
                slots.append(alternatives)
            }
            if slots.allSatisfy({ $0.count < 2 }) { slots = [] }
            let head = Self.value(best.cost)
            var seen = ordinary
            for (position, slot) in slots.enumerated() {
                for alternative in slot.dropFirst() {
                    var words = slots.map { $0[0] }
                    words[position] = alternative
                    let text = words.map(\.surface).joined()
                    if seen.contains(text) { continue }
                    seen.append(text)
                    pool.append(Candidate(text: text, words: words.map(Self.word),
                                          value: head + Self.value(alternative.cost) - Self.value(slot[0].cost)))
                }
            }
        }
        return Span(reading: reading, ordinary: ordinary, pool: pool,
                    slots: slots.map { Slot($0.map(Self.word)) })
    }
}

/// The whole engine: dictionary candidates ranked by the pair table using the
/// text around the cursor. Without a table, the dictionary order stands.
/// With a user model, its residuals take part in every conversion and
/// `learn` adds to them. With a user dictionary, registered words join the
/// lattice, and one whose reading is the whole reading comes first.
public final class Converter: Sendable {
    public let dictionary: MozcDictionary
    public let scorer: Scorer?
    public let user: UserModel?
    public let userDictionary: UserDictionary?

    public init(dictionary: MozcDictionary, scorer: Scorer?, user: UserModel? = nil,
                userDictionary: UserDictionary? = nil) {
        self.dictionary = dictionary
        self.scorer = scorer
        self.user = user
        self.userDictionary = userDictionary
    }

    public convenience init(dictionary: URL, table: URL?, params: URL?) throws {
        let scorer = try table.map { try Scorer(table: PairTable(contentsOf: $0), params: params.map(Params.load) ?? Params()) }
        try self.init(dictionary: MozcDictionary(contentsOf: dictionary), scorer: scorer)
    }

    /// Ranked whole-reading candidates.
    public func convert(_ reading: String, left: String = "", right: String = "") -> [String] {
        convert(readings: [reading], left: left, right: right)
    }

    /// Candidates for keys that may mean several readings (hannei: はんねい or
    /// はんえい). The reading whose best path the dictionary finds cheapest
    /// (with the user's word preferences) comes first; the others' candidates follow.
    /// Words registered with one of the readings as a whole come first, in
    /// the order registered.
    public func convert(readings: [String], left: String = "", right: String = "") -> [String] {
        let ranking = Ranking(self, left: left, right: right)
        let ranked = ranked(readings, ranking).flatMap { $0.order.map(\.text) }
        let registered = readings.flatMap { ranking.words.entries($0).map(\.surface) }
        return (registered + ranked).uniqued()
    }

    /// One conversion's scorer (with a snapshot of the user's residuals) and context.
    struct Ranking {
        let scorer: Scorer?
        let weights: UserWeights
        let words: UserWords
        let context: Context?

        init(_ converter: Converter, left: String, right: String) {
            weights = converter.user?.snapshot ?? UserWeights()
            words = converter.userDictionary?.snapshot ?? .empty
            var scorer = converter.scorer
            scorer?.user = weights
            self.scorer = scorer
            context = scorer?.context(left: left, right: right)
        }
    }

    /// Each reading's pool (with the joint choice) in rank order, readings ordered.
    func ranked(_ readings: [String], _ ranking: Ranking) -> [(span: Span, order: [Candidate])] {
        let spans = readings.map { prefer(dictionary.span($0, user: ranking.words), ranking.weights) }
        let value = { (span: Span) in span.pool.first?.value ?? -.infinity }
        let order = spans.indices.sorted { a, b in
            value(spans[a]) != value(spans[b]) ? value(spans[a]) > value(spans[b]) : a < b
        }
        return order.map { index in
            let span = spans[index]
            guard let scorer = ranking.scorer, let context = ranking.context, !span.pool.isEmpty else {
                // Without a table only the lattice's own paths are offered.
                let ordinary = Set(span.ordinary)
                return (span, span.pool.filter { ordinary.contains($0.text) })
            }
            let (pool, order) = scorer.convertPool(pool: span.pool, slots: span.slots, context: context)
            return (span, order.map { pool[$0] })
        }
    }

    /// The user's word preferences added to the pool and slot values; the
    /// pool is then ordered by value, so a preferred candidate leads.
    func prefer(_ span: Span, _ weights: UserWeights) -> Span {
        guard !weights.words.isEmpty else { return span }
        var span = span
        var changed = false
        for index in span.pool.indices {
            let bias = span.pool[index].words.reduce(Float(0)) { $0 + weights.bias($1) }
            if bias != 0 {
                changed = true
                span.pool[index].value += bias
                for word in span.pool[index].words.indices { span.pool[index].words[word].value += weights.bias(span.pool[index].words[word]) }
            }
        }
        for slot in span.slots.indices {
            for alternative in span.slots[slot].alternatives.indices {
                span.slots[slot].alternatives[alternative].value += weights.bias(span.slots[slot].alternatives[alternative])
            }
        }
        if changed {
            let order = descending(span.pool.map(\.value))
            span.pool = order.map { span.pool[$0] }
            let ordinary = Set(span.ordinary)
            span.ordinary = span.pool.map(\.text).filter(ordinary.contains)
        }
        return span
    }

    /// Learn from a correction: `chosen` was committed where `shown` came
    /// first. Words that differ get a preference; when both candidates come
    /// from the same reading, the pairs behind them move as in `ryu fit`.
    /// Repeats until `chosen` comes first here or the rounds run out.
    /// Returns whether it comes first; false also when it cannot be learned
    /// (kana, katakana or English that no reading's pool holds).
    @discardableResult
    public func learn(readings: [String], left: String = "", right: String = "", shown: String, chosen: String) -> Bool {
        guard let user, chosen != shown else { return false }
        let params = user.params
        for _ in 0..<params.rounds {
            let ranking = Ranking(self, left: left, right: right)
            let spans = ranked(readings, ranking)
            guard let first = spans.lazy.compactMap(\.order.first).first else { return false }
            if first.text == chosen { return true }
            guard let gold = spans.firstIndex(where: { $0.order.contains { $0.text == chosen } }) else { return false }
            let rival = spans.firstIndex { $0.order.first?.text == first.text } ?? 0
            let wanted = spans[gold].order.first { $0.text == chosen }!
            var pairs: [UInt64: Float] = [:]
            var outside = Set<UInt64>()
            if gold == rival, let scorer = ranking.scorer, let context = ranking.context {
                for (sign, candidate) in [(Float(1), wanted), (-1, first)] {
                    for pair in scorer.candidatePairs(candidate, context) {
                        let key = UserWeights.pack(pair.a, pair.b, pair.k)
                        pairs[key, default: 0] += sign * params.rate * scorer.params.multipliers[pair.k]
                        if pair.outside { outside.insert(key) }
                    }
                }
            }
            pairs = pairs.filter { abs($0.value) > 1e-6 }
            let step = pairs.keys.contains(where: outside.contains) ? params.wordStep : params.wordStepAlone
            var words: [String: Float] = [:]
            for word in wanted.words { words[UserWeights.key(word.reading, word.surface), default: 0] += step }
            for word in first.words { words[UserWeights.key(word.reading, word.surface), default: 0] -= step }
            words = words.filter { abs($0.value) > 1e-6 }
            guard !words.isEmpty || !pairs.isEmpty else { return false }
            user.add(pairs: pairs, words: words)
        }
        let ranking = Ranking(self, left: left, right: right)
        return ranked(readings, ranking).lazy.compactMap(\.order.first).first?.text == chosen
    }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
