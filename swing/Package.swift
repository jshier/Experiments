// swift-tools-version: 6.4

import PackageDescription

// As swurl's and swerf's: Swift 6 language mode, and the upcoming features the Bytes libraries use.
let commonSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]
// Everything but the tests: every `unsafe` expression marked, with its reason.
let strictSettings: [SwiftSetting] = commonSettings + [.strictMemorySafety()]

// macOS' ping in Swift (Writeups/Swing-Plan-2026-12-25.md).
let package = Package(
    name: "swing",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "swing", targets: ["swing"]),
        // What a run is without its socket, for the benchmarks (a package of their own).
        .library(name: "SwingCore", targets: ["SwingCore"]),
    ],
    dependencies: [
        // As swurl's: the fork's local `combined` branch, through a mirror (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["Macros"]),
        .package(path: "../Bytes"),
    ],
    targets: [
        // Packets, times, and text, without any I/O.
        .target(name: "SwingCore", dependencies: [.product(name: "Bytes", package: "Bytes")], swiftSettings: strictSettings),
        // The command line, the socket, and the loop.
        .target(
            name: "SwingCommand",
            dependencies: [
                "SwingCore",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCommandLine", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "swing",
            dependencies: ["SwingCommand"],
            swiftSettings: strictSettings,
            // SwiftPM links Foundation into every program; what nothing uses is dropped.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip_dylibs"])]
        ),
        .testTarget(
            name: "SwingCoreTests",
            dependencies: ["SwingCore", .product(name: "Bytes", package: "Bytes"), .product(name: "BytesTestSupport", package: "Bytes")],
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "SwingCommandTests",
            dependencies: [
                "SwingCommand", "SwingCore",
                // The program itself, run beside /sbin/ping.
                "swing",
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings
        ),
    ]
)
