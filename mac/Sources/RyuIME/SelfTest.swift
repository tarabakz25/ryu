import Foundation
import RyuInput

/// `Ryu.app/Contents/MacOS/Ryu --self-test`: load the bundled engine and
/// drive the composer without InputMethodKit.
func selfTest() -> Bool {
    Engine.shared.loadNow()
    guard let converter = Engine.shared.converter else {
        print("engine failed to load")
        return false
    }
    print("table:", converter.scorer == nil ? "missing" : "loaded")
    var ok = converter.scorer != nil
    func type(_ keys: String, left: String = "", right: String = "") -> String {
        // Live conversion: convert on every key, Enter commits what is shown.
        var composer = Composer()
        composer.lexicon = Engine.shared.lexicon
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
        ("konnichiha", "", "", "こんにちは"),
    ]
    for check in checks {
        let result = type(check.keys, left: check.left, right: check.right)
        let pass = result == check.expected
        ok = ok && pass
        print(pass ? "ok  " : "FAIL", "[\(check.left)]", check.keys, "→", result)
    }
    return ok
}
