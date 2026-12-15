import Testing
@testable import RyuInput

func kana(_ keys: String) -> String {
    var buffer = RomajiBuffer()
    buffer.type(keys)
    buffer.flush()
    return buffer.kana
}

@Test func romajiBasics() {
    #expect(kana("kyouhaiitenkidesune") == "きょうはいいてんきですね")
    #expect(kana("gakkou") == "がっこう")
    #expect(kana("matcha") == "まっちゃ")
    #expect(kana("shinbun") == "しんぶん")
    #expect(kana("kanji") == "かんじ")
    #expect(kana("konnichiha") == "こんにちは")
    #expect(kana("konnnichiha") == "こんにちは")
    #expect(kana("onna") == "おんな")
    #expect(kana("hon'ya") == "ほんや")
    #expect(kana("xtu") == "っ")
    #expect(kana("ltsu") == "っ")
    #expect(kana("fairu") == "ふぁいる")
    #expect(kana("ko-hi-,ocha.") == "こーひー、おちゃ。")
    #expect(kana("KANA") == "かな")
    #expect(kana("n") == "ん")
}

@Test func romajiShowsPendingKeys() {
    var buffer = RomajiBuffer()
    buffer.type("kyouk")
    #expect(buffer.display == "きょうk")
    buffer.deleteBackward()
    #expect(buffer.display == "きょう")
    buffer.deleteBackward()
    #expect(buffer.display == "きょ")
    buffer.type("u")
    #expect(buffer.keys == "kyou")
}

func fakeConvert(_ reading: String) -> [String] {
    switch reading {
    case "かんじ": ["漢字", "感じ", "幹事"]
    case "かん": ["缶", "感"]
    case "か": ["蚊", "可"]
    case "です": ["です"]
    default: []
    }
}

/// Composer without live conversion (Space converts, Enter commits kana).
func classic() -> Composer {
    var composer = Composer()
    composer.live = false
    return composer
}

@discardableResult
func press(_ composer: inout Composer, _ keys: Key...) -> [Bool] {
    keys.map { composer.handle($0, convert: fakeConvert) }
}

@Test func spaceConvertsAndEnterCommits() {
    var composer = classic()
    press(&composer, .text("k"), .text("a"), .text("n"), .text("j"), .text("i"))
    #expect(composer.marked == "かんじ")
    press(&composer, .space)
    #expect(composer.marked == "漢字")
    #expect(!composer.showsCandidates)
    press(&composer, .space)
    #expect(composer.marked == "感じ")
    #expect(composer.showsCandidates)
    #expect(composer.page?.candidates == ["漢字", "感じ", "幹事", "かんじ", "カンジ"])
    press(&composer, .up, .enter)
    #expect(composer.takeCommitted() == "漢字")
    #expect(!composer.isComposing && composer.conversion == nil)
}

@Test func escapeReturnsToKanaThenClears() {
    var composer = classic()
    press(&composer, .text("kanji"), .space, .escape)
    #expect(composer.conversion == nil && composer.marked == "かんじ")
    press(&composer, .escape)
    #expect(!composer.isComposing)
    #expect(composer.takeCommitted() == "")
}

@Test func typingWhileConvertingCommitsFirst() {
    var composer = classic()
    press(&composer, .text("kanji"), .space, .text("w"), .text("o"))
    #expect(composer.takeCommitted() == "漢字")
    #expect(composer.marked == "を")
}

@Test func digitPicksFromWindow() {
    var composer = classic()
    press(&composer, .text("kanji"), .space, .space, .text("3"))
    #expect(composer.takeCommitted() == "幹事")
}

@Test func functionKeysTransform() {
    var composer = classic()
    press(&composer, .text("kanji"), .function(7))
    #expect(composer.marked == "カンジ")
    press(&composer, .function(8))
    #expect(composer.marked == "ｶﾝｼﾞ")
    press(&composer, .function(10))
    #expect(composer.marked == "kanji")
    press(&composer, .control("l"), .enter)
    #expect(composer.takeCommitted() == "ｋａｎｊｉ")
}

@Test func idleKeysPassThroughAndModesSwitch() {
    var composer = classic()
    #expect(press(&composer, .space, .enter, .backspace, .left) == [false, false, false, false])
    press(&composer, .text("a"), .eisu)
    #expect(composer.takeCommitted() == "あ")
    #expect(composer.mode == .direct)
    #expect(press(&composer, .text("a"), .space) == [false, false])
    press(&composer, .kana)
    #expect(composer.mode == .japanese)
}

@Test func backspaceUndoesConversionThenDeletes() {
    var composer = classic()
    press(&composer, .text("kanji"), .space, .backspace)
    #expect(composer.marked == "かんじ")
    press(&composer, .backspace, .backspace, .backspace)
    #expect(!composer.isComposing)
}

// MARK: live conversion

@Test func liveShowsConversionWhileTyping() {
    var composer = Composer()
    press(&composer, .text("k"))
    #expect(composer.marked == "k")
    press(&composer, .text("a"))
    #expect(composer.marked == "蚊")
    press(&composer, .text("n"))
    #expect(composer.marked == "蚊n")
    press(&composer, .text("j"), .text("i"))
    #expect(composer.marked == "漢字")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "漢字")
}

@Test func liveEnterResolvesPendingN() {
    var composer = Composer()
    press(&composer, .text("kan"))
    #expect(composer.marked == "蚊n")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "缶")
}

@Test func liveSpaceGoesToSecondCandidate() {
    var composer = Composer()
    press(&composer, .text("kanji"), .space)
    #expect(composer.marked == "感じ")
    #expect(composer.showsCandidates)
    press(&composer, .escape)
    #expect(composer.conversion == nil && composer.marked == "漢字")
}

@Test func liveEscapeShowsKanaThenClears() {
    var composer = Composer()
    press(&composer, .text("kanji"), .escape)
    #expect(composer.marked == "かんじ")
    press(&composer, .text("de"))
    #expect(composer.marked == "かんじで")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "かんじで")
    press(&composer, .text("desu"), .escape)
    #expect(!composer.isComposing)
}

@Test func liveBackspaceReconverts() {
    var composer = Composer()
    press(&composer, .text("kanji"), .backspace)
    #expect(composer.marked == "缶")
    press(&composer, .backspace, .backspace)
    #expect(!composer.isComposing && composer.preview == nil)
}

@Test func liveCommitAllKeepsShownText() {
    var composer = Composer()
    press(&composer, .text("kan"))
    var copy = composer
    composer.commitAll(convert: fakeConvert)
    #expect(composer.takeCommitted() == "缶")
    copy.commitAll()
    #expect(copy.takeCommitted() == "蚊ん")
}
