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

// MARK: learning

/// The tiny dictionary (きの → 木の, 樹の, 気の, 昨日) with an empty table
/// that knows the words, so only the user's residuals rank.
func learner(_ params: LearningParams = LearningParams()) throws -> (Converter, UserModel) {
    let words = ["木", "樹", "気", "の", "昨日", "空", "森", "見る"].map { ($0, Float(5)) }
    var ranking = Params()
    ranking.lambda = 0.1
    let user = UserModel(params: params)
    let scorer = Scorer(table: try makeTable(words), params: ranking)
    return (Converter(dictionary: try tinyDictionary(), scorer: scorer, user: user), user)
}

@Test func emptyLearningChangesNothing() throws {
    let (converter, _) = try learner()
    let plain = Converter(dictionary: converter.dictionary, scorer: converter.scorer)
    #expect(converter.convert("きの", left: "空") == plain.convert("きの", left: "空"))
    #expect(converter.convert("きの") == ["木の", "樹の", "気の", "昨日"])
}

@Test func aCorrectionComesFirstInTheSameContext() throws {
    let (converter, user) = try learner()
    #expect(converter.convert("きの", left: "空を見る").first == "木の")
    #expect(converter.learn(readings: ["きの"], left: "空を見る", shown: "木の", chosen: "気の"))
    #expect(converter.convert("きの", left: "空を見る").first == "気の")
    #expect(user.snapshot.pairCount > 0)
}

@Test func contextKeepsTwoCorrectionsApart() throws {
    let (converter, _) = try learner()
    #expect(converter.learn(readings: ["きの"], left: "空", shown: "木の", chosen: "気の"))
    let shown = converter.convert("きの", left: "森").first!
    if shown != "木の" { #expect(converter.learn(readings: ["きの"], left: "森", shown: shown, chosen: "木の")) }
    #expect(converter.convert("きの", left: "空").first == "気の")
    #expect(converter.convert("きの", left: "森").first == "木の")
}

@Test func withoutContextTheWordPreferenceDecides() throws {
    let (converter, user) = try learner()
    #expect(converter.learn(readings: ["きの"], shown: "木の", chosen: "昨日"))
    #expect(converter.convert("きの").first == "昨日")
    #expect(user.snapshot.wordCount > 0)
    // Choosing the old one again turns it back.
    #expect(converter.learn(readings: ["きの"], shown: "昨日", chosen: "木の"))
    #expect(converter.convert("きの").first == "木の")
}

@Test func textNoPoolHoldsIsNotLearned() throws {
    let (converter, user) = try learner()
    #expect(!converter.learn(readings: ["きの"], shown: "木の", chosen: "キノ"))
    #expect(user.snapshot.isEmpty)
}

@Test func residualRoundTripsThroughAnotherTable() throws {
    let (converter, user) = try learner()
    converter.learn(readings: ["きの"], left: "空", shown: "木の", chosen: "気の")
    let vocab = converter.scorer!.table.vocab
    let bytes = user.encoded(vocab: vocab)
    let saved = try Residual(Bytes(bytes))
    #expect(saved.pairs.count > 0 && saved.preferences.count > 0)
    #expect(saved.preferences.contains { $0.reading == "き" && $0.surface == "気" && $0.value > 0 })
    // Another table: more words, so every id differs.
    let other = try makeTable(["あ", "い", "う", "木", "樹", "気", "の", "昨日", "空", "森"].map { ($0, Float(5)) })
    let reloaded = UserModel()
    try reloaded.load(Bytes(bytes), vocab: other.vocab)
    #expect(Residual(reloaded.snapshot, vocab: other.vocab).encoded() == bytes)
    var scorer = Scorer(table: other, params: converter.scorer!.params)
    scorer.user = reloaded.snapshot
    let moved = Converter(dictionary: converter.dictionary, scorer: scorer, user: reloaded)
    #expect(moved.convert("きの", left: "空").first == "気の")
}

@Test func residualDropsWhatRoundsToZeroAndRejectsDamage() throws {
    let residual = Residual(pairs: [.init(a: "空", b: "気", bucket: 0, value: 0.01),
                                    .init(a: "空", b: "木", bucket: 2, value: -0.5)],
                            preferences: [.init(reading: "き", surface: "気", value: 0.04)])
    let decoded = try Residual(Bytes(residual.encoded()))
    #expect(decoded.pairs == [.init(a: "空", b: "木", bucket: 2, value: -0.5)])
    #expect(decoded.preferences.isEmpty)
    var damaged = residual.encoded()
    damaged[12] ^= 1
    #expect(throws: FormatError.self) { try Residual(Bytes(damaged)) }
}
