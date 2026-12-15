import AppKit
import InputMethodKit

// Input method host. The engine (dictionary + pair table) loads in the
// background; until it is ready, Space offers only hiragana and katakana.
if CommandLine.arguments.contains("--self-test") {
    exit(selfTest() ? 0 : 1)
}

let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String ?? "Ryu_Connection"
guard let server = IMKServer(name: connectionName, bundleIdentifier: Bundle.main.bundleIdentifier) else {
    NSLog("Ryu: cannot start IMKServer \(connectionName)")
    exit(1)
}
Engine.shared.load()
withExtendedLifetime(server) {
    NSApplication.shared.run()
}
