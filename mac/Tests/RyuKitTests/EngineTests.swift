import Foundation
import Testing
@testable import RyuKit

// MARK: helpers

func makeTable(_ words: [(String, Float)], pairs: [(String, String, Int, Float)] = []) throws -> PairTable {
    var writer = TableWriter(words: words.map { TableWriter.Entry($0.0, cost: $0.1) })
    for (a, b, k, w) in pairs { writer.add(a, b, bucket: k, weight: w) }
    return try PairTable(bytes: Bytes(writer.finish()))
}

/// Two words, two readings, a 3×3 matrix (id 0 = BOS/EOS) — lattice.rs `tiny`.
func tinyDictionary() throws -> MozcDictionary {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ryu-tiny-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = [
        "dictionary00.txt": "き\t1\t1\t200\t気\nの\t2\t2\t10\tの\n",
        "dictionary01.txt": "き\t1\t1\t100\t木\nきの\t1\t1\t500\t昨日\nき\t1\t1\t100\t樹\n",
        "connection_single_column.txt": "3\n0\n0\n0\n0\n0\n50\n0\n50\n0\n",
        "id.def": "0 BOS/EOS,*,*\n1 名詞,一般,*\n2 助詞,格助詞,*\n",
    ]
    for index in 2..<10 { try "".write(to: directory.appendingPathComponent(String(format: "dictionary%02d.txt", index)), atomically: true, encoding: .utf8) }
    for (name, text) in files { try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    return try MozcDictionary(bytes: Bytes(MozcDictionary.build(mozc: directory)))
}

func word(_ surface: String, _ value: Float) -> Word { Word(surface: surface, reading: "", value: value) }

// MARK: dictionary and lattice

@Test func dictionaryKeepsFileOrderAmongEqualCosts() throws {
    let dictionary = try tinyDictionary()
    #expect(dictionary.lookup("き").map(\.surface) == ["木", "樹", "気"])
    #expect(dictionary.lookup("きの").map(\.surface) == ["昨日"])
    #expect(dictionary.lookup("ん").isEmpty)
    #expect(dictionary.pos(1) == ("名詞", "一般"))
    #expect(dictionary.unknownID == 1)
}

@Test func nbestIsExactAndOrdered() throws {
    let paths = try tinyDictionary().convert("きの", limit: 10)
    // 木の: 100+50+10 = 160; 樹の: 160 (later state); 気の: 260; 昨日: 500.
    #expect(paths.map(\.text) == ["木の", "樹の", "気の", "昨日"])
    #expect(paths.map(\.cost) == [160, 160, 260, 500])
}

@Test func unknownKanaStillConverts() throws {
    let paths = try tinyDictionary().convert("きぬ", limit: 3)
    #expect(paths[0].text == "木ぬ")
    #expect(paths[0].cost == 100 + 12000)
}

@Test func corruptedFileIsRejected() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ryu-missing-\(UUID().uuidString)")
    #expect(throws: FormatError.self) { try MozcDictionary.build(mozc: directory) }
    var bytes = TableWriter(words: [.init("a", cost: 1)]).finish()
    bytes[9] ^= 1
    #expect(throws: FormatError.self) { try PairTable(bytes: Bytes(bytes)) }
}

// MARK: tokenizer (tokenizer.rs tests)

let tokenizerWords: [(String, Float)] = [
    ("洗濯", 8), ("選択", 8), ("洗濯機", 9), ("を", 2), ("に", 2), ("入れる", 7),
    ("react", 10), ("c++", 10), ("node.js", 10), ("node", 10), ("で", 2),
]

func surfaces(_ tokenizer: Tokenizer, _ text: String) -> [String] {
    let chars = Array(normalize(text).unicodeScalars)
    return tokenizer.tokens(text).map { String(String.UnicodeScalarView(chars[$0.start..<$0.end])) }
}

@Test func tokenizerPrefersDictionaryWords() throws {
    let tokenizer = Tokenizer(vocab: try makeTable(tokenizerWords).vocab)
    #expect(surfaces(tokenizer, "洗濯機に入れる") == ["洗濯機", "に", "入れる"])
    #expect(surfaces(tokenizer, "洗濯を") == ["洗濯", "を"])
}

@Test func latinWordsStayWholeAndExtend() throws {
    let tokenizer = Tokenizer(vocab: try makeTable(tokenizerWords).vocab)
    #expect(surfaces(tokenizer, "Reactで") == ["react", "で"])
    #expect(surfaces(tokenizer, "C++で") == ["c++", "で"])
    #expect(surfaces(tokenizer, "node.jsで") == ["node.js", "で"])
    #expect(surfaces(tokenizer, "nodeで") == ["node", "で"])
    let tokens = tokenizer.tokens("reactor")
    #expect(tokens.count == 1 && tokens[0].id == nil)
}

@Test func unknownKatakanaIsGroupedAndSpacesDropped() throws {
    let tokenizer = Tokenizer(vocab: try makeTable(tokenizerWords).vocab)
    #expect(surfaces(tokenizer, "ワイドスクリーン を") == ["ワイドスクリーン", "を"])
    #expect(surfaces(tokenizer, "  ").isEmpty)
    #expect(normalize("ＲｅａｃｔでＡＰＩ") == "reactでapi")
    #expect(normalize("ｶﾀｶﾅ") == "カタカナ")
}

// MARK: scorer (resolve.rs tests)

func scorerTable() throws -> PairTable {
    let words = ["を", "洗濯", "選択", "洗濯機", "会社", "する", "華氏", "変換", "返還", "に", "物"].map { ($0, Float(5)) }
    return try makeTable(words, pairs: [
        ("洗濯機", "洗濯", 1, 3), ("洗濯機", "選択", 1, -1), ("会社", "選択", 1, 2), ("華氏", "変換", 2, 3),
        ("洗濯", "物", 0, 2), ("選択", "物", 0, -2), ("洗濯", "変換", 1, 2.5), ("選択", "返還", 1, 2.5),
    ])
}

func scorer(_ change: (inout Params) -> Void = { _ in }) throws -> Scorer {
    var params = Params()
    params.lambda = 1
    change(&params)
    return Scorer(table: try scorerTable(), params: params)
}

@Test func leftContextDecides() throws {
    let s = try scorer()
    let result = s.resolve([Slot([word("選択", -10), word("洗濯", -11)])], s.context(left: "洗濯機を", right: ""))
    #expect(result.map(\.index) == [1] && result[0].decision == .left)
}

@Test func rightContextDecides() throws {
    let s = try scorer()
    let result = s.resolve([Slot([word("選択", -10), word("洗濯", -10.5)])], s.context(left: "", right: "物"))
    #expect(result.map(\.index) == [1] && result[0].decision == .right)
}

@Test func noEvidenceKeepsDictionaryOrder() throws {
    let s = try scorer()
    let result = s.resolve([Slot([word("選択", -10), word("洗濯", -10)])], s.context(left: "今日は", right: ""))
    #expect(result.map(\.index) == [0] && result[0].decision == .undecided)
}

@Test func mutualEstimationLinksTwoSlots() throws {
    let s = try scorer { $0.decisive = 10 }
    let slots = [Slot([word("選択", -10), word("洗濯", -10.2)]), Slot([word("を", -1)]),
                 Slot([word("返還", -10), word("変換", -10.2)])]
    let result = s.resolve(slots, s.context(left: "華氏", right: ""))
    #expect(result[1].index == 0 && result[1].decision == .fixed)
    #expect(result[0].index == 1 && result[2].index == 1)
}

@Test func convertAddsJointChoiceAndRanks() throws {
    let s = try scorer()
    let pool = [Candidate(text: "選択する", words: [word("選択", -10), word("する", -2)], value: -12)]
    let slots = [Slot([word("選択", -10), word("洗濯", -11)]), Slot([word("する", -2)])]
    #expect(s.convert(pool: pool, slots: slots, context: s.context(left: "洗濯機を", right: "")) == ["洗濯する", "選択する"])
}

@Test func marginProtectsDictionaryFirst() throws {
    let s = try scorer { $0.lambda = 0 }
    let pool = [Candidate(text: "a", words: [], value: -10), Candidate(text: "b", words: [], value: -9.8)]
    #expect(s.rank(pool, Context(left: [], right: [])) == [0, 1])
}

@Test func signedZeroOrdersLikeRustTotalCmp() {
    #expect(leader([-0.0, 0.0]).index == 1)
    #expect(leader([0.0, -0.0]).index == 0)
    #expect(leader([1, 1]).index == 0)
}
