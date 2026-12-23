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

// Microsoft cabinets (.cab): the container, sets of them, and the ones in self-extracting programs. The codecs (MSZIP, LZX,
// Quantum) are BytesCompression's `CabinetDecoder`. All Swift.
let package = Package(
    name: "NativeCab",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeCab", targets: ["NativeCab"]),
    ],
    // `SyscallCounting` turns on Disk's trait of that name: the benchmarks then report Disk's file system calls.
    traits: [
        .trait(name: "SyscallCounting", description: "Count Disk's file system calls (the benchmarks' `Disk syscalls` metric)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        // `cabinet-pack`'s command line.
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
    ],
    targets: [
        .target(
            name: "NativeCab",
            dependencies: [
                // Byte reads, code page 1252.
                .product(name: "Bytes", package: "Bytes"),
                // The headers as `@BinaryRecord`s.
                .product(name: "BytesMacros", package: "Bytes"),
                // Folders decoded apart from the writers: `SolidStreamTable`, the pool, the budget.
                .product(name: "BytesAsync", package: "Bytes"),
                // MSZIP, LZX, and Quantum.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // Writing the tree; the mapped cabinets; programs' sections and resources; DOS dates.
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeCabTests",
            dependencies: [
                "NativeCab",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "NativeCabBenchmarks",
            dependencies: [
                "NativeCab",
                .product(name: "Disk", package: "Disk"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeCabBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // Makes the `cabinet-large` test data (Tools/test-data).
        .executableTarget(
            name: "cabinet-pack",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
            ],
            path: "Fixtures/CabinetPack",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
