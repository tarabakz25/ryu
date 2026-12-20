import AppKit
import InputMethodKit
import RyuInput
import RyuKit

/// One controller per client session. All callbacks arrive on the main thread.
@objc(RyuInputController)
final class RyuInputController: IMKInputController {
    private var composer = Composer()
    /// Text this input method committed recently, kept only in memory. Used as
    /// the left context when the client cannot return its own text.
    private var recent = ""
    /// Whether the client currently shows our marked text.
    private var showingMarked = false
    /// Surroundings read once per composition: live conversion converts on
    /// every key, and the text around the marked range does not change meanwhile.
    private var context: (left: String, right: String)?
    private static let contextLength = 128

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        composer.mode = .japanese
        composer.cancel()
        applyPreferences()
        recent = ""
    }

    override func deactivateServer(_ sender: Any!) {
        if let client = sender as? IMKTextInput { finish(client) }
        CandidatePanel.shared.hide()
        recent = ""
        Engine.shared.saveNow()
        super.deactivateServer(sender)
    }

    override func commitComposition(_ sender: Any!) {
        guard let client = sender as? IMKTextInput else { return }
        finish(client)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown, let client = sender as? IMKTextInput else { return false }
        let prefixes = Preferences.prefixes
        guard let key = Key(event, prefixes: prefixes) else {
            // A shortcut (⌘C, ⌥…) acts on committed text: commit first, then let it through.
            if composer.isComposing || composer.conversion != nil { finish(client) }
            return false
        }
        if composer.lexicon == nil { composer.lexicon = Engine.shared.lexicon }
        applyPreferences()
        composer.prefixes = prefixes
        if composer.passesCommands, !composer.isComposing, composer.conversion == nil, composer.passthrough == nil,
           case .text(let text) = key, let mark = text.first, Passthrough.marks.contains(mark) {
            composer.preceding = preceding(client)
        }
        // The key after a prefix (c in tmux's Ctrl+B → c) is a command, not text on the line.
        let followsPrefix = composer.awaitsSecondKey
        let handled = composer.handle(key) { reading in self.convert(reading, client: client) }
        render(client)
        Updater.shared.noteKey(composing: composer.isComposing || composer.conversion != nil)
        if !handled, !followsPrefix { passed(key) }
        return handled
    }

    /// Where the cursor is, for commands typed into AI tools: the character
    /// before it in the client, or, where the client does not tell (most
    /// terminals), what this input method last typed or passed.
    private func preceding(_ client: IMKTextInput) -> Preceding {
        let selection = client.selectedRange()
        var before: Character? = recent.last
        if selection.location != NSNotFound {
            if selection.location == 0 {
                before = nil
            } else if let text = client.attributedSubstring(
                from: NSRange(location: selection.location - 1, length: 1))?.string, let last = text.last {
                before = last
            }
        }
        guard let before, !before.isNewline else { return .lineStart }
        return before.isWhitespace ? .space : .other
    }

    /// Keeps `recent` in step with keys the app got as typed, so a terminal's
    /// line start is known after Enter.
    private func passed(_ key: Key) {
        switch key {
        case .text(let text): recent += text
        case .space: recent += " "
        case .enter: recent += "\n"
        case .backspace: if !recent.isEmpty { recent.removeLast() }
        // These clear the line in a terminal prompt (and Claude Code's).
        case .escape, .control("c"), .control("u"): recent = ""
        default: return
        }
        recent = String(recent.suffix(Self.contextLength))
    }

    /// The preferences window may have changed them since the last key.
    private func applyPreferences() {
        composer.live = Preferences.live
        composer.suggests = Preferences.suggest
        composer.passesCommands = Preferences.commands
        let style = Preferences.symbolStyle
        if composer.style != style { composer.style = style }
    }

    // MARK: conversion

    private func convert(_ readings: [String], client: IMKTextInput) -> [String] {
        guard let converter = Engine.shared.converter else { return [] }
        let context = self.context ?? surroundings(client)
        self.context = context
        return converter.convert(readings: readings, left: context.left, right: context.right)
    }

    /// Up to 128 characters on each side of the composition.
    private func surroundings(_ client: IMKTextInput) -> (String, String) {
        let marked = client.markedRange()
        let anchor = marked.location != NSNotFound ? marked : client.selectedRange()
        guard anchor.location != NSNotFound else { return (recent, "") }
        let start = max(0, anchor.location - Self.contextLength)
        let left = anchor.location == 0 ? ""
            : client.attributedSubstring(from: NSRange(location: start, length: anchor.location - start))?.string
        let end = anchor.location + anchor.length
        let available = max(0, client.length() - end)
        let right = available == 0 ? ""
            : client.attributedSubstring(from: NSRange(location: end, length: min(available, Self.contextLength)))?.string
        return (left ?? recent, right ?? "")
    }

    // MARK: drawing

    private func finish(_ client: IMKTextInput) {
        composer.commitAll { reading in self.convert(reading, client: client) }
        render(client)
    }

    // MARK: menu

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, on: Bool? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            if let on { item.state = on ? .on : .off }
            menu.addItem(item)
        }
        item("環境設定…", #selector(showPreferences(_:)))
        item("ユーザー辞書…", #selector(showDictionary(_:)))
        item("単語登録…", #selector(registerWord(_:)))
        menu.addItem(.separator())
        item("ライブ変換", #selector(toggleLive(_:)), on: Preferences.live)
        item("入力中も候補を表示", #selector(toggleSuggest(_:)), on: Preferences.suggest)
        menu.addItem(.separator())
        item("学習する", #selector(toggleLearning(_:)), on: Preferences.learning)
        item("学習をリセット", #selector(resetLearning(_:)))
        item("学習データの提供に協力する", #selector(toggleContribute(_:)), on: Preferences.contribute)
        menu.addItem(.separator())
        item("アップデートを確認", #selector(checkForUpdates(_:)))
        return menu
    }

    @objc override func showPreferences(_ sender: Any?) {
        PreferencesWindow.shared.show(.general)
    }

    @objc func showDictionary(_ sender: Any?) {
        PreferencesWindow.shared.show(.dictionary)
    }

    /// Opens the dictionary with a new word holding the client's selection.
    @objc func registerWord(_ sender: Any?) {
        var selected = ""
        if let client = client() {
            let range = client.selectedRange()
            if range.location != NSNotFound, (1...64).contains(range.length) {
                selected = client.attributedSubstring(from: range)?.string ?? ""
            }
        }
        if composer.isComposing || composer.conversion != nil, let client = client() { finish(client) }
        PreferencesWindow.shared.show(.dictionary, register: selected.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @objc func checkForUpdates(_ sender: Any?) {
        PreferencesWindow.shared.show(.general)
        Updater.shared.checkNow()
    }

    @objc func toggleLearning(_ sender: Any?) {
        Preferences.learning.toggle()
    }

    @objc func resetLearning(_ sender: Any?) {
        Engine.shared.resetLearning()
    }

    @objc func toggleContribute(_ sender: Any?) {
        Preferences.contribute.toggle()
    }

    @objc func toggleSuggest(_ sender: Any?) {
        Preferences.suggest.toggle()
        composer.suggests = Preferences.suggest
    }

    @objc func toggleLive(_ sender: Any?) {
        Preferences.live.toggle()
        composer.live = Preferences.live
    }

    private func render(_ client: IMKTextInput) {
        // Learn with the surroundings the candidates were ranked with, before
        // the committed text joins them.
        let selections = composer.takeSelections()
        if Preferences.learning, let context {
            for selection in selections {
                Engine.shared.learn(selection, left: context.left, right: context.right)
            }
        }
        let committed = composer.takeCommitted()
        let notFound = NSRange(location: NSNotFound, length: NSNotFound)
        if !committed.isEmpty {
            client.insertText(committed, replacementRange: notFound)
            recent = String((recent + committed).suffix(Self.contextLength))
            // Typing on after a commit starts the next composition right behind it.
            if let cached = context {
                context = (String((cached.left + committed).suffix(Self.contextLength)), cached.right)
            }
        }
        let marked = composer.marked
        if !marked.isEmpty || (showingMarked && committed.isEmpty) {
            let style = composer.conversion == nil ? NSUnderlineStyle.single : NSUnderlineStyle.thick
            let text = NSAttributedString(string: marked, attributes: [
                .underlineStyle: style.rawValue,
                .markedClauseSegment: 0,
            ])
            client.setMarkedText(text, selectionRange: NSRange(location: (marked as NSString).length, length: 0),
                                 replacementRange: notFound)
        }
        showingMarked = !marked.isEmpty
        if !composer.isComposing && composer.conversion == nil { context = nil }
        if let page = composer.page {
            let total = composer.conversion?.candidates.count ?? composer.suggestions.count
            var line = NSRect.zero
            client.attributes(forCharacterIndex: 0, lineHeightRectangle: &line)
            CandidatePanel.shared.show(page.candidates, selected: page.selected, first: page.first, total: total,
                                       numbered: composer.showsCandidates, below: line)
        } else {
            CandidatePanel.shared.hide()
        }
    }
}
