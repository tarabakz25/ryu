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
        let convert = { converter.convert($0, left: left, right: right) }
        for character in keys { _ = composer.handle(.text(String(character)), convert: convert) }
        let shown = composer.marked
        _ = composer.handle(.enter, convert: convert)
        let committed = composer.takeCommitted()
        if shown != committed { print("note: shown \(shown) but committed \(committed)") }
        return committed
    }
    // Shown only: the table ranks 今日はイイ天気ですね first here, as the Rust side does.
    print("info", "kyouhaiitenkidesune →", type("kyouhaiitenkidesune"))
    let checks: [(keys: String, left: String, right: String, expected: String)] = [
        ("gakkou", "", "", "学校"),
        ("sentakusuru", "洗濯機を回して、", "", "洗濯する"),
        ("sentakusuru", "選択肢の中から一つを", "", "選択する"),
    ]
    for check in checks {
        let result = type(check.keys, left: check.left, right: check.right)
        let pass = result == check.expected
        ok = ok && pass
        print(pass ? "ok  " : "FAIL", "[\(check.left)]", check.keys, "→", result)
    }
    return ok
}
