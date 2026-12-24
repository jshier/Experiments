// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent` (every one here is annotated).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// The classic Mac encodings Archive Utility opens (NativeArchives/RESULTS.md, step 6): MacBinary I–III,
// BinHex 4.0, uuencode (and `begin-base64`), AppleSingle and AppleDouble, decoded on Bytes and written by Disk.
let package = Package(
    name: "NativeMacEncodings",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeMacEncodings", targets: ["NativeMacEncodings"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        .package(path: "../Bytes"),
        .package(path: "../Disk"),
    ],
    targets: [
        .target(
            name: "NativeMacEncodings",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                // The records: MacBinary's header, BinHex's fields, Finder info.
                .product(name: "BytesMacros", package: "Bytes"),
                // `begin-base64`'s lines: the vectorized decoder.
                .product(name: "BytesBase64", package: "Bytes"),
                // The folder a split file's parts are in.
                .product(name: "FileBytes", package: "Bytes"),
                // The decoded pieces' pool (`AsyncIndexPool`), clocks.
                .product(name: "BytesAsync", package: "Bytes"),
                // Reading the input (`MappedFile`) and writing what it holds.
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        // The tests' and benchmarks' encoders (no product: this package's own).
        .target(
            name: "NativeMacEncodingsTestSupport",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeMacEncodingsTests",
            dependencies: [
                "NativeMacEncodings", "NativeMacEncodingsTestSupport",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                // Reading extracted trees: items, extended attributes.
                .product(name: "DiskTestSupport", package: "Disk"),
                // `.diskLifetimes`.
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            // The fixtures' generator (its output is TestData/mac-encodings).
            exclude: ["Fixtures"],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "NativeMacEncodingsBenchmarks",
            dependencies: [
                "NativeMacEncodings", "NativeMacEncodingsTestSupport",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeMacEncodingsBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
