import AppKit
import RyuInput

extension Key {
    /// nil: not ours (Command/Option shortcuts and keys the composer never uses).
    /// Ctrl keys in `prefixes` stay `.control`, so Ctrl+M as one is not Enter.
    init?(_ event: NSEvent, prefixes: Set<Character> = []) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.option) { return nil }
        switch event.keyCode {
        case 36, 76: self = .enter
        case 49: self = .space
        case 53: self = .escape
        case 51: self = .backspace
        case 48: self = .tab
        case 123: self = .left
        case 124: self = .right
        case 125: self = .down
        case 126: self = .up
        case 97: self = .function(6)
        case 98: self = .function(7)
        case 100: self = .function(8)
        case 101: self = .function(9)
        case 109: self = .function(10)
        case 102: self = .eisu
        case 104: self = .kana
        default:
            if flags.contains(.control) {
                guard let c = event.charactersIgnoringModifiers?.lowercased().first else { return nil }
                if prefixes.contains(c) { self = .control(c); return }
                switch c {
                case "h": self = .backspace
                case "m": self = .enter
                case "g": self = .escape
                case "n": self = .down
                case "p": self = .up
                default: self = .control(c)
                }
                return
            }
            guard let text = event.characters, let scalar = text.unicodeScalars.first,
                  scalar.value >= 0x20, scalar.value != 0x7F, !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
            self = .text(text)
        }
    }
}
