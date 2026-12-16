import Foundation
import Testing
@testable import RyuKit

// MARK: file format

@Test func userDictionaryFormatRoundTrips() {
    let words = [
        UserWord(reading: "りゅう", surface: "Ryu", pos: .properNoun, comment: "この IME"),
        UserWord(reading: "おせわ", surface: "いつもお世話になっております", pos: .abbreviation),
        UserWord(reading: "かお", surface: "(・ω・)", pos: .emoticon),
    ]
    let text = UserDictionaryFormat.format(words)
    #expect(text == "りゅう\tRyu\t固有名詞\tこの IME\nおせわ\tいつもお世話になっております\t短縮よみ\t\nかお\t(・ω・)\t顔文字\t\n")
    #expect(UserDictionaryFormat.parse(text) == .init(words: words, skipped: []))
}

@Test func userDictionaryReadsOtherFiles() throws {
    // MS-IME style: UTF-16 with a BOM, CRLF, ! comment lines.
    let text = "!Microsoft IME Dictionary Tool\r\n# comment\r\nたなか\t田中\t姓\r\n\r\nはしる\t走る\t動詞ラ行五段\r\nけんさく\t検索\tサ変名詞\tメモ\r\nだけ\t\t名詞\r\n"
    var data = Data([0xFF, 0xFE])
    data.append(text.data(using: .utf16LittleEndian)!)
    let decoded = try #require(UserDictionaryFormat.decode(data))
    let parsed = UserDictionaryFormat.parse(decoded)
    #expect(parsed.words == [
        UserWord(reading: "たなか", surface: "田中", pos: .familyName),
        UserWord(reading: "けんさく", surface: "検索", pos: .suruNoun, comment: "メモ"),
    ])
    // The verb and the line without a word.
    #expect(parsed.skipped == [5, 7])
    // UTF-8 with a BOM.
    let utf8 = Data([0xEF, 0xBB, 0xBF]) + "あ\t亜\t名詞\n".data(using: .utf8)!
    #expect(UserDictionaryFormat.decode(utf8).map(UserDictionaryFormat.parse)?.words == [UserWord(reading: "あ", surface: "亜")])
}

// MARK: conversion

func registered(_ words: [(String, String)]) -> UserDictionary {
    UserDictionary(words: words.map { UserWord(reading: $0.0, surface: $0.1) })
}

@Test func noRegisteredWordsChangesNothing() throws {
    let dictionary = try tinyDictionary()
    for reading in ["き", "きの", "きのき", "きぬ"] {
        let plain = dictionary.convert(reading, limit: 8)
        let empty = dictionary.convert(reading, limit: 8, user: UserWords([]))
        #expect(plain.map(\.text) == empty.map(\.text))
        #expect(plain.map(\.cost) == empty.map(\.cost))
    }
}

@Test func registeredWordJoinsTheLattice() throws {
    let dictionary = try tinyDictionary()
    // ぬ is not in the dictionary: unknown costs 12000, a registered word 5000.
    #expect(dictionary.convert("きぬ", limit: 8, user: UserWords([UserWord(reading: "ぬ", surface: "沼")])).first?.text == "木沼")
    // Same reading as 木/樹 (100): one cheaper, so it leads in the sentence.
    let user = UserWords([UserWord(reading: "ぬ", surface: "沼"), UserWord(reading: "き", surface: "黄")])
    #expect(dictionary.convert("きぬ", limit: 8, user: user).first?.text == "黄沼")
    #expect(dictionary.convert("きの", limit: 8, user: user).first?.text == "黄の")
    #expect(dictionary.span("きの", user: user).ordinary.contains("木の"))
}

@Test func wholeReadingMatchComesFirst() throws {
    let dictionary = try tinyDictionary()
    let words = registered([("きの", "木野"), ("きの", "城野")])
    let converter = Converter(dictionary: dictionary, scorer: nil, userDictionary: words)
    let candidates = converter.convert("きの")
    #expect(Array(candidates.prefix(2)) == ["木野", "城野"])
    #expect(candidates.contains("昨日") && candidates.contains("木の"))
    // Edits apply to the next conversion.
    words.replace([])
    #expect(converter.convert("きの").first != "木野")
    #expect(!converter.convert("きの").contains("木野"))
}

@Test func partsOfSpeechMatchMozcIDs() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../data/mozc/id.def")
    guard let text = try? String(contentsOf: root, encoding: .utf8) else { return }  // no Mozc data here
    var lines: [UInt16: String] = [:]
    for line in text.split(separator: "\n") {
        guard let space = line.firstIndex(of: " "), let id = UInt16(line[..<space]) else { continue }
        lines[id] = String(line[line.index(after: space)...])
    }
    let expected: [UserPOS: String] = [
        .noun: "名詞,一般,*,*,*,*,*", .abbreviation: "名詞,一般,*,*,*,*,*",
        .properNoun: "名詞,固有名詞,一般,*,*,*,*", .person: "名詞,固有名詞,人名,一般,*,*,*",
        .familyName: "名詞,固有名詞,人名,姓,*,*,*", .givenName: "名詞,固有名詞,人名,名,*,*,*",
        .organization: "名詞,固有名詞,組織,*,*,*,*", .place: "名詞,固有名詞,地域,一般,*,*,*",
        .suruNoun: "名詞,サ変接続,*,*,*,*,*", .adjectivalNoun: "名詞,形容動詞語幹,*,*,*,*,*",
        .interjection: "感動詞,*,*,*,*,*,*", .symbol: "記号,一般,*,*,*,*,*", .emoticon: "記号,一般,*,*,*,*,*",
    ]
    #expect(expected.count == UserPOS.allCases.count)
    for pos in UserPOS.allCases {
        #expect(lines[pos.mozc.id] == expected[pos], "\(pos)")
    }
}

@Test func unknownIDWhenIDDefDisagrees() throws {
    // The tiny id.def has three ids: every part of speech falls back to 名詞,一般.
    let dictionary = try tinyDictionary()
    #expect(UserPOS.allCases.allSatisfy { dictionary.id(for: $0) == dictionary.unknownID })
}
