// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan, the readers) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent` (every one here is annotated).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// 7z archives (NativeArchives/RESULTS.md, step 6): the container, every coder 7-Zip writes but the
// experimental ones, and extraction through Disk. All Swift on Bytes' tools (7zAES's AES-256-CBC is BytesCrypto's).
let package = Package(
    name: "Native7z",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "Native7z", targets: ["Native7z"]),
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
            name: "Native7z",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                // `@BinaryRecord` and `@BitFields` for the fixed records: the signature header, a coder's flags.
                .product(name: "BytesMacros", package: "Bytes"),
                // LZMA, LZMA2 (through xz framing), Deflate, Deflate64, bzip2.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // 7zAES: AES-256-CBC decryption, and SHA-256 for its key derivation.
                .product(name: "BytesCrypto", package: "Bytes"),
                // Waits between the folder decoders and the writers.
                .product(name: "BytesAsync", package: "Bytes"),
                // Writing the tree, and the mapped archive (`MappedFile`).
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "Native7zTests",
            dependencies: [
                "Native7z",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                // `.diskLifetimes`.
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                // Machines described to it.
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            // The generator and its notes (the archives are in TestData/native7z-formats).
            exclude: ["Fixtures"],
            swiftSettings: testSettings
        ),
        // Native7z as a program, timed against `7zz` (`./compare`).
        .executableTarget(
            name: "SevenZipDriver",
            dependencies: ["Native7z", .product(name: "Disk", package: "Disk")],
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")]
        ),
        .executableTarget(
            name: "Native7zBenchmarks",
            dependencies: [
                "Native7z",
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/Native7zBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
