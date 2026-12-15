import Foundation
import RyuKit

/// Owns the converter. Loading happens once, off the main thread; input
/// callbacks only read the finished value and never touch the disk.
final class Engine: @unchecked Sendable {
    static let shared = Engine()

    private let lock = NSLock()
    private var loaded: Converter?

    var converter: Converter? { lock.withLock { loaded } }

    func load() {
        DispatchQueue.global(qos: .userInitiated).async { self.loadNow() }
    }

    func loadNow() {
            let started = Date()
            guard let resources = Bundle.main.resourceURL else { return }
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
}
