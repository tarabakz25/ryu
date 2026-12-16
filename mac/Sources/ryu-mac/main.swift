import Foundation
import RyuKit

// Verification and data tool for the Swift engine.
//   ryu-mac build-dict <mozc-dir> <out.dict>
//   ryu-mac convert --dict D [--table T --params P] [--user-dict U] [--left L --right R] [--n 8] <reading>
//   ryu-mac record --dict D --out OUT <sources.jsonl…>          (same JSONL as `ryu record`)
//   ryu-mac rank --table T --params P [--predictions OUT] <cases.jsonl…>   (recorded pools)
//   ryu-mac bench --dict D [--table T --params P] [--limit N] <cases.jsonl…>  (end to end)
//   ryu-mac learning-dump <learning.ryu>       (everything a learning file holds, as TSV)

struct Arguments {
    var options: [String: String] = [:]
    var positional: [String] = []

    init(_ arguments: ArraySlice<String>) {
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            if argument.hasPrefix("--") {
                options[String(argument.dropFirst(2))] = iterator.next() ?? ""
            } else {
                positional.append(argument)
            }
        }
    }

    func url(_ name: String) -> URL? { options[name].map { URL(fileURLWithPath: $0) } }
    func require(_ name: String) -> URL {
        guard let url = url(name) else { fail("missing --\(name)") }
        return url
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("ryu-mac: \(message)\n".utf8))
    exit(1)
}

func lines(_ path: String) -> [Substring] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return text.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
}

func elapsed(_ start: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - start
    return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}

func percentile(_ sorted: [Double], _ f: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[max(Int((Double(sorted.count) * f).rounded(.up)) - 1, 0)]
}

// MARK: JSON shapes (eval.rs / record.rs)

struct DumpWord: Codable {
    var surface: String
    var reading: String?
    var value: Float
    init(_ word: Word) { surface = word.surface; reading = word.reading; value = word.value }
    var word: Word { Word(surface: surface, reading: reading ?? "", value: value) }
}

struct DumpCandidate: Codable {
    var text: String
    var value: Float
    var words: [DumpWord]?
}

struct DumpSpan: Codable {
    var id: String
    var left: String?
    var right: String?
    var reading: String?
    var ordinary: [String]?
    var pool: [DumpCandidate]?
    var slots: [[DumpWord]]?
    var mood: [String]?
    var `final`: [String]?
}

struct LayoutItem: Codable { var id: String?; var text: String? }
struct Layout: Codable { var left: String?; var right: String?; var items: [LayoutItem] }

struct Case: Codable {
    var id: String
    var set: String
    var kind: String?
    var reading: String
    var left: String?
    var right: String?
    var expected: [String]
    var layout: Layout?
    var spans: [DumpSpan]?
}

func decodeCases(_ paths: [String]) -> [Case] {
    let decoder = JSONDecoder()
    var cases: [Case] = []
    for path in paths {
        for (number, line) in lines(path).enumerated() {
            do { cases.append(try decoder.decode(Case.self, from: Data(line.utf8))) }
            catch { fail("\(path):\(number + 1): \(error)") }
        }
    }
    return cases
}

func loadConverter(_ args: Arguments) -> Converter {
    do {
        return try Converter(dictionary: args.require("dict"), table: args.url("table"), params: args.url("params"))
    } catch { fail("\(error)") }
}

func loadScorer(_ args: Arguments) -> Scorer {
    do {
        let params = try args.url("params").map(Params.load) ?? Params()
        return Scorer(table: try PairTable(contentsOf: args.require("table")), params: params)
    } catch { fail("\(error)") }
}

// MARK: table_choice (eval.rs), over recorded pools

func spanChoice(_ scorer: Scorer, _ span: DumpSpan, left: String, right: String) -> String? {
    let pool = (span.pool ?? []).map { Candidate(text: $0.text, words: ($0.words ?? []).map(\.word), value: $0.value) }
    if pool.isEmpty { return span.ordinary?.first }
    let slots = (span.slots ?? []).map { Slot($0.map(\.word)) }
    return scorer.convert(pool: pool, slots: slots, context: scorer.context(left: left, right: right)).first
}

func tableChoice(_ scorer: Scorer, _ c: Case) -> String? {
    let spans = c.spans ?? []
    var choices = spans.map { spanChoice(scorer, $0, left: $0.left ?? "", right: $0.right ?? "") }
    guard let layout = c.layout else { return choices.first ?? nil }
    let positions = layout.items.map { item in item.id.flatMap { id in spans.firstIndex { $0.id == id } } }
    if positions.compactMap({ $0 }).count > 1 {
        func text(_ position: Int) -> String {
            if let span = positions[position] { return choices[span] ?? "" }
            return layout.items[position].text ?? ""
        }
        for sweep in [Array(positions.indices), positions.indices.reversed()] {
            for position in sweep {
                guard let span = positions[position] else { continue }
                let left = (layout.left ?? "") + (0..<position).map(text).joined()
                let right = (position + 1..<positions.count).map(text).joined() + (layout.right ?? "")
                choices[span] = spanChoice(scorer, spans[span], left: left, right: right)
            }
        }
    }
    var out = ""
    for (item, position) in zip(layout.items, positions) {
        if let span = position {
            guard let choice = choices[span] else { return nil }
            out += choice
        } else if item.id != nil {
            return nil
        } else {
            out += item.text ?? ""
        }
    }
    return out
}

// MARK: commands

let args = Arguments(CommandLine.arguments.dropFirst(2))
let command = CommandLine.arguments.dropFirst().first ?? ""
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

switch command {
case "build-dict":
    guard args.positional.count == 2 else { fail("usage: build-dict <mozc-dir> <out>") }
    let start = ContinuousClock.now
    do {
        let data = try MozcDictionary.build(mozc: URL(fileURLWithPath: args.positional[0]))
        try Data(data).write(to: URL(fileURLWithPath: args.positional[1]))
        let check = try MozcDictionary(contentsOf: URL(fileURLWithPath: args.positional[1]))
        print("wrote \(args.positional[1]): \(check.entryCount) entries, \(data.count) bytes, \(Int(elapsed(start))) ms")
    } catch { fail("\(error)") }

case "convert":
    guard let reading = args.positional.first else { fail("usage: convert --dict D <reading>") }
    var converter = loadConverter(args)
    if let url = args.url("user-dict") {
        // A user dictionary file in the Google 日本語入力 format.
        guard let data = try? Data(contentsOf: url), let text = UserDictionaryFormat.decode(data) else {
            fail("cannot read \(url.path)")
        }
        let parsed = UserDictionaryFormat.parse(text)
        if !parsed.skipped.isEmpty { print("skipped lines:", parsed.skipped) }
        converter = Converter(dictionary: converter.dictionary, scorer: converter.scorer,
                              userDictionary: UserDictionary(words: parsed.words))
    }
    let words = converter.userDictionary?.snapshot ?? .empty
    let n = Int(args.options["n"] ?? "8") ?? 8
    for path in converter.dictionary.convert(reading, limit: n, user: words) {
        let words = path.nodes.map { "\($0.surface)/\($0.cost)" }.joined(separator: " ")
        print(String(format: "%6d  ", path.cost) + "\(path.text)  [\(words)]")
    }
    let span = converter.dictionary.span(reading, user: words)
    print("slots:", span.slots.map { $0.alternatives.map(\.surface) })
    if converter.scorer != nil || !words.isEmpty {
        print("ranked:", converter.convert(reading, left: args.options["left"] ?? "", right: args.options["right"] ?? ""))
    }

case "record":
    let dictionary: MozcDictionary
    do { dictionary = try MozcDictionary(contentsOf: args.require("dict")) } catch { fail("\(error)") }
    let cases = decodeCases(args.positional).filter { $0.layout == nil }
    var results = [String](repeating: "", count: cases.count)
    var top = 0
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: cases.count) { index in
        var c = cases[index]
        let span = dictionary.span(c.reading)
        c.spans = [DumpSpan(
            id: "x", left: c.left ?? "", right: c.right ?? "", reading: c.reading, ordinary: span.ordinary,
            pool: span.pool.map { DumpCandidate(text: $0.text, value: $0.value, words: $0.words.map(DumpWord.init)) },
            slots: span.slots.map { $0.alternatives.map(DumpWord.init) }, mood: [], final: [])]
        let line = String(decoding: try! encoder.encode(c), as: UTF8.self)
        let hit = span.ordinary.first.map { c.expected.contains($0) } ?? false
        lock.withLock { results[index] = line; top += hit ? 1 : 0 }
    }
    do { try (results.joined(separator: "\n") + "\n").write(to: args.require("out"), atomically: true, encoding: .utf8) }
    catch { fail("\(error)") }
    FileHandle.standardError.write(Data("recorded \(cases.count) cases (\(top) dictionary top-1)\n".utf8))

case "rank":
    let scorer = loadScorer(args)
    let cases = decodeCases(args.positional)
    var correct = 0
    var times: [Double] = []
    var predictions: [String] = []
    for c in cases {
        let start = ContinuousClock.now
        let choice = tableChoice(scorer, c)
        times.append(elapsed(start) * 1000)
        if let choice, c.expected.contains(choice) { correct += 1 }
        struct Prediction: Encodable { let id: String; let table: String? }
        predictions.append(String(decoding: try! encoder.encode(Prediction(id: c.id, table: choice)), as: UTF8.self))
    }
    if let out = args.url("predictions") {
        try? (predictions.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
    }
    times.sort()
    print(String(format: "table: %d/%d = %.1f%%   p50/p95 %.0f/%.0f µs", correct, cases.count,
                 Double(correct) * 100 / Double(max(cases.count, 1)), percentile(times, 0.5), percentile(times, 0.95)))

case "bench":
    let start = ContinuousClock.now
    let converter = loadConverter(args)
    let load = elapsed(start)
    var cases = decodeCases(args.positional).filter { $0.layout == nil }
    if let limit = args.options["limit"].flatMap(Int.init) { cases = Array(cases.prefix(limit)) }
    var times: [Double] = []
    var correct = 0, dictionaryCorrect = 0
    for c in cases {
        let t = ContinuousClock.now
        let result = converter.convert(c.reading, left: c.left ?? "", right: c.right ?? "")
        times.append(elapsed(t))
        if let first = result.first, c.expected.contains(first) { correct += 1 }
        if let first = converter.dictionary.convert(c.reading, limit: 1).first, c.expected.contains(first.text) {
            dictionaryCorrect += 1
        }
    }
    times.sort()
    print(String(format: "load %.0f ms; %d cases; dictionary %.1f%%, ranked %.1f%%; convert p50/p95/max %.2f/%.2f/%.2f ms",
                 load, cases.count, Double(dictionaryCorrect) * 100 / Double(max(cases.count, 1)),
                 Double(correct) * 100 / Double(max(cases.count, 1)),
                 percentile(times, 0.5), percentile(times, 0.95), times.last ?? 0))

case "learning-dump":
    guard let path = args.positional.first else { fail("usage: learning-dump <learning.ryu>") }
    do {
        let url = URL(fileURLWithPath: path)
        let residual = try Residual(Bytes(contentsOf: url))
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        print("# \(residual.pairs.count) pairs, \(residual.preferences.count) word preferences, \(size) bytes")
        print("# pair\tleft\tright\tdistance bucket (1/2/3/4-5/6-8/9-16)\tresidual")
        for pair in residual.pairs { print("pair\t\(pair.a)\t\(pair.b)\t\(pair.bucket)\t\(pair.value)") }
        print("# word\treading\tsurface\tpreference (nats)")
        for preference in residual.preferences {
            print("word\t\(preference.reading)\t\(preference.surface)\t\(preference.value)")
        }
    } catch { fail("\(error)") }

default:
    fail("commands: build-dict, convert, record, rank, bench, learning-dump")
}
