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

    public func span(_ reading: String) -> Span {
        let paths = convert(reading, limit: Self.candidates)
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
public final class Converter: Sendable {
    public let dictionary: MozcDictionary
    public let scorer: Scorer?

    public init(dictionary: MozcDictionary, scorer: Scorer?) {
        self.dictionary = dictionary
        self.scorer = scorer
    }

    public convenience init(dictionary: URL, table: URL?, params: URL?) throws {
        let scorer = try table.map { try Scorer(table: PairTable(contentsOf: $0), params: params.map(Params.load) ?? Params()) }
        try self.init(dictionary: MozcDictionary(contentsOf: dictionary), scorer: scorer)
    }

    /// Ranked whole-reading candidates.
    public func convert(_ reading: String, left: String = "", right: String = "") -> [String] {
        rank(dictionary.span(reading), left: left, right: right)
    }

    /// Candidates for keys that may mean several readings (hannei: はんねい or
    /// はんえい). The reading whose best path the dictionary finds cheapest
    /// comes first; the others' candidates follow.
    public func convert(readings: [String], left: String = "", right: String = "") -> [String] {
        guard readings.count > 1 else { return convert(readings.first ?? "", left: left, right: right) }
        let spans = readings.map(dictionary.span)
        let value = { (span: Span) in span.pool.first?.value ?? -.infinity }
        let order = spans.indices.sorted { a, b in
            value(spans[a]) != value(spans[b]) ? value(spans[a]) > value(spans[b]) : a < b
        }
        var out: [String] = []
        for index in order {
            for candidate in rank(spans[index], left: left, right: right) where !out.contains(candidate) {
                out.append(candidate)
            }
        }
        return out
    }

    private func rank(_ span: Span, left: String, right: String) -> [String] {
        guard let scorer, !span.pool.isEmpty else { return span.ordinary }
        return scorer.convert(pool: span.pool, slots: span.slots, context: scorer.context(left: left, right: right))
    }
}
