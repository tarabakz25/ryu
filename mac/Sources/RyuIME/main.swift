import AppKit
import InputMethodKit

// Input method host. The engine (dictionary + pair table) loads in the
// background; until it is ready, Space offers only hiragana and katakana.
if CommandLine.arguments.contains("--self-test") {
    exit(selfTest() ? 0 : 1)
}
// `Ryu.app/Contents/MacOS/Ryu --update`: check once and install, without restarting a running copy.
if CommandLine.arguments.contains("--update") {
    exit(Updater.shared.checkFromCommandLine() ? 0 : 1)
}
if let at = CommandLine.arguments.firstIndex(of: "--install-archive"), CommandLine.arguments.count == at + 3 {
    exit(Updater.shared.installFromCommandLine(archive: CommandLine.arguments[at + 1],
                                               signature: CommandLine.arguments[at + 2]) ? 0 : 1)
}

let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String ?? "Ryu_Connection"
guard let server = IMKServer(name: connectionName, bundleIdentifier: Bundle.main.bundleIdentifier) else {
    NSLog("Ryu: cannot start IMKServer \(connectionName)")
    exit(1)
}
Engine.shared.load()
Updater.shared.start()
withExtendedLifetime(server) {
    NSApplication.shared.run()
}
