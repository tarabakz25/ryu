import Foundation

/// A key, already separated from NSEvent so the state machine is testable.
public enum Key: Equatable, Sendable {
    case text(String)
    case space, enter, escape, backspace, tab
    case left, right, up, down
    /// F6…F10.
    case function(Int)
    /// Control + a character: the input method's own (j, k, l, ;, :) or the app's.
    case control(Character)
    /// 英数 / かな keys on JIS keyboards.
    case eisu, kana
}

public enum Mode: Sendable { case japanese, direct }

/// What is just before the cursor when a key arrives: commands for AI tools
/// (/plan, @file, !ls, ?) start only at the start of a line or after a space.
public enum Preceding: Sendable { case lineStart, space, other }

/// Keys going straight to the app as typed, not composed.
public struct Passthrough: Equatable, Sendable {
    public enum Kind: Sendable {
        /// /plan, /code-review: letters, digits and - _ : . / ~ until anything else.
        case command
        /// @src/main.swift: as a command, and #.
        case mention
        /// !git status: everything up to Enter.
        case shell
    }

    public var kind: Kind
    /// Characters passed, so ⌫ knows when the mark itself is deleted.
    public var count: Int

    /// The marks that start one, and where.
    static func start(_ mark: Character, after preceding: Preceding) -> Kind?? {
        switch (mark, preceding) {
        case ("/", .lineStart), ("/", .space): .command
        case ("@", .lineStart), ("@", .space): .mention
        case ("!", .lineStart): .shell
        // ? at the start of a line: just the mark (Claude Code's help).
        case ("?", .lineStart): .some(nil)
        default: nil
        }
    }

    public static let marks: Set<Character> = ["/", "@", "!", "?"]

    func continues(_ character: Character) -> Bool {
        switch kind {
        case .shell: true
        case .command: character.isASCII && (character.isLetter || character.isNumber || "-_:./~".contains(character))
        case .mention: character.isASCII && (character.isLetter || character.isNumber || "-_:./~#".contains(character))
        }
    }
}

/// Width and script conversions of the composition (F6–F10).
public enum Transform: Sendable {
    case hiragana, katakana, halfKatakana, fullRoman, halfRoman

    init?(_ key: Key) {
        switch key {
        case .function(6), .control("j"): self = .hiragana
        case .function(7), .control("k"): self = .katakana
        case .function(8), .control(";"): self = .halfKatakana
        case .function(9), .control("l"): self = .fullRoman
        case .function(10), .control(":"): self = .halfRoman
        default: return nil
        }
    }

    public func apply(kana: String, keys: String) -> String {
        switch self {
        case .hiragana: kana
        case .katakana: Self.katakana(kana)
        case .halfKatakana: Self.katakana(kana).applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? kana
        case .fullRoman: keys.applyingTransform(.fullwidthToHalfwidth, reverse: true) ?? keys
        case .halfRoman: keys
        }
    }

    static func katakana(_ kana: String) -> String { kana.applyingTransform(.hiraganaToKatakana, reverse: false) ?? kana }
}

/// Composition state of one input session.
///
///   idle → composing (romaji → kana) → converting (candidates) → commit
///
/// With `live` on, composing shows the best conversion of the kana typed so
/// far (pending romaji stays at the end), Enter commits it, and Space moves
/// straight to the second candidate with the list open.
///
/// `handle` returns whether the key was consumed. Committed text collects in
/// `committed` until the host takes it; the host draws `marked` and, when
/// `showsCandidates`, the candidate list.
public struct Composer: Sendable {
    public struct Conversion: Equatable, Sendable {
        public var candidates: [String]
        public var index: Int
        public var showsWindow: Bool
        /// The readings the candidates convert; nil for F6–F10, which are not learned.
        public var readings: [String]? = nil
        /// The keys as typed, before converting resolved the pending ones:
        /// ⌫ and Esc go back to them (henk Space ⌫ o reads へんこ).
        public var typed: RomajiBuffer? = nil
        public var selected: String { candidates[index] }
    }

    /// A candidate committed in place of the first one, which live
    /// conversion showed (or Enter would have committed): a correction to learn.
    public struct Selection: Equatable, Sendable {
        public var readings: [String]
        public var shown: String
        public var chosen: String
    }

    public static let pageSize = 9

    public var mode: Mode = .japanese
    /// Live conversion: show and commit the converted text while typing.
    public var live = true
    /// With live conversion, keep the candidate list open while typing. Its
    /// first row is the shown text; what Enter commits comes next when keys
    /// still pending make it differ (ぎt shown while typing git, then git).
    public var suggests = true
    /// English words that may stay as typed; nil converts everything as romaji.
    public var lexicon: EnglishLexicon?
    /// What `, . ! ?` become. Symbols already typed keep theirs.
    public var style = SymbolStyle.standard {
        didSet { buffer.style = style }
    }
    /// Pass commands for AI tools (/ @ ! ?) to the app as typed.
    public var passesCommands = true
    /// Set by the host before a mark that may start a command.
    public var preceding = Preceding.other
    /// The command being passed to the app, if any.
    public private(set) var passthrough: Passthrough?
    /// Ctrl keys that start a two-key shortcut (tmux's Ctrl+B → c, Emacs's
    /// C-x b): the key after one goes to the app as typed. The host maps
    /// these to `.control` even where Ctrl+M or Ctrl+H would mean Enter or ⌫.
    public var prefixes: Set<Character> = ["x", "b"]
    /// A prefix went to the app; the next key follows it there.
    public private(set) var awaitsSecondKey = false
    public private(set) var buffer = RomajiBuffer()
    /// Best conversion of what is typed, kept current while composing.
    public private(set) var preview: String?
    /// Keys still being typed after `preview` (kyouhak → 今日は + k).
    private var previewTail = ""
    /// The list Space would open, kept current while typing with `suggests`.
    public private(set) var suggestions: [String] = []
    /// Esc during live conversion shows the kana for the rest of this composition.
    public private(set) var kanaOnly = false
    public private(set) var conversion: Conversion?
    public private(set) var committed = ""
    /// Corrections made since the host last took them.
    public private(set) var selections: [Selection] = []

    public init() {}

    public var isComposing: Bool { !buffer.isEmpty }
    public var marked: String {
        if let conversion { return conversion.selected }
        if showsPreview, let preview { return preview + previewTail }
        return buffer.display
    }

    /// Whether composing text is shown converted.
    public var showsPreview: Bool { live && !kanaOnly && preview != nil }
    public var showsCandidates: Bool { conversion?.showsWindow ?? false }
    /// Whether the list is open while typing (not yet converting).
    public var showsSuggestions: Bool { conversion == nil && suggests && showsPreview && !suggestions.isEmpty }

    /// The page of candidates around the selection and the selection within it.
    /// While typing, the first page of suggestions with the shown row selected.
    public var page: (candidates: [String], selected: Int, first: Int)? {
        if showsSuggestions { return (Array(suggestions.prefix(Self.pageSize)), 0, 0) }
        guard let conversion, conversion.showsWindow else { return nil }
        let first = conversion.index / Self.pageSize * Self.pageSize
        let last = min(first + Self.pageSize, conversion.candidates.count)
        return (Array(conversion.candidates[first..<last]), conversion.index - first, first)
    }

    public mutating func takeCommitted() -> String {
        defer { committed = "" }
        return committed
    }

    public mutating func takeSelections() -> [Selection] {
        defer { selections = [] }
        return selections
    }

    /// Commit whatever is shown (the host is losing focus or the user clicked away).
    /// With `convert`, live text is converted again after the pending keys resolve.
    public mutating func commitAll(convert: (([String]) -> [String])? = nil) {
        if let conversion {
            commitConversion(conversion.index)
        } else if isComposing {
            if showsPreview, let convert {
                commit(best(final: true, convert)?.text ?? buffer.kana)
            } else if showsPreview, let preview {
                // No converter here: keep the shown conversion, resolve only the pending keys.
                var tail = RomajiBuffer(style: style)
                tail.type(previewTail)
                tail.flush()
                commit(preview + tail.kana)
            } else {
                buffer.flush()
                commit(buffer.kana)
            }
        }
    }

    public mutating func cancel() {
        buffer = RomajiBuffer(style: style)
        conversion = nil
        preview = nil
        previewTail = ""
        suggestions = []
        kanaOnly = false
        passthrough = nil
        awaitsSecondKey = false
    }

    /// The best conversion of the keys typed so far and the keys at the end
    /// that are not converted yet. With `final`, pending keys resolve first
    /// (a trailing n becomes ん). English words stay as typed where romaji
    /// cannot read them (react → React, reactwo → React + を).
    private func best(final: Bool, _ convert: ([String]) -> [String]) -> (text: String, tail: String)? {
        var buffer = self.buffer
        if final { buffer.flush() }
        if let pieces = lexicon?.split(buffer.keys, final: final, style: style) {
            var text = ""
            var tail = ""
            for (index, piece) in pieces.enumerated() {
                switch piece {
                case .english(let word):
                    text += word
                case .romaji(let romaji):
                    if !romaji.kana.isEmpty { text += convert(romaji.readings).first ?? romaji.kana }
                    if index == pieces.count - 1 { tail = romaji.pending }
                }
            }
            return (text, tail)
        }
        guard !buffer.kana.isEmpty else { return nil }
        return (convert(buffer.readings).first ?? buffer.kana, buffer.pending)
    }

    /// Whether what Enter commits ends with an English word (react, kyouhagit;
    /// not reactwo, nor made, which reads as まで).
    private var endsWithEnglish: Bool {
        var buffer = self.buffer
        buffer.flush()
        guard case .english = lexicon?.split(buffer.keys, final: true, style: style)?.last else { return false }
        return true
    }

    /// Space's list: the best split first (it may hold English), then the
    /// whole reading as Japanese, the keys as an English word, kana and katakana.
    private func candidates(_ convert: ([String]) -> [String]) -> [String] {
        var buffer = self.buffer
        buffer.flush()
        let kana = buffer.kana
        var all = best(final: true, convert).map { [$0.text] } ?? []
        all += convert(buffer.readings)
        if let word = lexicon?.spelling(buffer.keys) { all.append(word) }
        all += buffer.readings + [Transform.katakana(kana)]
        return Self.unique(all)
    }

    private mutating func refreshPreview(_ uncached: ([String]) -> [String]) {
        // The preview and the list convert the same readings: once each per key.
        var cache: [[String]: [String]] = [:]
        func convert(_ readings: [String]) -> [String] {
            if let hit = cache[readings] { return hit }
            let result = uncached(readings)
            cache[readings] = result
            return result
        }
        guard live, !kanaOnly, let shown = best(final: false, convert) else {
            preview = nil
            previewTail = ""
            suggestions = []
            return
        }
        preview = shown.text
        previewTail = shown.tail
        // The first row is the shown text, keys still pending included; what
        // Enter commits (git → Git, kan → 感) follows when it differs.
        suggestions = suggests ? Self.unique([shown.text + shown.tail] + candidates(convert)) : []
    }

    private static func unique(_ all: [String]) -> [String] {
        var seen: [String] = []
        for candidate in all where !candidate.isEmpty && !seen.contains(candidate) {
            seen.append(candidate)
        }
        return seen
    }

    private mutating func commit(_ text: String) {
        committed += text
        cancel()
    }

    /// Commit a candidate; one other than the first is kept as a correction.
    private mutating func commitConversion(_ index: Int) {
        guard let conversion else { return }
        let chosen = conversion.candidates[index]
        if let readings = conversion.readings, let shown = conversion.candidates.first, chosen != shown {
            selections.append(Selection(readings: readings, shown: shown, chosen: chosen))
        }
        commit(chosen)
    }

    /// `convert(readings)` returns ranked candidates for kana readings that the
    /// same keys may mean (`RomajiBuffer.readings`, the usual reading first).
    public mutating func handle(_ key: Key, convert: ([String]) -> [String]) -> Bool {
        if mode == .direct {
            if key == .kana { mode = .japanese; return true }
            return key == .eisu
        }
        if awaitsSecondKey {
            // A prefix committed everything, so nothing is composed here.
            awaitsSecondKey = false
            switch key {
            case .eisu, .kana, .control: break  // Handled as usual (a Ctrl key may be a prefix again).
            default: return false  // c after Ctrl+B, b after Ctrl+X, and Esc, which only cancels the wait here.
            }
        }
        switch key {
        case .eisu:
            withoutActuallyEscaping(convert) { commitAll(convert: $0) }
            passthrough = nil
            mode = .direct
            return true
        case .kana:
            passthrough = nil
            return true
        case .control(let c) where Transform(key) == nil || prefixes.contains(c):
            // Ctrl+X, Ctrl+C, Ctrl+R…: the app's shortcuts. Commit first, as for ⌘.
            if conversion != nil || isComposing {
                withoutActuallyEscaping(convert) { commitAll(convert: $0) }
            }
            passthrough = nil
            awaitsSecondKey = prefixes.contains(c)
            return false
        default:
            break
        }
        if conversion == nil, !isComposing, let passed = passThrough(key) { return passed }
        if conversion != nil { return converting(key, convert: convert) }
        if isComposing { return composing(key, convert: convert) }
        if case .text = key { return composing(key, convert: convert) }
        return false
    }

    /// Commands for AI tools: false passes the key to the app as typed, nil
    /// composes it as usual. Called only while nothing is composed.
    private mutating func passThrough(_ key: Key) -> Bool? {
        if var current = passthrough {
            switch key {
            case .backspace:
                current.count -= 1
                passthrough = current.count > 0 ? current : nil
                return false
            case .text(let text) where text.allSatisfy(current.continues):
                current.count += text.count
                passthrough = current
                return false
            case .space where current.kind == .shell:
                current.count += 1
                passthrough = current
                return false
            case .tab, .left, .right, .up, .down, .function:
                // Moving within a shell command keeps it; any other command ends.
                if current.kind == .shell { return false }
                passthrough = nil
            default:
                // The key ends the command and is handled as usual (Space, Enter, かな…).
                passthrough = nil
            }
        }
        guard passesCommands, case .text(let text) = key, let mark = text.first,
              let start = Passthrough.start(mark, after: preceding) else { return nil }
        let rest = text.dropFirst()
        guard let kind = start else { return rest.isEmpty ? false : nil }
        let started = Passthrough(kind: kind, count: text.count)
        guard rest.allSatisfy(started.continues) else { return nil }
        passthrough = started
        return false
    }

    private mutating func composing(_ key: Key, convert: ([String]) -> [String]) -> Bool {
        if let transform = Transform(key) {
            let typed = buffer
            buffer.flush()
            conversion = Conversion(candidates: [transform.apply(kana: buffer.kana, keys: buffer.keys)],
                                    index: 0, showsWindow: false, typed: typed)
            return true
        }
        switch key {
        case .text(let text):
            buffer.type(text)
            refreshPreview(convert)
        case .space where showsPreview && endsWithEnglish:
            // react → React: Space after an English word commits it as Enter would.
            commit(best(final: true, convert)?.text ?? buffer.kana)
        case .space, .down:
            let shown = showsPreview ? marked : nil
            let list = candidates(convert)
            let typed = buffer
            buffer.flush()
            // Live conversion already shows the first candidate: go on to the next.
            // While git still shows ぎt, the first row (git) is not shown yet: take it.
            let next = list.count > 1 && shown == list.first
            conversion = Conversion(candidates: list, index: next ? 1 : 0,
                                    showsWindow: next || (shown != nil && list.count > 1), readings: buffer.readings,
                                    typed: typed)
        case .enter:
            let text = showsPreview ? best(final: true, convert)?.text : nil
            buffer.flush()
            commit(text ?? buffer.kana)
        case .escape:
            if showsPreview, marked != buffer.display {
                kanaOnly = true
            } else {
                cancel()
            }
        case .backspace:
            buffer.deleteBackward()
            if buffer.isEmpty { cancel() } else { refreshPreview(convert) }
        case .up, .left, .right, .tab, .control, .function:
            break
        case .eisu, .kana:
            break
        }
        return true
    }

    /// Back to composing the keys as they were typed.
    private mutating func leaveConversion() {
        if let typed = conversion?.typed { buffer = typed }
        conversion = nil
    }

    private mutating func converting(_ key: Key, convert: ([String]) -> [String]) -> Bool {
        guard var current = conversion else { return false }
        if Transform(key) != nil {
            leaveConversion()
            return composing(key, convert: convert)
        }
        switch key {
        case .space, .down:
            current.index = (current.index + 1) % current.candidates.count
            current.showsWindow = current.candidates.count > 1
            conversion = current
        case .up:
            current.index = (current.index + current.candidates.count - 1) % current.candidates.count
            current.showsWindow = current.candidates.count > 1
            conversion = current
        case .enter:
            commitConversion(current.index)
        case .escape, .backspace:
            leaveConversion()
        case .text(let text):
            if current.showsWindow, let digit = Int(text), (1...Self.pageSize).contains(digit) {
                let index = current.index / Self.pageSize * Self.pageSize + digit - 1
                if index < current.candidates.count { commitConversion(index) }
                return true
            }
            commitConversion(current.index)
            buffer.type(text)
            refreshPreview(convert)
        case .left, .right, .tab, .control, .function, .eisu, .kana:
            break
        }
        return true
    }
}
