// swift-tools-version: 6.4

import PackageDescription

let commonSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// Fuzzing of this repository's own decoders and parsers, in process and guided by coverage: what `Tools/fuzz` builds, with a sanitizer and
// `-sanitize-coverage` (without those it runs, and sees no edges). It depends on what it tests, and nothing depends on it.
//
// Not strict memory safety: the harness is a test, and hands out raw memory of an exact size on purpose.
let package = Package(
    name: "Fuzzing",
    platforms: [.macOS(.v27)],
    products: [.executable(name: "fuzz", targets: ["fuzz"])],
    dependencies: [
        // As NativeArchives': the fork's local `combined` branch, through a mirror (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["Macros"]),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../BytesImage"),
        .package(path: "../Disk"),
        .package(path: "../HTTPBytes"),
        .package(path: "../NativeArchives"),
        .package(path: "../swurl"),
    ],
    targets: [
        // The coverage callbacks, and a handler for signals.
        .target(name: "CFuzzCoverage"),
        // The loop: inputs, changes to them, the processes, what's found.
        .target(name: "FuzzCore", dependencies: ["CFuzzCoverage", .product(name: "Bytes", package: "Bytes")], swiftSettings: commonSettings),
        // What's fuzzed.
        .target(
            name: "FuzzTargets",
            dependencies: [
                "FuzzCore",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesFuzzing", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesJSONMacros", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "CBrotli", package: "BytesCompression"),
                .product(name: "CBZip2", package: "BytesCompression"),
                .product(name: "CLZMA", package: "BytesCompression"),
                .product(name: "CZstd", package: "BytesCompression"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "InflaterFixtures", package: "BytesCompression"),
                .product(name: "LHATestArchives", package: "BytesCompression"),
                .product(name: "PKZIPTestArchives", package: "BytesCompression"),
                .product(name: "RAR5TestArchives", package: "BytesCompression"),
                .product(name: "StuffItTestArchives", package: "BytesCompression"),
                .product(name: "BytesImage", package: "BytesImage"),
                .product(name: "BytesImageTestSupport", package: "BytesImage"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "HTTP1", package: "HTTPBytes"),
                .product(name: "HTTP2", package: "HTTPBytes"),
                .product(name: "HTTP3", package: "HTTPBytes"),
                .product(name: "HTTPPayload", package: "HTTPBytes"),
                .product(name: "WebSocket", package: "HTTPBytes"),
                .product(name: "WebSocketDeflate", package: "HTTPBytes"),
                .product(name: "NativeArchives", package: "NativeArchives"),
                .product(name: "SwurlFuzzing", package: "swurl"),
            ],
            swiftSettings: commonSettings
        ),
        .executableTarget(
            name: "fuzz",
            dependencies: [
                "FuzzCore", "FuzzTargets",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "FuzzingTests",
            dependencies: ["FuzzCore", "FuzzTargets", .product(name: "Bytes", package: "Bytes"), .product(name: "BytesTestSupport", package: "Bytes")],
            swiftSettings: commonSettings
        ),
    ]
)
