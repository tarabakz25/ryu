import Foundation

/// Parts of speech a registered word may take, named as Google 日本語入力 and
/// Mozc name them in their dictionary files. Words that conjugate (verbs,
/// adjectives) are left out: the lattice could only place them uninflected.
public enum UserPOS: String, CaseIterable, Sendable, Codable {
    case noun = "名詞"
    case abbreviation = "短縮よみ"
    case properNoun = "固有名詞"
    case person = "人名"
    case familyName = "姓"
    case givenName = "名"
    case organization = "組織"
    case place = "地名"
    case suruNoun = "名詞サ変"
    case adjectivalNoun = "名詞形動"
    case interjection = "感動詞"
    case symbol = "記号"
    case emoticon = "顔文字"

    /// The Mozc `id.def` id, and its first two fields to check it against.
    var mozc: (id: UInt16, pos1: String, pos2: String) {
        switch self {
        case .noun, .abbreviation: (1851, "名詞", "一般")
        case .properNoun: (1920, "名詞", "固有名詞")
        case .person: (1921, "名詞", "固有名詞")
        case .familyName: (1923, "名詞", "固有名詞")
        case .givenName: (1922, "名詞", "固有名詞")
        case .organization: (1929, "名詞", "固有名詞")
        case .place: (1924, "名詞", "固有名詞")
        case .suruNoun: (1841, "名詞", "サ変接続")
        case .adjectivalNoun: (1931, "名詞", "形容動詞語幹")
        case .interjection: (2591, "感動詞", "*")
        case .symbol, .emoticon: (2644, "記号", "一般")
        }
    }

    /// Other names files use for the same part of speech.
    static let aliases: [String: UserPOS] = ["サ変名詞": .suruNoun, "形容動詞": .adjectivalNoun, "地名その他": .place]

    public init?(name: String) {
        guard let pos = UserPOS(rawValue: name) ?? Self.aliases[name] else { return nil }
        self = pos
    }
}

/// One registered word.
public struct UserWord: Hashable, Sendable {
    public var reading: String
    public var surface: String
    public var pos: UserPOS
    public var comment: String

    public init(reading: String, surface: String, pos: UserPOS = .noun, comment: String = "") {
        self.reading = reading
        self.surface = surface
        self.pos = pos
        self.comment = comment
    }

    /// Same reading and surface: the same word, whatever the rest says.
    public func sameWord(_ other: UserWord) -> Bool { reading == other.reading && surface == other.surface }
}

/// The text format of Google 日本語入力's dictionary tool, which Mozc and
/// this input method also use for their own file:
///
///   読み \t 単語 \t 品詞 \t コメント     (one word per line, comment optional)
///
/// Reading accepts UTF-8 (BOM or not) and UTF-16 with a BOM (MS-IME exports);
/// lines starting with # or ! are comments. Writing gives UTF-8 without BOM.
public enum UserDictionaryFormat {
    public struct Parsed: Equatable, Sendable {
        public var words: [UserWord]
        /// 1-based line numbers left out: a part of speech this input method
        /// does not take (a verb, say) or a missing reading or word.
        public var skipped: [Int]
    }

    public static func decode(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if bytes.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        return String(data: data, encoding: .utf8)
    }

    public static func parse(_ text: String) -> Parsed {
        var parsed = Parsed(words: [], skipped: [])
        // Split on \n only: "\r\n" is one Character in Swift and would not match.
        for (offset, rawLine) in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var line = String(String.UnicodeScalarView(rawLine))
            if line.hasSuffix("\r") { line.removeLast() }
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") || line.hasPrefix("!") { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, !fields[0].isEmpty, !fields[1].isEmpty, let pos = UserPOS(name: fields[2]) else {
                parsed.skipped.append(offset + 1)
                continue
            }
            parsed.words.append(UserWord(reading: fields[0], surface: fields[1], pos: pos,
                                         comment: fields.count > 3 ? fields[3] : ""))
        }
        return parsed
    }

    public static func format(_ words: [UserWord]) -> String {
        words.map { word in
            [word.reading, word.surface, word.pos.rawValue, word.comment]
                .map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
                .joined(separator: "\t") + "\n"
        }.joined()
    }
}

/// Registered words by reading, as one conversion reads them.
public struct UserWords: Sendable {
    public struct Entry: Equatable, Sendable {
        public let surface: String
        public let pos: UserPOS
    }

    private var byReading: [String: [Entry]] = [:]
    /// Longest reading, in Unicode scalars (the lattice's units).
    private(set) var longest = 0

    public static let empty = UserWords()

    init() {}

    public init(_ words: [UserWord]) {
        for word in words where !word.reading.isEmpty && !word.surface.isEmpty {
            var entries = byReading[word.reading, default: []]
            if entries.contains(where: { $0.surface == word.surface }) { continue }
            entries.append(Entry(surface: word.surface, pos: word.pos))
            byReading[word.reading] = entries
            longest = max(longest, word.reading.unicodeScalars.count)
        }
    }

    public var isEmpty: Bool { byReading.isEmpty }

    /// Words registered with exactly this reading, in the order registered.
    public func entries(_ reading: String) -> [Entry] { byReading[reading] ?? [] }
}

/// The user's registered words. Edits replace the whole list; conversions
/// read a snapshot, so the lock is taken once per conversion.
public final class UserDictionary: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [UserWord]
    private var index: UserWords
    private var changes = 0

    public init(words: [UserWord] = []) {
        list = words
        index = UserWords(words)
    }

    public var words: [UserWord] { lock.withLock { list } }
    public var snapshot: UserWords { lock.withLock { index } }
    /// Grows with every change; a saver compares it to what it last wrote.
    public var revision: Int { lock.withLock { changes } }

    public func replace(_ words: [UserWord]) {
        let index = UserWords(words)
        lock.withLock {
            list = words
            self.index = index
            changes += 1
        }
    }
}

extension MozcDictionary {
    /// Cost of a registered word whose reading the dictionary does not have.
    public static let userWordCost: Int32 = 5000

    /// The id a registered word takes: its part of speech's id, or 名詞,一般
    /// (`unknownID`) when this dictionary's id.def does not agree.
    public func id(for pos: UserPOS) -> UInt16 {
        let mozc = pos.mozc
        guard Int(mozc.id) < size, self.pos(mozc.id) == (mozc.pos1, mozc.pos2) else { return unknownID }
        return mozc.id
    }

    /// A registered word costs one less than the cheapest dictionary word of
    /// the same reading, so it leads where the grammar is the same.
    func userCost(_ reading: String) -> Int32 {
        guard let index = readings.find(reading) else { return Self.userWordCost }
        let range = entryRange(reading: index)
        return range.isEmpty ? Self.userWordCost : Int32(cost(range.lowerBound)) - 1
    }
}
