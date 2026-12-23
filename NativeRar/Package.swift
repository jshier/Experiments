// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan, the header reader) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent` (every one here is annotated).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// RAR archives (RESULTS.md has the record): RAR5's container (RAR 5.0–7.x), volume sets, and extraction
// through Disk. The decoder is BytesCompression's `RAR5Decoder`; RAR 1.5–4.x archives are detected and refused for
// now (step 4). All Swift.
let package = Package(
    name: "NativeRar",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeRar", targets: ["NativeRar"]),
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
            name: "NativeRar",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                // `RAR5Decoder`.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // BLAKE2sp, RAR5's file hash; later AES-256-CBC and PBKDF2-HMAC-SHA256 (encryption).
                .product(name: "BytesCrypto", package: "Bytes"),
                // Waits between the stream workers and the writers.
                .product(name: "BytesAsync", package: "Bytes"),
                // Writing the tree, and the mapped volumes (`MappedFile`).
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeRarTests",
            dependencies: [
                "NativeRar",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                // `.diskLifetimes`.
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "NativeRarBenchmarks",
            dependencies: [
                "NativeRar",
                .product(name: "Disk", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeRarBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
