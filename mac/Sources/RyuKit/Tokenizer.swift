/// tokenizer.rs: unigram Viterbi over the table's own vocabulary, so context
/// words always match the keys the table was counted with.
public struct Tokenizer: Sendable {
    public let vocab: Vocab

    static let maxLength = 12
    static let unknownCost: Float = 18
    static let latinExtension: Set<Unicode.Scalar> = ["+", "#", ".", "'", "&", "-"]
    /// Marks a whitespace step that the backtrace drops.
    static let space = UInt32.max

    public struct Token: Equatable, Sendable {
        /// Scalar offsets into the normalised text.
        public let start: Int
        public let end: Int
        public let id: UInt32?
    }

    public init(vocab: Vocab) { self.vocab = vocab }

    public func ids(_ text: String) -> [UInt32?] { tokens(text).map(\.id) }

    public func tokens(_ text: String) -> [Token] {
        let chars = Array(normalize(text).unicodeScalars)
        let n = chars.count
        guard n > 0 else { return [] }
        var best = [Float](repeating: .infinity, count: n + 1)
        var from = [Int](repeating: 0, count: n + 1)
        var ids = [UInt32?](repeating: nil, count: n + 1)
        best[0] = 0
        func relax(_ start: Int, _ end: Int, _ cost: Float, _ id: UInt32?) {
            let total = best[start] + cost
            if total < best[end] {
                best[end] = total
                from[end] = start
                ids[end] = id
            }
        }
        for start in 0..<n {
            guard best[start].isFinite else { continue }
            let first = chars[start]
            if isWhitespace(first) {
                relax(start, start + 1, 0, Self.space)
                continue
            }
            if isLatin(first) {
                // Never split inside an English word.
                var end = start + 1
                while end < n, isLatin(chars[end]) { end += 1 }
                var key = String(String.UnicodeScalarView(chars[start..<end]))
                var id = vocab.get(key)
                var extended = end
                while extended < n, extended - start < 24,
                      isLatin(chars[extended]) || Self.latinExtension.contains(chars[extended]) {
                    key.unicodeScalars.append(chars[extended])
                    extended += 1
                    if let longer = vocab.get(key) {
                        id = longer
                        end = extended
                    }
                }
                relax(start, end, id.map(vocab.cost) ?? Self.unknownCost, id)
                continue
            }
            var limit = start
            while limit < n, limit - start < Self.maxLength, !isLatin(chars[limit]), !isWhitespace(chars[limit]) {
                limit += 1
            }
            vocab.surfaces.prefixes(of: chars[start..<limit], limit: Self.maxLength) { length, index in
                relax(start, start + length, vocab.cost(UInt32(index)), UInt32(index))
            }
            var end = start + 1
            if isKatakana(first) {
                while end < n, isKatakana(chars[end]) { end += 1 }
            }
            relax(start, end, Self.unknownCost + Float(end - start), nil)
        }
        var out: [Token] = []
        var end = n
        while end > 0 {
            let begin = from[end]
            if ids[end] != Self.space { out.append(Token(start: begin, end: end, id: ids[end])) }
            end = begin
        }
        return out.reversed()
    }
}
