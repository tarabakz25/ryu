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
        .executableTarget(name: "ryu-mac", dependencies: ["RyuKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "RyuIME", dependencies: ["RyuKit", "RyuInput"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RyuKitTests", dependencies: ["RyuKit"]),
        .testTarget(name: "RyuInputTests", dependencies: ["RyuInput"]),
    ]
)
