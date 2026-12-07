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

// 7z archives (Writeups/Archives-Plan-2026-11-27.md, step 6): the container, every coder 7-Zip writes but the
// experimental ones, and extraction through Disk. All Swift on Bytes' tools; `CNative7z` holds only ARM's AES
// decryption instructions (AES decryption isn't in BytesCrypto yet: RESULTS.md proposes moving it there).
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
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
    ],
    targets: [
        // `aesd`/`aesimc` (and `aese` for the key schedule) as `static inline` wrappers: Swift has no intrinsics.
        .target(name: "CNative7z"),
        .target(
            name: "Native7z",
            dependencies: [
                "CNative7z",
                .product(name: "Bytes", package: "Bytes"),
                // `@BinaryRecord` and `@BitFields` for the fixed records: the signature header, a coder's flags.
                .product(name: "BytesMacros", package: "Bytes"),
                // LZMA, LZMA2 (through xz framing), Deflate, Deflate64, bzip2.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // SHA-256 for 7zAES's key derivation.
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
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            // The generator and its notes (the archives are in TestData/native7z-formats).
            exclude: ["Fixtures"],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "Native7zBenchmarks",
            dependencies: [
                "Native7z",
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/Native7zBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
