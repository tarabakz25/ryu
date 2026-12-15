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

    var converter: Converter? { lock.withLock { loaded } }
    var lexicon: EnglishLexicon? { lock.withLock { english } }

    func load() {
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
                let converter = Converter(dictionary: dictionary, scorer: scorer)
                self.lock.withLock { self.loaded = converter }
                NSLog("Ryu: engine ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            } catch {
                NSLog("Ryu: dictionary unavailable (\(error)); conversion offers kana only")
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
