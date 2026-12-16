import Foundation

/// English words the composer may leave as typed.
///
/// `words` are matched in lowercase. `terms` also give the spelling to show
/// when the word is typed in lowercase (react → React, nextjs → Next.js).
public final class EnglishLexicon: Sendable {
    private let words: Set<String>
    private let spellings: [String: String]
    let longest: Int

    public init(words: some Sequence<String>, terms: some Sequence<String> = [String]()) {
        var set = Set<String>()
        var spellings: [String: String] = [:]
        for word in words {
            let key = Self.key(word)
            if key.count >= 2 { set.insert(key) }
        }
        for term in terms {
            let key = Self.key(term)
            guard key.count >= 2 else { continue }
            set.insert(key)
            spellings[key] = term
        }
        self.words = set
        self.spellings = spellings
        longest = set.map(\.count).max() ?? 0
    }

    /// `frequency`: one word per line, first tab-separated column (english-frequency.tsv).
    /// `terms`: one spelling per line. Lines starting with # are comments.
    public convenience init(frequency: URL?, terms: URL?) throws {
        try self.init(words: frequency.map(Self.lines) ?? [], terms: terms.map(Self.lines) ?? [])
    }

    static func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { line in
                let field = line.split(separator: "\t", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) }
                guard let field, !field.isEmpty, !field.hasPrefix("#") else { return nil }
                return field
            }
    }

    /// Lowercase letters and digits: the form words are matched in.
    static func key(_ text: String) -> String {
        String(text.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }

    static func isWordKey(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }

    /// The text to show for typed `keys`, or nil when they are not a word.
    /// Keys typed with capitals stay as typed.
    public func spelling(_ keys: String) -> String? {
        guard keys.count >= 2, keys.first?.isLetter == true, keys.allSatisfy(Self.isWordKey) else { return nil }
        let key = keys.lowercased()
        guard words.contains(key) else { return nil }
        if keys.contains(where: \.isUppercase) { return keys }
        return spellings[key] ?? keys
    }

    /// A part of the typed keys: an English word, or romaji.
    public enum Piece: Equatable, Sendable {
        case english(String)
        case romaji(RomajiBuffer)
    }

    /// Longer words cost a little less, so swiftuide reads SwiftUI + で, not Swift + ういで.
    static func wordCost(_ length: Int, capital: Bool) -> Double {
        (capital ? -1.0 : 1.0) - 0.01 * Double(length)
    }
    static let romajiCost = 0.5
    /// Per letter that romaji leaves unconverted (the c of れあct).
    static let strayCost = 10.0

    /// Splits typed keys into English words and romaji, or nil when the best
    /// split is all romaji.
    ///
    /// A word only wins where romaji would leave letters it cannot convert:
    /// react (れあct) and gitde (ぎtで) take English, while made (まで) and
    /// hatesuto (はてすと) stay romaji. A word typed with a capital first
    /// letter is always English (claudeCode → Claude + Code). With `final` false the keys at the end
    /// are still being typed, so they are not counted against romaji.
    /// `style` is what `, . ! ?` become in the romaji pieces.
    public func split(_ keys: String, final: Bool, style: SymbolStyle = .standard) -> [Piece]? {
        let chars = Array(keys)
        let n = chars.count
        guard n >= 2, chars.contains(where: { $0.isASCII && $0.isLetter }) else { return nil }
        // wordEnds[k]: ends j of words that start at k.
        var wordEnds = [[Int]](repeating: [], count: n)
        var anyWord = false
        for start in 0..<n where chars[start].isASCII && chars[start].isLetter {
            var end = start
            while end < n, end - start < longest, Self.isWordKey(chars[end]) {
                end += 1
                if end - start >= 2, words.contains(String(chars[start..<end]).lowercased()) {
                    wordEnds[start].append(end)
                    anyWord = true
                }
            }
        }
        guard anyWord else { return nil }

        func romaji(_ from: Int, _ to: Int) -> RomajiBuffer {
            var buffer = RomajiBuffer(style: style)
            buffer.type(String(chars[from..<to]))
            if to < n || final { buffer.flush() }
            return buffer
        }
        func cost(_ buffer: RomajiBuffer) -> Double {
            let stray = buffer.units.filter { unit in unit.kana.allSatisfy { $0.isASCII && $0.isLetter } }.count
            return Self.romajiCost + Double(stray) * Self.strayCost
        }

        // best[j]: cheapest cover of chars[0..<j] that ends with a word (or j = 0).
        var best = [Double](repeating: .infinity, count: n + 1)
        // How best[j] was reached: previous position and where the word starts.
        var from = [(previous: Int, word: Int)](repeating: (0, 0), count: n + 1)
        best[0] = 0
        var total = Double.infinity
        var tail = -1  // start of the romaji that ends the best split; -1: it ends with a word
        for i in 0...n where best[i] < .infinity {
            func relax(_ end: Int, _ value: Double, _ word: Int) {
                if value < best[end] { best[end] = value; from[end] = (i, word) }
            }
            if i == n {
                if best[n] < total { total = best[n]; tail = -1 }
                continue
            }
            func wordCost(_ start: Int, _ end: Int) -> Double {
                Self.wordCost(end - start, capital: chars[start].isUppercase)
            }
            for end in wordEnds[i] { relax(end, best[i] + wordCost(i, end), i) }
            for word in (i + 1)..<n where !wordEnds[word].isEmpty {
                let value = best[i] + cost(romaji(i, word))
                for end in wordEnds[word] { relax(end, value + wordCost(word, end), word) }
            }
            let ending = best[i] + cost(romaji(i, n))
            if ending < total { total = ending; tail = i }
        }

        var pieces: [Piece] = []
        var position = n
        if tail >= 0 {
            pieces.append(.romaji(romaji(tail, n)))
            position = tail
        }
        guard position > 0 else { return nil }  // all romaji
        while position > 0 {
            let (previous, word) = from[position]
            pieces.append(.english(spelling(String(chars[word..<position])) ?? String(chars[word..<position])))
            if word > previous { pieces.append(.romaji(romaji(previous, word))) }
            position = previous
        }
        return pieces.reversed()
    }
}
