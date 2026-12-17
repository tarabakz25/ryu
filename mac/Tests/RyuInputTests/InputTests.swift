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

/// Deleting a key undoes what it decided about the keys before it.
@Test func backspaceReopensKeysTheDeletedKeyResolved() {
    func retyped(_ keys: String, then more: String) -> String {
        var buffer = RomajiBuffer()
        buffer.type(keys)
        buffer.deleteBackward()
        buffer.type(more)
        buffer.flush()
        return buffer.kana
    }
    #expect(retyped("korf", then: "e") == "これ")
    #expect(retyped("krf", then: "e") == "kれ")
    #expect(retyped("kank", then: "a") == "かな")
    #expect(retyped("kakk", then: "a") == "かか")
    #expect(retyped("tch", then: "a") == "っか")  // same as typing tca
    #expect(retyped("konnk", then: "i") == "こんに")
    // Deleting resolved kana does not reopen anything.
    #expect(retyped("nka", then: "a") == "んあ")
    #expect(retyped("kka", then: "a") == "っあ")
    // Keys left as typed only waited for it: they wait again.
    #expect(retyped("henkra", then: "o") == "へんこ")
    #expect(retyped("kra", then: "a") == "か")
    #expect(retyped("kkra", then: "a") == "っか")
    #expect(retyped("krfu", then: "e") == "kれ")

    var buffer = RomajiBuffer()
    buffer.type("korf")
    #expect(buffer.display == "こrf")
    buffer.deleteBackward()
    #expect(buffer.display == "こr")
    #expect(buffer.pending == "r")
}

func fakeConvert(_ reading: String) -> [String] {
    switch reading {
    case "かんじ": ["漢字", "感じ", "幹事"]
    case "かん": ["缶", "感"]
    case "か": ["蚊", "可"]
    case "です": ["です"]
    case "はんえい": ["反映", "繁栄"]
    default: []
    }
}

/// Like `Converter.convert(readings:)`: the first reading that converts.
func fakeConvert(_ readings: [String]) -> [String] {
    readings.lazy.map { fakeConvert($0) }.first { !$0.isEmpty } ?? []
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

/// Leaving a conversion gives back the keys still pending when it began.
@Test func leavingAConversionReopensPendingKeys() {
    for leave in [Key.backspace, .escape, .function(7)] {
        var composer = classic()
        press(&composer, .text("henk"), .space, leave)
        if leave == .function(7) { press(&composer, .backspace) }
        press(&composer, .text("o"))
        #expect(composer.buffer.kana == "へんこ")
    }
    var composer = classic()
    press(&composer, .text("kan"), .space, .backspace)
    #expect(composer.marked == "かn")
    press(&composer, .text("a"), .enter)
    #expect(composer.takeCommitted() == "かな")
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

// MARK: English

let lexicon = EnglishLexicon(words: ["react", "made", "hate", "git", "rust", "test", "hat", "native"],
                             terms: ["React", "TypeScript", "Next.js"])

func english() -> Composer {
    var composer = Composer()
    composer.lexicon = lexicon
    return composer
}

@Test func englishOnlyWhereRomajiCannotRead() {
    #expect(lexicon.split("react", final: false) == [.english("React")])
    #expect(lexicon.split("typescript", final: true) == [.english("TypeScript")])
    #expect(lexicon.split("nextjs", final: true) == [.english("Next.js")])
    // Readable as romaji: stays Japanese.
    #expect(lexicon.split("made", final: true) == nil)
    #expect(lexicon.split("hatesuto", final: true) == nil)
    // Still typing: the t of ぎt may become た.
    #expect(lexicon.split("git", final: false) == nil)
    #expect(lexicon.split("git", final: true) == [.english("git")])
    // Capitals stay as typed.
    #expect(lexicon.split("RUST", final: true) == [.english("RUST")])
}

@Test func englishLiveWhileTyping() {
    var composer = english()
    press(&composer, .text("r"), .text("e"), .text("a"))
    #expect(composer.marked == "れあ")
    press(&composer, .text("c"))
    #expect(composer.marked == "れあc")
    press(&composer, .text("t"))
    #expect(composer.marked == "React")
    press(&composer, .text("w"))
    #expect(composer.marked == "Reactw")
    press(&composer, .text("o"))
    #expect(composer.marked == "Reactを")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "Reactを")
}

@Test func englishBetweenJapanese() {
    var composer = english()
    press(&composer, .text("kanjitorustwo"))
    #expect(composer.marked == "かんじとrustを")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "かんじとrustを")
}

@Test func englishOnEnterAndSpace() {
    var composer = english()
    press(&composer, .text("git"))
    #expect(composer.marked == "ぎt")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "git")

    // Romaji wins, the English word waits on Space.
    press(&composer, .text("made"))
    #expect(composer.marked == "まで")
    press(&composer, .space)
    #expect(composer.marked == "made")
    #expect(composer.page?.candidates == ["まで", "made", "マデ"])
}

@Test func spaceAfterEnglishCommits() {
    var composer = english()
    press(&composer, .text("react"), .space)
    #expect(composer.takeCommitted() == "React" && !composer.isComposing)
    // Still ぎt on screen: Space commits what Enter would.
    press(&composer, .text("git"), .space)
    #expect(composer.takeCommitted() == "git")
    press(&composer, .text("kanjitorust"), .space)
    #expect(composer.takeCommitted() == "かんじとrust")
    // Ending in Japanese: Space converts.
    press(&composer, .text("reactwo"), .space)
    #expect(composer.takeCommitted() == "" && composer.conversion != nil)
    composer.cancel()
    // Live conversion off: Space converts the kana.
    composer.live = false
    press(&composer, .text("react"), .space)
    #expect(composer.takeCommitted() == "" && composer.conversion != nil)
}

@Test func englishEditing() {
    var composer = english()
    press(&composer, .text("react"), .backspace)
    #expect(composer.marked == "れあc")
    press(&composer, .text("t"), .escape)
    #expect(composer.marked == "れあct")
    press(&composer, .escape)
    #expect(!composer.isComposing)
    press(&composer, .text("React"), .function(10))
    #expect(composer.marked == "React")
}

@Test func englishLongerWordAndCapitals() {
    let lexicon = EnglishLexicon(words: ["swift", "claude", "code"], terms: ["SwiftUI"])
    #expect(lexicon.split("swiftuide", final: true) == [.english("SwiftUI"), .romaji(romaji("de"))])
    // code reads as こで; a capital C asks for English.
    #expect(lexicon.split("claudecode", final: true) == [.english("claude"), .romaji(romaji("code"))])
    #expect(lexicon.split("claudeCode", final: true) == [.english("claude"), .english("Code")])
}

func romaji(_ keys: String) -> RomajiBuffer {
    var buffer = RomajiBuffer()
    buffer.type(keys)
    buffer.flush()
    return buffer
}

// MARK: list while typing

@Test func listStaysOpenWhileTyping() {
    var composer = Composer()
    press(&composer, .text("kanji"))
    #expect(composer.marked == "漢字")
    #expect(composer.showsSuggestions && !composer.showsCandidates)
    #expect(composer.page?.candidates == ["漢字", "感じ", "幹事", "かんじ", "カンジ"])
    #expect(composer.page?.selected == 0)
    // Digits type while the list is only showing.
    press(&composer, .text("3"))
    #expect(composer.takeCommitted() == "" && composer.isComposing)
    press(&composer, .backspace, .escape)
    #expect(composer.marked == "かんじ" && composer.page == nil)
}

@Test func listStartsWithTheShownText() {
    var composer = english()
    press(&composer, .text("git"))
    // The shown text first, pending keys included; what Enter commits next.
    #expect(composer.marked == "ぎt")
    #expect(Array(composer.suggestions.prefix(2)) == ["ぎt", "git"])
    // English at the end: Space commits it.
    press(&composer, .space)
    #expect(composer.takeCommitted() == "git")

    // The first row is not shown yet: Space takes it rather than skipping it.
    press(&composer, .text("kan"))
    #expect(composer.marked == "蚊n")
    #expect(Array(composer.suggestions.prefix(2)) == ["蚊n", "缶"])
    press(&composer, .space)
    #expect(composer.marked == "缶" && composer.showsCandidates)
}

@Test func listCanBeTurnedOff() {
    var composer = Composer()
    composer.suggests = false
    press(&composer, .text("kanji"))
    #expect(composer.marked == "漢字" && composer.page == nil)
    press(&composer, .space)
    #expect(composer.marked == "感じ" && composer.showsCandidates)
}

// MARK: nn

func readings(_ keys: String) -> [String] {
    var buffer = RomajiBuffer()
    buffer.type(keys)
    buffer.flush()
    return buffer.readings
}

@Test func nnBeforeVowelReadsBothWays() {
    #expect(readings("hannei") == ["はんねい", "はんえい"])
    #expect(readings("honnya") == ["ほんにゃ", "ほんや"])
    #expect(readings("konnichiha") == ["こんにちは", "こんいちは"])
    // Unambiguous: nnn, n before a consonant, n'.
    #expect(readings("konnnichiha") == ["こんにちは"])
    #expect(readings("kanji") == ["かんじ"])
    #expect(readings("hon'ya") == ["ほんや"])
    #expect(readings("anna").count == 2 && readings("annaianna").count == 4)
}

@Test func nnTakesTheReadingThatConverts() {
    var composer = Composer()
    press(&composer, .text("hannei"))
    #expect(composer.marked == "反映")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "反映")
}

// MARK: corrections to learn

@Test func choosingAnotherCandidateIsACorrection() {
    var composer = Composer()
    press(&composer, .text("kanji"), .space)
    #expect(composer.marked == "感じ")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "感じ")
    #expect(composer.takeSelections() == [Composer.Selection(readings: ["かんじ"], shown: "漢字", chosen: "感じ")])
    #expect(composer.takeSelections().isEmpty)
}

@Test func everyWayOfCommittingRecordsTheCorrection() {
    var digit = Composer()
    press(&digit, .text("kanji"), .space, .text("3"))
    #expect(digit.takeSelections().map(\.chosen) == ["幹事"])
    var typing = Composer()
    press(&typing, .text("kanji"), .space, .text("w"))
    #expect(typing.takeSelections().map(\.chosen) == ["感じ"])
    var focus = Composer()
    press(&focus, .text("kanji"), .space)
    focus.commitAll(convert: fakeConvert)
    #expect(focus.takeSelections().map(\.chosen) == ["感じ"])
    var classicSecond = classic()
    press(&classicSecond, .text("kanji"), .space, .space, .enter)
    #expect(classicSecond.takeSelections().map(\.shown) == ["漢字"])
}

@Test func theFirstCandidateAndTransformsAreNotLearned() {
    var first = Composer()
    press(&first, .text("kanji"), .enter)
    #expect(first.takeSelections().isEmpty)
    var back = Composer()
    press(&back, .text("kanji"), .space, .up, .enter)
    #expect(back.takeCommitted() == "漢字")
    #expect(back.takeSelections().isEmpty)
    var transform = Composer()
    press(&transform, .text("kanji"), .function(7), .enter)
    #expect(transform.takeCommitted() == "カンジ")
    #expect(transform.takeSelections().isEmpty)
    var escape = Composer()
    press(&escape, .text("kanji"), .space, .escape, .escape)
    #expect(escape.takeSelections().isEmpty)
}

// MARK: punctuation and marks

func kana(_ keys: String, style: SymbolStyle) -> String {
    var buffer = RomajiBuffer(style: style)
    buffer.type(keys)
    buffer.flush()
    return buffer.kana
}

@Test func punctuationFollowsTheStyle() {
    let expected: [SymbolStyle.Punctuation: String] = [
        .japanese: "こーひー、おちゃ。",
        .western: "こーひー，おちゃ．",
        .commaPeriod: "こーひー、おちゃ．",
        .westernComma: "こーひー，おちゃ。",
        .half: "こーひー,おちゃ.",
    ]
    #expect(expected.count == SymbolStyle.Punctuation.allCases.count)
    for (punctuation, text) in expected {
        #expect(kana("ko-hi-,ocha.", style: SymbolStyle(punctuation: punctuation)) == text)
    }
    #expect(kana("ko-hi-,ocha.") == "こーひー、おちゃ。")
}

@Test func punctuationBetweenDigitsStaysAsTyped() {
    #expect(kana("4.3") == "4.3")
    #expect(kana("1,000en") == "1,000えん")
    #expect(kana("4.3", style: SymbolStyle(punctuation: .western)) == "4.3")
    // Not before a digit: the style's marks.
    #expect(kana("100.") == "100。")
    #expect(kana("3,4.desu") == "3,4。です")
    #expect(kana("4.a") == "4。あ")
    #expect(kana("a.3") == "あ。3")
    #expect(kana("100.", style: SymbolStyle(punctuation: .western)) == "100．")
}

@Test func punctuationAfterADigitWaits() {
    var buffer = RomajiBuffer()
    buffer.type("4.")
    #expect(buffer.display == "4.")
    buffer.type("3")
    #expect(buffer.kana == "4.3")
    // Deleting the 3 lets the . wait again.
    buffer.deleteBackward()
    #expect(buffer.display == "4.")
    buffer.type("a")
    #expect(buffer.kana == "4。あ")
    buffer.deleteBackward()
    buffer.type("5")
    #expect(buffer.kana == "4.5")
    buffer.deleteBackward()
    buffer.deleteBackward()
    #expect(buffer.display == "4")

    var composer = Composer()
    press(&composer, .text("4.3"))
    #expect(composer.marked == "4.3")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "4.3")
    press(&composer, .text("100."), .enter)
    #expect(composer.takeCommitted() == "100。")
}

@Test func marksFollowTheStyle() {
    #expect(kana("nani!?") == "なに！？")
    #expect(kana("nani!?", style: SymbolStyle(marks: .half)) == "なに!?")
    // The other symbols do not change.
    #expect(kana("[a]/~", style: SymbolStyle(punctuation: .half, marks: .half)) == "「あ」・〜")
}

@Test func composerTypesWithTheStyle() {
    var composer = Composer()
    composer.style = SymbolStyle(punctuation: .half, marks: .half)
    // The fake converter knows no reading with a period: the kana stays.
    press(&composer, .text("kanji."))
    #expect(composer.buffer.readings == ["かんじ."])
    #expect(composer.marked == "かんじ.")
    press(&composer, .enter)
    #expect(composer.takeCommitted() == "かんじ.")
    // After a commit the next composition keeps the style.
    press(&composer, .text("desu!"), .enter)
    #expect(composer.takeCommitted() == "です!")
}

@Test func englishKeepsTheStyle() {
    var composer = english()
    composer.style = SymbolStyle(punctuation: .western)
    press(&composer, .text("react."), .enter)
    #expect(composer.takeCommitted() == "React．")
}
