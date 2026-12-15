import Foundation

/// A key, already separated from NSEvent so the state machine is testable.
public enum Key: Equatable, Sendable {
    case text(String)
    case space, enter, escape, backspace, tab
    case left, right, up, down
    /// F6…F10.
    case function(Int)
    /// Control + a character (j, k, l, ;, :).
    case control(Character)
    /// 英数 / かな keys on JIS keyboards.
    case eisu, kana
}

public enum Mode: Sendable { case japanese, direct }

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
        public var selected: String { candidates[index] }
    }

    public static let pageSize = 9

    public var mode: Mode = .japanese
    /// Live conversion: show and commit the converted text while typing.
    public var live = true
    public private(set) var buffer = RomajiBuffer()
    /// Best conversion of `buffer.kana`, kept current while composing.
    public private(set) var preview: String?
    /// Esc during live conversion shows the kana for the rest of this composition.
    public private(set) var kanaOnly = false
    public private(set) var conversion: Conversion?
    public private(set) var committed = ""

    public init() {}

    public var isComposing: Bool { !buffer.isEmpty }
    public var marked: String {
        if let conversion { return conversion.selected }
        if showsPreview, let preview { return preview + buffer.pending }
        return buffer.display
    }

    /// Whether composing text is shown converted.
    public var showsPreview: Bool { live && !kanaOnly && preview != nil }
    public var showsCandidates: Bool { conversion?.showsWindow ?? false }

    /// The page of candidates around the selection and the selection within it.
    public var page: (candidates: [String], selected: Int, first: Int)? {
        guard let conversion, conversion.showsWindow else { return nil }
        let first = conversion.index / Self.pageSize * Self.pageSize
        let last = min(first + Self.pageSize, conversion.candidates.count)
        return (Array(conversion.candidates[first..<last]), conversion.index - first, first)
    }

    public mutating func takeCommitted() -> String {
        defer { committed = "" }
        return committed
    }

    /// Commit whatever is shown (the host is losing focus or the user clicked away).
    /// With `convert`, live text is converted again after the pending keys resolve.
    public mutating func commitAll(convert: ((String) -> [String])? = nil) {
        if let conversion {
            commit(conversion.selected)
        } else if isComposing {
            if showsPreview, let convert {
                buffer.flush()
                commit(convert(buffer.kana).first ?? buffer.kana)
            } else if showsPreview, let preview {
                // No converter here: keep the shown conversion, resolve only the pending keys.
                var tail = RomajiBuffer()
                tail.type(buffer.pending)
                tail.flush()
                commit(preview + tail.kana)
            } else {
                buffer.flush()
                commit(buffer.kana)
            }
        }
    }

    public mutating func cancel() {
        buffer = RomajiBuffer()
        conversion = nil
        preview = nil
        kanaOnly = false
    }

    private mutating func refreshPreview(_ convert: (String) -> [String]) {
        guard live, !kanaOnly, !buffer.kana.isEmpty else { preview = nil; return }
        preview = convert(buffer.kana).first
    }

    private mutating func commit(_ text: String) {
        committed += text
        cancel()
    }

    /// `convert(reading)` returns ranked candidates for a kana reading.
    public mutating func handle(_ key: Key, convert: (String) -> [String]) -> Bool {
        if mode == .direct {
            if key == .kana { mode = .japanese; return true }
            return key == .eisu
        }
        switch key {
        case .eisu:
            withoutActuallyEscaping(convert) { commitAll(convert: $0) }
            mode = .direct
            return true
        case .kana:
            return true
        default:
            break
        }
        if conversion != nil { return converting(key, convert: convert) }
        if isComposing { return composing(key, convert: convert) }
        if case .text = key { return composing(key, convert: convert) }
        return false
    }

    private mutating func composing(_ key: Key, convert: (String) -> [String]) -> Bool {
        if let transform = Transform(key) {
            buffer.flush()
            conversion = Conversion(candidates: [transform.apply(kana: buffer.kana, keys: buffer.keys)],
                                    index: 0, showsWindow: false)
            return true
        }
        switch key {
        case .text(let text):
            buffer.type(text)
            refreshPreview(convert)
        case .space, .down:
            let shown = showsPreview
            buffer.flush()
            let kana = buffer.kana
            var candidates: [String] = []
            for candidate in convert(kana) + [kana, Transform.katakana(kana)]
            where !candidate.isEmpty && !candidates.contains(candidate) {
                candidates.append(candidate)
            }
            // Live conversion already shows the first candidate: go on to the next.
            let next = shown && candidates.count > 1
            conversion = Conversion(candidates: candidates, index: next ? 1 : 0, showsWindow: next)
        case .enter:
            let shown = showsPreview
            buffer.flush()
            commit(shown ? convert(buffer.kana).first ?? buffer.kana : buffer.kana)
        case .escape:
            if showsPreview, preview != buffer.kana {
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

    private mutating func converting(_ key: Key, convert: (String) -> [String]) -> Bool {
        guard var current = conversion else { return false }
        if Transform(key) != nil {
            conversion = nil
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
            commit(current.selected)
        case .escape, .backspace:
            conversion = nil
        case .text(let text):
            if current.showsWindow, let digit = Int(text), (1...Self.pageSize).contains(digit) {
                let index = current.index / Self.pageSize * Self.pageSize + digit - 1
                if index < current.candidates.count { commit(current.candidates[index]) }
                return true
            }
            commit(current.selected)
            buffer.type(text)
            refreshPreview(convert)
        case .left, .right, .tab, .control, .function, .eisu, .kana:
            break
        }
        return true
    }
}
