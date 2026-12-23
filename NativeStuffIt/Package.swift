// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent`.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// StuffIt archives (Writeups/StuffIt-Plan-2026-12-12.md): the classic container (StuffIt 1.5–4.5) and its methods,
// then StuffIt 5, self-extractors, and StuffIt X; and Compact Pro's container, which holds what they do. The codecs are BytesCompression's, reached through `Decompressor`.
// All Swift.
let package = Package(
    name: "NativeStuffIt",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeStuffIt", targets: ["NativeStuffIt"]),
    ],
    // `SyscallCounting` turns on Disk's trait of that name: the benchmarks then report Disk's file system calls.
    traits: [
        .trait(name: "SyscallCounting", description: "Count Disk's file system calls (the benchmarks' `Disk syscalls` metric)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
    ],
    targets: [
        .target(
            name: "NativeStuffIt",
            dependencies: [
                // Byte cursors, CRC-16/ARC.
                .product(name: "Bytes", package: "Bytes"),
                // The containers' fixed headers as `@BinaryRecord`s.
                .product(name: "BytesMacros", package: "Bytes"),
                // Waiting for a solid stream another writer decodes.
                .product(name: "BytesAsync", package: "Bytes"),
                // MD5, for StuffIt 5's password key.
                .product(name: "BytesCrypto", package: "Bytes"),
                // The methods' decoders, through `Decompressor`.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // The mapped archive (`MappedFile`), Mac names, dates, and Finder info; later, writing the tree.
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeStuffItTests",
            dependencies: [
                "NativeStuffIt",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                // Compact Pro archives and streams written for the tests.
                .product(name: "StuffItTestArchives", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "NativeStuffItBenchmarks",
            dependencies: [
                "NativeStuffIt",
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeStuffItBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
