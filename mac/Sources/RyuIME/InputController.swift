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
    static let liveDefaultsKey = "liveConversion"
    static let suggestDefaultsKey = "showCandidatesWhileTyping"
    static let learningDefaultsKey = "learning"
    /// Consent to contribute the learned residuals. Nothing is sent yet.
    static let contributeDefaultsKey = "contributeLearning"
    private static let contextLength = 128

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        composer.mode = .japanese
        composer.live = Self.liveEnabled
        composer.suggests = Self.suggestEnabled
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
        guard let key = Key(event) else {
            // A shortcut (⌘C, ⌥…) acts on committed text: commit first, then let it through.
            if composer.isComposing || composer.conversion != nil { finish(client) }
            return false
        }
        if composer.lexicon == nil { composer.lexicon = Engine.shared.lexicon }
        let handled = composer.handle(key) { reading in self.convert(reading, client: client) }
        render(client)
        return handled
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

    static var liveEnabled: Bool {
        UserDefaults.standard.object(forKey: liveDefaultsKey) as? Bool ?? true
    }

    static var suggestEnabled: Bool {
        UserDefaults.standard.object(forKey: suggestDefaultsKey) as? Bool ?? true
    }

    static var learningEnabled: Bool {
        UserDefaults.standard.object(forKey: learningDefaultsKey) as? Bool ?? true
    }

    static var contributeEnabled: Bool {
        UserDefaults.standard.object(forKey: contributeDefaultsKey) as? Bool ?? false
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu()
        let live = NSMenuItem(title: "ライブ変換", action: #selector(toggleLive(_:)), keyEquivalent: "")
        live.target = self
        live.state = Self.liveEnabled ? .on : .off
        menu.addItem(live)
        let suggest = NSMenuItem(title: "入力中も候補を表示", action: #selector(toggleSuggest(_:)), keyEquivalent: "")
        suggest.target = self
        suggest.state = Self.suggestEnabled ? .on : .off
        menu.addItem(suggest)
        menu.addItem(.separator())
        let learning = NSMenuItem(title: "学習する", action: #selector(toggleLearning(_:)), keyEquivalent: "")
        learning.target = self
        learning.state = Self.learningEnabled ? .on : .off
        menu.addItem(learning)
        let reset = NSMenuItem(title: "学習をリセット", action: #selector(resetLearning(_:)), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        let contribute = NSMenuItem(title: "学習データの提供に協力する", action: #selector(toggleContribute(_:)), keyEquivalent: "")
        contribute.target = self
        contribute.state = Self.contributeEnabled ? .on : .off
        menu.addItem(contribute)
        return menu
    }

    @objc func toggleLearning(_ sender: Any?) {
        UserDefaults.standard.set(!Self.learningEnabled, forKey: Self.learningDefaultsKey)
    }

    @objc func resetLearning(_ sender: Any?) {
        Engine.shared.resetLearning()
    }

    @objc func toggleContribute(_ sender: Any?) {
        UserDefaults.standard.set(!Self.contributeEnabled, forKey: Self.contributeDefaultsKey)
    }

    @objc func toggleSuggest(_ sender: Any?) {
        let enabled = !Self.suggestEnabled
        UserDefaults.standard.set(enabled, forKey: Self.suggestDefaultsKey)
        composer.suggests = enabled
    }

    @objc func toggleLive(_ sender: Any?) {
        let enabled = !Self.liveEnabled
        UserDefaults.standard.set(enabled, forKey: Self.liveDefaultsKey)
        composer.live = enabled
    }

    private func render(_ client: IMKTextInput) {
        // Learn with the surroundings the candidates were ranked with, before
        // the committed text joins them.
        let selections = composer.takeSelections()
        if Self.learningEnabled, let context {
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
