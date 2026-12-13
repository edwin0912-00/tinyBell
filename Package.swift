// swift-tools-version:5.5
import PackageDescription

// tinyBell - open parental-control agent for a child's Intel Mac.
// Deployment target macOS 10.13 (set in the Makefile for the on-device build).
// TinyBellCore stays pure Foundation so it builds and tests on any host.
let package = Package(
    name: "tinybell",
    // Target Mac runs 13.7.2 (owner, 2026-10-31); 10.15 brings
    // URLSessionWebSocketTask and Network.framework WebSockets.
    platforms: [.macOS(.v10_15)],
    targets: [
        .target(name: "TinyBellCore"),
        .executableTarget(name: "tinybelld", dependencies: ["TinyBellCore"]),
        // Info.plist is linked into the binary: macOS shows the microphone
        // prompt only for executables that state why they need it.
        .executableTarget(name: "tinybell-screen", dependencies: ["TinyBellCore"],
                          exclude: ["Info.plist"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                                                         "-Xlinker", "__info_plist",
                                                         "-Xlinker", "Sources/tinybell-screen/Info.plist"])]),
        // Walkie-talkie relay that runs on the home server (see docs/intercom-protocol.md).
        .executableTarget(name: "tinybell-relay", dependencies: ["TinyBellCore"]),
        .testTarget(name: "TinyBellCoreTests", dependencies: ["TinyBellCore"]),
    ]
)
