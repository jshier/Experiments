// swift-tools-version: 6.4

import PackageDescription

// swurl's benchmarks, a package of their own so that the tool builds without their references. Whole programs are compared by
// `../compare`. From the root of swurl, `mise run bench` checks the gates and `mise run libraries` measures the libraries.
let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "SwurlBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../HTTPBytes"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
        // package-benchmark's commands don't have `@DirectParsing`: the fork parses such types only with this trait (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["DynamicParsing"]),
        .package(url: "https://github.com/swift-server/async-http-client", from: "1.37.1"),
    ],
    targets: [
        // libcurl's easy interface, whose option setter is variadic C.
        .target(name: "CCurl", linkerSettings: [.linkedLibrary("curl")]),
        // Rust's clients, from a library `Rust/build` makes: loaded if it's there.
        .target(name: "CRustClients"),
        // swurl's client and a request, for both suites.
        .target(
            name: "SwurlRequester",
            dependencies: [.product(name: "SwurlCore", package: "swurl"), .product(name: "Bytes", package: "Bytes"), .product(name: "HTTPBytes", package: "HTTPBytes")],
            swiftSettings: settings
        ),
        // What a connection costs in memory, against `../footprint.tsv`: `mise run footprint`.
        .executableTarget(
            name: "Footprint",
            dependencies: [
                .product(name: "SwurlCore", package: "swurl"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesQUICTestSupport", package: "Bytes"),
            ],
            swiftSettings: settings
        ),
        // What requests with credentials leave of them in memory: `mise run scan`.
        .executableTarget(
            name: "CredentialScan",
            dependencies: [
                "SwurlRequester",
                .product(name: "SwurlCore", package: "swurl"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesSecretScan", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "HTTP2", package: "HTTPBytes"),
            ],
            swiftSettings: settings
        ),
        // What an app that asks one server gets, by protocol, connections, and sockets, and a network path with delay, loss, and a rate for it: `../choices`.
        .executableTarget(
            name: "ClientChoices",
            dependencies: [.product(name: "SwurlCore", package: "swurl"), .product(name: "Bytes", package: "Bytes"), .product(name: "HTTPBytes", package: "HTTPBytes")],
            swiftSettings: settings
        ),
        .executableTarget(name: "DelayRelay"),
        // The gates: swurl alone, against a server in the same process.
        .executableTarget(
            name: "SwurlBenchmarks",
            dependencies: [
                "SwurlRequester",
                .product(name: "SwurlCore", package: "swurl"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Benchmarks/SwurlBenchmarks",
            swiftSettings: settings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // The comparison: swurl, libcurl, URLSession, AsyncHTTPClient, and Rust's hyper, reqwest, ureq, and h3, against `../servers`.
        .executableTarget(
            name: "LibraryBenchmarks",
            dependencies: [
                "CCurl",
                "CRustClients",
                "SwurlRequester",
                .product(name: "SwurlCore", package: "swurl"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/LibraryBenchmarks",
            swiftSettings: settings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
