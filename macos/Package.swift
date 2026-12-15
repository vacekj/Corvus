// swift-tools-version:5.10
import Foundation
import PackageDescription

// Everything of the app that is Rust is one static library, signal-backend/corvus-core: the Signal
// backend (run inside the app), the history store's key wrapping and SQLCipher. Build it first:
//   cargo build --release --locked --manifest-path ../signal-backend/Cargo.toml -p corvus-core
// (scripts/build-app.sh does that).
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let cargoTarget = ProcessInfo.processInfo.environment["CARGO_TARGET_DIR"]
    ?? packageDir.appendingPathComponent("../signal-backend/target").standardized.path
let rustLibDir = cargoTarget + "/release"

// Local release builds compile file by file (incremental) instead of the whole module at once: a change to
// one file took a minute to build, and now takes seconds. CI and CORVUS_WMO=1 builds optimize the whole module.
let env = ProcessInfo.processInfo.environment
let wholeModule = env["CI"] != nil || env["CORVUS_WMO"] == "1"
let appSwiftSettings: [SwiftSetting] = wholeModule ? [] : [.unsafeFlags(["-no-whole-module-optimization"], .when(configuration: .release))]

let package = Package(
    name: "CorvusMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "corvus", targets: ["CorvusMac"]),
        .executable(name: "corvus-agent", targets: ["CorvusAgent"]),
        .executable(name: "corvus-telegram", targets: ["CorvusTelegram"]),
        .executable(name: "corvus-whisper", targets: ["CorvusWhisper"]),
    ],
    dependencies: [
        // On-device speech recognition (Whisper on Core ML) for corvus-whisper.
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.1"),
    ],
    targets: [
        .systemLibrary(name: "CHistoryStore", path: "Sources/CHistoryStore"),
        // SQLCipher's C interface for the history database (the library is in the Rust static library).
        .systemLibrary(name: "CSQLCipher", path: "Sources/CSQLCipher"),
        .target(
            name: "CorvusCore",
            dependencies: ["CHistoryStore", "CSQLCipher"],
            swiftSettings: appSwiftSettings,
            linkerSettings: [
                .unsafeFlags(["-L", rustLibDir]),
                // What the Rust library needs of the system (cargo rustc -- --print native-static-libs, and
                // BoringSSL's C++).
                .linkedFramework("Security"), .linkedFramework("CoreFoundation"), .linkedFramework("SystemConfiguration"),
                .linkedLibrary("iconv"), .linkedLibrary("c++"),
            ]
        ),
        .executableTarget(
            name: "CorvusMac",
            dependencies: ["CorvusCore"],
            resources: [.process("Resources")],
            swiftSettings: appSwiftSettings
        ),
        // MCP server / CLI for AI agents: relays to the running app (AgentServer.swift), links nothing else.
        .executableTarget(name: "CorvusAgent"),
        // TDLib in a process of its own (Telegram sticker packs): its faults cannot end the app.
        .executableTarget(name: "CorvusTelegram"),
        // Whisper speech recognition in a process of its own: transcripts of voice messages. The model
        // (gigabytes in memory) is let go when the process exits after a while without work.
        .executableTarget(name: "CorvusWhisper", dependencies: [.product(name: "WhisperKit", package: "WhisperKit")]),
        .testTarget(
            name: "CorvusCoreTests",
            dependencies: ["CorvusCore"]
        ),
    ]
)
