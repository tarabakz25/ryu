/// How `, . ! ?` are typed (環境設定 → 句読点・記号).
public struct SymbolStyle: Equatable, Hashable, Sendable, Codable {
    public enum Punctuation: String, CaseIterable, Sendable, Codable {
        /// 、。
        case japanese
        /// ，．
        case western
        /// 、．
        case commaPeriod
        /// ，。
        case westernComma
        /// , .
        case half

        /// What `,` and `.` type.
        public var marks: (comma: String, period: String) {
            switch self {
            case .japanese: ("、", "。")
            case .western: ("，", "．")
            case .commaPeriod: ("、", "．")
            case .westernComma: ("，", "。")
            case .half: (",", ".")
            }
        }
    }

    public enum Width: String, CaseIterable, Sendable, Codable {
        case full, half
    }

    public var punctuation: Punctuation
    /// `!` and `?`.
    public var marks: Width

    public init(punctuation: Punctuation = .japanese, marks: Width = .full) {
        self.punctuation = punctuation
        self.marks = marks
    }

    /// 、。！？
    public static let standard = SymbolStyle()

    /// What a single typed symbol becomes, or nil when it stays as typed.
    public func symbol(_ character: Character) -> String? {
        switch character {
        case ",": punctuation.marks.comma
        case ".": punctuation.marks.period
        case "!": marks == .full ? "！" : "!"
        case "?": marks == .full ? "？" : "?"
        default: RomajiBuffer.symbols[character]
        }
    }
}

/// Romaji keystrokes to hiragana, longest match over a table.
///
/// `nn` waits for the next key: before a vowel or y it is ん + the n-row
/// (konnichiha → こんにちは), otherwise ん (kannji → かんじ, konnnichiha also works).
/// A doubled consonant becomes っ (kka → っか).
public struct RomajiBuffer: Equatable, Sendable {
    /// Resolved units: the kana and the keys that produced it. `lookahead`
    /// units were decided by the keys after them (the ん of nk, the っ of kk,
    /// the r of rf), so they go back to pending when those keys are deleted.
    public private(set) var units: [(kana: String, keys: String, lookahead: Bool)] = []
    /// Keys not yet resolved, as typed (case kept; the table is matched in lowercase).
    public private(set) var pending = ""
    /// What `, . ! ?` become.
    public var style: SymbolStyle

    public init(style: SymbolStyle = .standard) {
        self.style = style
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.style == b.style && a.pending == b.pending && a.units.map(\.kana) == b.units.map(\.kana) && a.units.map(\.keys) == b.units.map(\.keys)
    }

    public var kana: String { units.map(\.kana).joined() }

    /// Readings the resolved keys may mean, `kana` first.
    ///
    /// nn before a vowel or y reads as ん + the n-row here (konnichiha →
    /// こんにちは), but most IMEs read nn as ん (hannei → はんえい). Each such
    /// place gives both readings, and the converter keeps the one its
    /// dictionary finds likelier. At most three places vary.
    public var readings: [String] {
        var options = units.map { [$0.kana] }
        var varying = 0
        for index in units.indices.dropLast() where varying < Self.maxVarying {
            let next = Self.lower(units[index + 1].keys)
            guard units[index].kana == "ん", Self.lower(units[index].keys) == "n", next.first == "n",
                  let vowel = Self.table[String(next.dropFirst())] else { continue }
            options[index + 1].append(vowel)
            varying += 1
        }
        var readings = [""]
        for choices in options {
            readings = readings.flatMap { reading in choices.map { reading + $0 } }
        }
        return readings
    }

    static let maxVarying = 3
    public var keys: String { units.map(\.keys).joined() + pending }
    public var display: String { kana + pending }
    public var isEmpty: Bool { units.isEmpty && pending.isEmpty }

    public mutating func type(_ text: String) {
        for character in text { insert(character) }
    }

    public mutating func insert(_ character: Character) {
        pending.append(character)
        resolve()
    }

    /// Resolve what can be: `n` → ん, other leftovers stay as typed.
    public mutating func flush() {
        resolve()
        switch Self.lower(pending) {
        case "": return
        case "n", "nn": emit("ん", count: pending.count)
        // 100. at the end: a sentence ends (100。).
        case ".", ",": emit(style.symbol(pending.first!)!, count: 1)
        default: emit(pending, count: pending.count)
        }
    }

    public mutating func deleteBackward() {
        if !pending.isEmpty {
            pending.removeLast()
            // korf ⌫ e reads これ, not こrえ: undo what the deleted key decided.
            var keys = pending
            while let last = units.last, last.lookahead {
                keys = last.keys + keys
                units.removeLast()
            }
            if keys != pending {
                pending = keys
                resolve()
            }
        } else if var last = units.popLast() {
            last.kana.removeLast()
            // Part of a unit is left (きゃ → き): its keys no longer apply.
            if !last.kana.isEmpty { last.keys = last.kana; last.lookahead = false; units.append(last); return }
            // henkra ⌫ o reads へんこ, 4.3 ⌫ waits again after the 4: keys that
            // only waited for the deleted kana wait again. Kana they became
            // (the ん of nka) stay.
            while let previous = units.last, previous.lookahead,
                  previous.kana == previous.keys || previous.keys == "." || previous.keys == "," {
                pending = previous.keys + pending
                units.removeLast()
            }
            resolve()
        }
    }

    private mutating func emit(_ kana: String, count: Int, lookahead: Bool = false) {
        let keys = String(pending.prefix(count))
        pending.removeFirst(count)
        units.append((kana, keys, lookahead))
    }

    static func lower(_ keys: String) -> String {
        String(keys.map { $0.isASCII ? Character($0.lowercased()) : $0 })
    }

    /// `.` or `,` right after a digit: it waits for the next key, and stays
    /// as typed before another digit (4.3, 1,000) or becomes 。、 otherwise.
    private var waitsAfterDigit: Bool {
        guard let first = pending.first, first == "." || first == ",",
              let last = units.last?.kana.last else { return false }
        return last.isASCII && last.isNumber
    }

    private mutating func resolve() {
        while !pending.isEmpty {
            let pending = Self.lower(self.pending)
            if pending == "nn" { return }
            if waitsAfterDigit {
                let chars = Array(pending)
                guard chars.count >= 2 else { return }
                let mark = chars[1].isASCII && chars[1].isNumber ? String(chars[0]) : style.symbol(chars[0])!
                emit(mark, count: 1, lookahead: true)
                continue
            }
            if let kana = Self.table[pending], !Self.prefixes.contains(pending) {
                emit(kana, count: pending.count)
                continue
            }
            if Self.prefixes.contains(pending) { return }
            let chars = Array(pending)
            if chars.count >= 2 {
                if chars[0] == "n", chars[1] == "n" {
                    // nn + vowel/y: ん, then n + vowel; nn + other: ん, other.
                    emit("ん", count: "aiueoy".contains(chars[2]) ? 1 : 2, lookahead: true)
                } else if chars[0] == "n" {
                    emit("ん", count: 1, lookahead: true)
                } else if (chars[0] == chars[1] && chars[0].isLetter && chars[0].isASCII && !"aiueo".contains(chars[0]))
                            || (chars[0] == "t" && chars[1] == "c") {
                    // kk → っk; tch → っch (matcha).
                    emit("っ", count: 1, lookahead: true)
                } else {
                    emit(String(self.pending.first!), count: 1, lookahead: true)
                }
            } else {
                emit(style.symbol(chars[0]) ?? String(self.pending.first!), count: 1)
            }
        }
    }

    /// Symbols that do not depend on `style` (, . ! ? do: `SymbolStyle.symbol`).
    static let symbols: [Character: String] = [
        "-": "ー", "[": "「", "]": "」", "/": "・", "~": "〜",
    ]

    static let table: [String: String] = {
        var table: [String: String] = [
            "a": "あ", "i": "い", "u": "う", "e": "え", "o": "お",
            "n'": "ん", "xn": "ん",
            "shi": "し", "chi": "ち", "tsu": "つ", "fu": "ふ", "ji": "じ",
            "sha": "しゃ", "shu": "しゅ", "she": "しぇ", "sho": "しょ",
            "cha": "ちゃ", "chu": "ちゅ", "che": "ちぇ", "cho": "ちょ",
            "ja": "じゃ", "ju": "じゅ", "je": "じぇ", "jo": "じょ",
            "fa": "ふぁ", "fi": "ふぃ", "fe": "ふぇ", "fo": "ふぉ", "fyu": "ふゅ",
            "va": "ゔぁ", "vi": "ゔぃ", "vu": "ゔ", "ve": "ゔぇ", "vo": "ゔぉ",
            "wa": "わ", "wi": "うぃ", "we": "うぇ", "wo": "を", "wyi": "ゐ", "wye": "ゑ",
            "ye": "いぇ", "ya": "や", "yu": "ゆ", "yo": "よ",
            "thi": "てぃ", "thu": "てゅ", "dhi": "でぃ", "dhu": "でゅ", "twu": "とぅ", "dwu": "どぅ",
            "tsa": "つぁ", "tsi": "つぃ", "tse": "つぇ", "tso": "つぉ",
            "qa": "くぁ", "qi": "くぃ", "qe": "くぇ", "qo": "くぉ",
            "ca": "か", "ci": "し", "cu": "く", "ce": "せ", "co": "こ",
            "xtu": "っ", "ltu": "っ", "xtsu": "っ", "ltsu": "っ", "xwa": "ゎ", "lwa": "ゎ",
            "xka": "ゕ", "lka": "ゕ", "xke": "ゖ", "lke": "ゖ",
            "z-": "〜", "z.": "…", "z,": "‥", "z/": "・", "z[": "『", "z]": "』",
            "zh": "←", "zj": "↓", "zk": "↑", "zl": "→",
        ]
        let vowels = ["a", "i", "u", "e", "o"]
        let rows: [String: [String]] = [
            "k": ["か", "き", "く", "け", "こ"], "g": ["が", "ぎ", "ぐ", "げ", "ご"],
            "s": ["さ", "し", "す", "せ", "そ"], "z": ["ざ", "じ", "ず", "ぜ", "ぞ"],
            "t": ["た", "ち", "つ", "て", "と"], "d": ["だ", "ぢ", "づ", "で", "ど"],
            "n": ["な", "に", "ぬ", "ね", "の"], "h": ["は", "ひ", "ふ", "へ", "ほ"],
            "b": ["ば", "び", "ぶ", "べ", "ぼ"], "p": ["ぱ", "ぴ", "ぷ", "ぺ", "ぽ"],
            "m": ["ま", "み", "む", "め", "も"], "r": ["ら", "り", "る", "れ", "ろ"],
            "x": ["ぁ", "ぃ", "ぅ", "ぇ", "ぉ"], "l": ["ぁ", "ぃ", "ぅ", "ぇ", "ぉ"],
        ]
        for (consonant, kana) in rows {
            for (vowel, value) in zip(vowels, kana) where table[consonant + vowel] == nil {
                table[consonant + vowel] = value
            }
        }
        // Contracted sounds: ky → き + ゃ/ぃ/ゅ/ぇ/ょ.
        let small = ["ゃ", "ぃ", "ゅ", "ぇ", "ょ"]
        let contracted: [String: String] = [
            "ky": "き", "gy": "ぎ", "sy": "し", "zy": "じ", "jy": "じ", "ty": "ち", "cy": "ち", "dy": "ぢ",
            "ny": "に", "hy": "ひ", "by": "び", "py": "ぴ", "my": "み", "ry": "り",
        ]
        for (prefix, head) in contracted {
            for (vowel, tail) in zip(vowels, small) { table[prefix + vowel] = head + tail }
        }
        for (vowel, tail) in zip(vowels, ["ゃ", "ぃ", "ゅ", "ぇ", "ょ"]) {
            table["xy" + vowel] = tail
            table["ly" + vowel] = tail
        }
        table["xyi"] = nil; table["lyi"] = nil; table["xye"] = nil; table["lye"] = nil
        return table
    }()

    /// Every proper prefix of a table key (keys that must wait for more input).
    static let prefixes: Set<String> = {
        var prefixes = Set<String>()
        for key in table.keys {
            for length in 1..<key.count { prefixes.insert(String(key.prefix(length))) }
        }
        return prefixes
    }()
}
