// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Ryu",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RyuKit", targets: ["RyuKit"]),
        .executable(name: "ryu-mac", targets: ["ryu-mac"]),
        .executable(name: "RyuIME", targets: ["RyuIME"]),
    ],
    targets: [
        // Conversion engine: Mozc lattice + pair-table ranking, ported from ryu-core.
        .target(name: "RyuKit"),
        // Keystrokes to composition state; no InputMethodKit, so it is testable.
        .target(name: "RyuInput"),
        // Choosing and verifying releases for the updater; no network or AppKit, so it is testable.
        .target(name: "RyuUpdate"),
        .executableTarget(name: "ryu-mac", dependencies: ["RyuKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Signs release archives (CI) and makes the signing key (once).
        .executableTarget(name: "ryu-sign", dependencies: ["RyuUpdate"]),
        .executableTarget(name: "RyuIME", dependencies: ["RyuKit", "RyuInput", "RyuUpdate"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RyuKitTests", dependencies: ["RyuKit"]),
        .testTarget(name: "RyuInputTests", dependencies: ["RyuInput"]),
        .testTarget(name: "RyuUpdateTests", dependencies: ["RyuUpdate"]),
    ]
)
