import Foundation
import RyuInput

/// Settings kept in `UserDefaults.standard`. The input controller reads them
/// on every key, so a change in the preferences window applies at once; the
/// window binds to the same keys with `@AppStorage`.
enum Preferences {
    static let liveKey = "liveConversion"
    static let suggestKey = "showCandidatesWhileTyping"
    static let learningKey = "learning"
    /// Consent to contribute the learned residuals. Nothing is sent yet.
    static let contributeKey = "contributeLearning"
    static let punctuationKey = "punctuation"
    static let marksKey = "marks"
    /// Pass /plan, @file, !ls and ? to AI tools as typed.
    static let commandsKey = "passThroughCommands"
    /// Ctrl keys after which the next key goes to the app (tmux's Ctrl+B → c).
    static let prefixesKey = "prefixKeys"
    static let defaultPrefixes = "x b"
    /// Install new releases from GitHub by itself.
    static let autoUpdateKey = "autoUpdate"

    private static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    static var live: Bool {
        get { bool(liveKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: liveKey) }
    }

    static var suggest: Bool {
        get { bool(suggestKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: suggestKey) }
    }

    static var learning: Bool {
        get { bool(learningKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: learningKey) }
    }

    static var contribute: Bool {
        get { bool(contributeKey, false) }
        set { UserDefaults.standard.set(newValue, forKey: contributeKey) }
    }

    static var autoUpdate: Bool {
        get { bool(autoUpdateKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: autoUpdateKey) }
    }

    static var commands: Bool {
        get { bool(commandsKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: commandsKey) }
    }

    /// The letters of `prefixesKey`, as "x b" or "x, b, m".
    static var prefixes: Set<Character> {
        parsePrefixes(UserDefaults.standard.string(forKey: prefixesKey) ?? defaultPrefixes)
    }

    static func parsePrefixes(_ text: String) -> Set<Character> {
        Set(text.lowercased().filter { $0.isASCII && !$0.isWhitespace && $0 != "," })
    }

    static var symbolStyle: SymbolStyle {
        let defaults = UserDefaults.standard
        return SymbolStyle(
            punctuation: defaults.string(forKey: punctuationKey).flatMap(SymbolStyle.Punctuation.init) ?? .japanese,
            marks: defaults.string(forKey: marksKey).flatMap(SymbolStyle.Width.init) ?? .full)
    }

    /// A reading as the dictionary spells it: romaji typed in a field that
    /// Ryu does not serve becomes kana, katakana becomes hiragana.
    static func reading(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespaces)
        if text.contains(where: { $0.isASCII && $0.isLetter }) {
            var buffer = RomajiBuffer()
            buffer.type(text)
            buffer.flush()
            text = buffer.kana
        }
        return text.applyingTransform(.hiraganaToKatakana, reverse: true) ?? text
    }
}
