import Foundation
import RyuInput
import RyuKit

/// `Ryu.app/Contents/MacOS/Ryu --self-test`: load the bundled engine and
/// drive the composer without InputMethodKit.
func selfTest() -> Bool {
    Engine.shared.loadNow()
    guard let loaded = Engine.shared.converter else {
        print("engine failed to load")
        return false
    }
    // The user's own learning stays out of the checks.
    let converter = Converter(dictionary: loaded.dictionary, scorer: loaded.scorer)
    print("table:", converter.scorer == nil ? "missing" : "loaded")
    var ok = converter.scorer != nil
    func type(_ keys: String, left: String = "", right: String = "", with converter: Converter = converter,
              style: SymbolStyle = .standard) -> String {
        // Live conversion: convert on every key, Enter commits what is shown.
        var composer = Composer()
        composer.lexicon = Engine.shared.lexicon
        composer.style = style
        let convert = { converter.convert(readings: $0, left: left, right: right) }
        for character in keys { _ = composer.handle(.text(String(character)), convert: convert) }
        let shown = composer.marked
        _ = composer.handle(.enter, convert: convert)
        let committed = composer.takeCommitted()
        if shown != committed { print("note: shown \(shown) but committed \(committed)") }
        return committed
    }
    // Shown only: the table ranks 今日はイイ天気ですね first here, as the Rust side does.
    print("info", "kyouhaiitenkidesune →", type("kyouhaiitenkidesune"))
    print("english:", Engine.shared.lexicon == nil ? "missing" : "loaded")
    // Live conversion and the list while typing convert on every key.
    let long = "kinounokaigidekimattakotowominnnanikyouyuusurutamenimemowotsukuttekudasai"
    let started = Date()
    _ = type(long)
    let perKey = Date().timeIntervalSince(started) * 1000 / Double(long.count)
    print("info", String(format: "%.2f ms per key over %d keys", perKey, long.count))
    ok = ok && Engine.shared.lexicon != nil
    print("info", "reactwotsukau →", type("reactwotsukau"))
    let checks: [(keys: String, left: String, right: String, expected: String)] = [
        ("gakkou", "", "", "学校"),
        ("sentakusuru", "洗濯機を回して、", "", "洗濯する"),
        ("sentakusuru", "選択肢の中から一つを", "", "選択する"),
        ("react", "", "", "React"),
        ("typescript", "", "", "TypeScript"),
        ("made", "", "", "まで"),
        ("hannei", "", "", "反映"),
        ("konnnichiha", "", "", "こんにちは"),
    ]
    for check in checks {
        let result = type(check.keys, left: check.left, right: check.right)
        let pass = result == check.expected
        ok = ok && pass
        print(pass ? "ok  " : "FAIL", "[\(check.left)]", check.keys, "→", result)
    }
    // Symbols follow the preferences.
    let half = type("kanji.", style: SymbolStyle(punctuation: .half, marks: .half))
    let western = type("kanji,desu!", style: SymbolStyle(punctuation: .western))
    // Compared with the same keys' conversion: the learning file may rank 感じ first.
    let word = type("kanji")
    let symbols = half == word + "." && western == word + "，です！"
    ok = ok && symbols
    print(symbols ? "ok  " : "FAIL", "symbols: kanji. → \(half), kanji,desu! → \(western)")
    // A registered word (in memory only) comes first when its reading is typed whole.
    let words = UserDictionary(words: [UserWord(reading: "ほげぴよ", surface: "HogePiyo", pos: .properNoun),
                                       UserWord(reading: "きしゃ", surface: "輝社", pos: .organization)])
    let registered = Converter(dictionary: loaded.dictionary, scorer: loaded.scorer, userDictionary: words)
    let whole = type("hogepiyo", with: registered)
    let homophone = type("kisha", with: registered)
    let userFirst = whole == "HogePiyo" && homophone == "輝社"
    ok = ok && userFirst
    print(userFirst ? "ok  " : "FAIL", "user dictionary: hogepiyo → \(whole), kisha → \(homophone)")
    print("info", "hogepiyodesu →", type("hogepiyodesu", with: registered), "(registered word inside a sentence)")
    // Learning, in memory only: Space to the second candidate, Enter, and the
    // same keys in the same context then give it first.
    let learner = Converter(dictionary: loaded.dictionary, scorer: loaded.scorer, user: UserModel())
    let left = "今日は朝から"
    var composer = Composer()
    let convert = { learner.convert(readings: $0, left: left, right: "") }
    for character in "sentakusuru" { _ = composer.handle(.text(String(character)), convert: convert) }
    let before = composer.marked
    _ = composer.handle(.space, convert: convert)
    _ = composer.handle(.enter, convert: convert)
    let chosen = composer.takeCommitted()
    for selection in composer.takeSelections() {
        learner.learn(readings: selection.readings, left: left, right: "", shown: selection.shown, chosen: selection.chosen)
    }
    let after = type("sentakusuru", left: left, with: learner)
    let learned = chosen != before && after == chosen
    ok = ok && learned
    let weights = learner.user!.snapshot
    print(learned ? "ok  " : "FAIL", "learning [\(left)] sentakusuru: \(before) → chose \(chosen) → \(after)",
          "(\(weights.pairCount) pairs, \(weights.wordCount) words, \(learner.user!.encoded(vocab: loaded.scorer!.table.vocab).count) bytes)")
    return ok
}
