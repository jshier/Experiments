// swift-tools-version: 6.4

import PackageDescription

// Swift 6 language mode, and the upcoming features Bytes and HTTPBytes use: imports internal unless `public import`, async
// functions on their caller's executor unless `@concurrent` (`NonisolatedNonsendingByDefault`), no default actor, and the
// rest of Swift 7's set.
let commonSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    // `@_lifetime`: views of the receive buffer.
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

// curl in Swift: HTTP on HTTPBytes and the Bytes libraries.
let package = Package(
    name: "swurl",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "swurl", targets: ["swurl"]),
        // The engine, for the benchmarks (a package of their own).
        .library(name: "SwurlCore", targets: ["SwurlCore"]),
        // JSON in its responses and requests, which the command has no use for.
        .library(name: "SwurlJSON", targets: ["SwurlJSON"]),
        // What Tools/fuzz makes targets of: its readers of cookies, lists, answers, and files.
        .library(name: "SwurlFuzzing", targets: ["SwurlFuzzing"]),
    ],
    dependencies: [
        // The fork's local `combined` branch, through a mirror: upstream's main and the improvements proposed to it, with
        // `@DirectParsing` (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["Macros"]),
        .package(path: "../Bytes"),
        .package(path: "../HTTPBytes"),
    ],
    targets: [
        // Resolving, connecting, sending a request, reading its response: the only code here that does I/O.
        .target(
            name: "SwurlCore",
            dependencies: [
                // Sockets, their events, threads, and clocks.
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesSocketsAsync", package: "Bytes"),
                // Tasks that wait for each other.
                .product(name: "BytesWaiting", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTLS", package: "Bytes"),
                .product(name: "BytesQUIC", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                // `Authorization: Basic`.
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "HTTP1", package: "HTTPBytes"),
                .product(name: "HTTP2", package: "HTTPBytes"),
                .product(name: "HTTP3", package: "HTTPBytes"),
                .product(name: "HTTPPayload", package: "HTTPBytes"),
                .product(name: "WebSocket", package: "HTTPBytes"),
                .product(name: "WebSocketDeflate", package: "HTTPBytes"),
                .product(name: "WebTransport", package: "HTTPBytes"),
                // Files read and replaced whole.
                .product(name: "FileBytes", package: "Bytes"),
            ],
            swiftSettings: strictSettings
        ),
        .target(
            name: "SwurlJSON",
            dependencies: [
                "SwurlCore",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
            ],
            swiftSettings: strictSettings
        ),
        // The command line: curl's options, output, messages, and exit codes.
        .target(
            name: "SwurlCommand",
            dependencies: [
                "SwurlCore",
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                // `strftime`'s formats, in `-w`.
                .product(name: "BytesCommandLine", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "FileBytes", package: "Bytes"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "swurl",
            dependencies: ["SwurlCommand"],
            swiftSettings: strictSettings,
            // SwiftPM links Foundation into every program; what nothing uses is dropped.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip_dylibs"])]
        ),
        .target(
            name: "SwurlFuzzing",
            dependencies: ["SwurlCommand", "SwurlCore", .product(name: "Bytes", package: "Bytes"), .product(name: "BytesCrypto", package: "Bytes")],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "SwurlCoreTests",
            dependencies: [
                "SwurlCore",
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTLS", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
                .product(name: "BytesQUICTestSupport", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "HTTP3", package: "HTTPBytes"),
                .product(name: "WebSocket", package: "HTTPBytes"),
                .product(name: "WebSocketDeflate", package: "HTTPBytes"),
                .product(name: "WebTransport", package: "HTTPBytes"),
            ],
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "SwurlCommandTests",
            dependencies: [
                "SwurlCommand", "SwurlCore", "SwurlJSON",
                // The program itself, run beside curl (`Parity`).
                "swurl",
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesQUICTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
            ],
            swiftSettings: commonSettings
        ),
    ]
)
