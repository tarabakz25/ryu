import Foundation
import RyuInput
import RyuKit

/// Owns the converter. Loading happens once, off the main thread; input
/// callbacks only read the finished value and never touch the disk.
final class Engine: @unchecked Sendable {
    static let shared = Engine()

    private let lock = NSLock()
    private var loaded: Converter?
    private var english: EnglishLexicon?
    /// Writes of the learned residuals, one at a time, off the main thread.
    private let saving = DispatchQueue(label: "Ryu.learning", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    /// False while a learning file that could not be read is on disk: it is
    /// left as it is rather than overwritten.
    private var writable = true
    private var savedRevision = 0
    static let saveDelay: TimeInterval = 5
    /// Registered words. Read before the dictionary loads, so the preferences
    /// window can edit them at once.
    let userDictionary = UserDictionary()
    /// False while a dictionary file that could not be read is on disk.
    private var dictionaryWritable = true
    private var savedDictionaryRevision = 0
    private var pendingDictionarySave: DispatchWorkItem?
    static let dictionarySaveDelay: TimeInterval = 1

    /// `~/Library/Application Support/Ryu/user-dictionary.txt`, in the
    /// format of Google 日本語入力's dictionary tool.
    static var userDictionaryURL: URL? {
        learningURL?.deletingLastPathComponent().appendingPathComponent("user-dictionary.txt")
    }

    /// `~/Library/Application Support/Ryu/learning.ryu`.
    static var learningURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Ryu", isDirectory: true).appendingPathComponent("learning.ryu")
    }

    var converter: Converter? { lock.withLock { loaded } }
    var lexicon: EnglishLexicon? { lock.withLock { english } }

    func load() {
        loadUserDictionary()
        DispatchQueue.global(qos: .userInitiated).async { self.loadNow() }
    }

    func loadNow() {
            let started = Date()
            guard let resources = Bundle.main.resourceURL else { return }
            loadLexicon(resources)
            let dictionary = resources.appendingPathComponent("ryu.dict")
            let table = resources.appendingPathComponent("table.ryu")
            let params = resources.appendingPathComponent("params.json")
            do {
                let dictionary = try MozcDictionary(contentsOf: dictionary)
                var scorer: Scorer?
                do {
                    scorer = Scorer(table: try PairTable(contentsOf: table), params: try Params.load(params))
                } catch {
                    // The dictionary alone still converts; only the context ranking is lost.
                    NSLog("Ryu: pair table unavailable (\(error)); using dictionary order")
                }
                // Residuals are kept against the table's words; without a table nothing is learned.
                let user = scorer.map { loadLearning(vocab: $0.table.vocab) }
                let converter = Converter(dictionary: dictionary, scorer: scorer, user: user,
                                          userDictionary: userDictionary)
                self.lock.withLock { self.loaded = converter }
                NSLog("Ryu: engine ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            } catch {
                NSLog("Ryu: dictionary unavailable (\(error)); conversion offers kana only")
            }
    }

    private func loadLearning(vocab: Vocab) -> UserModel {
        let model = UserModel()
        guard let url = Self.learningURL, FileManager.default.fileExists(atPath: url.path) else { return model }
        do {
            try model.load(Bytes(contentsOf: url), vocab: vocab)
            let weights = model.snapshot
            NSLog("Ryu: learned \(weights.pairCount) pairs and \(weights.wordCount) word preferences")
        } catch {
            NSLog("Ryu: learning file unreadable (\(error)); learning is kept in memory only")
            lock.withLock { writable = false }
        }
        lock.withLock { savedRevision = model.revision }
        return model
    }

    /// Learn from a candidate committed in place of the first, then save a
    /// few seconds after the last correction.
    func learn(_ selection: Composer.Selection, left: String, right: String) {
        guard let converter, converter.user != nil else { return }
        converter.learn(readings: selection.readings, left: left, right: right,
                        shown: selection.shown, chosen: selection.chosen)
        scheduleSave()
    }

    private func scheduleSave() {
        let work = DispatchWorkItem { [weak self] in self?.write() }
        lock.withLock {
            pendingSave?.cancel()
            pendingSave = work
        }
        saving.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Save now if anything changed (the input source is being switched away).
    func saveNow() {
        lock.withLock {
            pendingSave?.cancel()
            pendingSave = nil
        }
        saving.async { [weak self] in self?.write() }
        saveUserDictionaryNow()
    }

    /// Write anything pending and wait for it (the process is about to exit).
    func flush() {
        lock.withLock {
            pendingSave?.cancel()
            pendingSave = nil
            pendingDictionarySave?.cancel()
            pendingDictionarySave = nil
        }
        saving.sync {
            write()
            writeUserDictionary()
        }
    }

    /// Forget everything learned, on disk too.
    func resetLearning() {
        guard let user = converter?.user else { return }
        user.reset()
        lock.withLock {
            pendingSave?.cancel()
            pendingSave = nil
            writable = true
        }
        saving.async { [weak self] in
            guard let self, let url = Self.learningURL else { return }
            try? FileManager.default.removeItem(at: url)
            self.lock.withLock { self.savedRevision = user.revision }
        }
    }

    /// On the saving queue.
    private func write() {
        guard let converter, let user = converter.user, let scorer = converter.scorer,
              let url = Self.learningURL else { return }
        let revision = user.revision
        guard lock.withLock({ writable && revision != savedRevision }) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(user.encoded(vocab: scorer.table.vocab)).write(to: url, options: .atomic)
            lock.withLock { savedRevision = revision }
        } catch {
            NSLog("Ryu: cannot save learning (\(error))")
        }
    }

    // MARK: user dictionary

    private func loadUserDictionary() {
        guard let url = Self.userDictionaryURL, FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url), let text = UserDictionaryFormat.decode(data) else {
            NSLog("Ryu: user dictionary unreadable; edits are kept in memory only")
            lock.withLock { dictionaryWritable = false }
            return
        }
        let parsed = UserDictionaryFormat.parse(text)
        if !parsed.skipped.isEmpty {
            // Saving would drop those lines: leave the file as it is.
            NSLog("Ryu: user dictionary lines \(parsed.skipped) not understood; edits are kept in memory only")
            lock.withLock { dictionaryWritable = false }
        }
        userDictionary.replace(parsed.words)
        lock.withLock { savedDictionaryRevision = userDictionary.revision }
        NSLog("Ryu: \(parsed.words.count) registered words")
    }

    /// Whether edits reach the file (false while an unreadable one is there).
    var userDictionaryWritable: Bool { lock.withLock { dictionaryWritable } }

    /// Replace the registered words; the next conversion uses them, and the
    /// file is written a moment after the last edit.
    func updateUserDictionary(_ words: [UserWord]) {
        userDictionary.replace(words)
        let work = DispatchWorkItem { [weak self] in self?.writeUserDictionary() }
        lock.withLock {
            pendingDictionarySave?.cancel()
            pendingDictionarySave = work
        }
        saving.asyncAfter(deadline: .now() + Self.dictionarySaveDelay, execute: work)
    }

    /// Write pending edits now (the window is closing, the input source switching away).
    func saveUserDictionaryNow() {
        lock.withLock {
            pendingDictionarySave?.cancel()
            pendingDictionarySave = nil
        }
        saving.async { [weak self] in self?.writeUserDictionary() }
    }

    /// On the saving queue.
    private func writeUserDictionary() {
        guard let url = Self.userDictionaryURL else { return }
        let revision = userDictionary.revision
        guard lock.withLock({ dictionaryWritable && revision != savedDictionaryRevision }) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(UserDictionaryFormat.format(userDictionary.words).utf8).write(to: url, options: .atomic)
            lock.withLock { savedDictionaryRevision = revision }
        } catch {
            NSLog("Ryu: cannot save user dictionary (\(error))")
        }
    }

    /// English words for mixed input. Either file may be missing; with neither,
    /// everything is converted as romaji.
    private func loadLexicon(_ resources: URL) {
        let existing = { (name: String) -> URL? in
            let url = resources.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        let frequency = existing("english-frequency.tsv")
        let terms = existing("english-terms.txt")
        guard frequency != nil || terms != nil else {
            NSLog("Ryu: no English word list; English is not recognized")
            return
        }
        do {
            let lexicon = try EnglishLexicon(frequency: frequency, terms: terms)
            lock.withLock { english = lexicon }
        } catch {
            NSLog("Ryu: English word list unavailable (\(error))")
        }
    }
}
