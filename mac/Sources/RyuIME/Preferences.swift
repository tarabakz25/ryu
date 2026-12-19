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

    static var commands: Bool {
        get { bool(commandsKey, true) }
        set { UserDefaults.standard.set(newValue, forKey: commandsKey) }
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
