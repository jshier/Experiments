// swift-tools-version: 6.4

import PackageDescription

// As swurl's: Swift 6 language mode, and the upcoming features the Bytes libraries use.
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

// iperf3 in Swift: client and server (Writeups/Swerf-Plan-2026-12-24.md).
let package = Package(
    name: "swerf",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "swerf", targets: ["swerf"]),
        // The engine, for the benchmarks (a package of their own).
        .library(name: "SwerfCore", targets: ["SwerfCore"]),
    ],
    dependencies: [
        // As swurl's: the fork's local `combined` branch, through a mirror (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["Macros"]),
        .package(path: "../Bytes"),
    ],
    targets: [
        // iperf3's protocol, the threads that move bytes, and what they count: all the I/O there is.
        .target(
            name: "SwerfCore",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                // `--username` and `--rsa-public-key-path`: the token, encrypted.
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "FileBytes", package: "Bytes"),
            ],
            swiftSettings: strictSettings
        ),
        // The command line: iperf3's options, reports, messages, and exit codes.
        .target(
            name: "SwerfCommand",
            dependencies: [
                "SwerfCore",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCommandLine", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesTerminal", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "FileBytes", package: "Bytes"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "swerf",
            dependencies: ["SwerfCommand"],
            swiftSettings: strictSettings,
            // SwiftPM links Foundation into every program; what nothing uses is dropped.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip_dylibs"])]
        ),
        // What the tests share: sockets, keys, and the programs run beside each other.
        .target(
            name: "SwerfTestSupport",
            dependencies: [.product(name: "BytesTestSupport", package: "Bytes"), .product(name: "BytesSockets", package: "Bytes"), .product(name: "BytesJSON", package: "Bytes")],
            path: "Tests/SwerfTestSupport",
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "SwerfCoreTests",
            dependencies: [
                "SwerfCore", "SwerfTestSupport",
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "SwerfCommandTests",
            dependencies: [
                "SwerfCommand", "SwerfCore", "SwerfTestSupport",
                // The program itself, run beside iperf3.
                "swerf",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings
        ),
    ]
)
