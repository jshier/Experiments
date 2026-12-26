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

let package = Package(
    name: "NativeAEA",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeAEA", targets: ["NativeAEA"]),
        // The command-line tool is `unwrap`, in ../NativeArchives (every format, on the archive layer).
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk"),
    ],
    targets: [
        .target(
            name: "NativeAEA",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                // The pipeline's waits: `wait(in:_:)` (AEAPayload's decision), and Disk's.
                .product(name: "BytesAsync", package: "Bytes"),
                // The codecs, chosen by `DecompressionFormat(aeaSegment:)`/`(pbzBlock:)`, and `pbz` framing (`PBZ`).
                .product(name: "BytesCompression", package: "BytesCompression"),
                // The engine decoding segments and `pbz` blocks in parallel, and its buffer pool.
                .product(name: "BytesCompressionAsync", package: "BytesCompression"),
                // HKDF, HMAC-SHA256, and SHA-256 for the archive's MACs and checksums.
                .product(name: "BytesCrypto", package: "Bytes"),
                // A disk image's WKMS response (WKMS.swift).
                .product(name: "BytesJSON", package: "Bytes"),
                // `@BinaryRecord` for the formats' fixed records (AEARecords.swift).
                .product(name: "BytesMacros", package: "Bytes"),
                // The certificates in a xip's table of contents (XAR.swift), and Base64 keys (AEADecryption.swift,
                // WKMS.swift).
                .product(name: "BytesBase64", package: "Bytes"),
                // Writing the tree: the planner, the writers, APFS compression, and metadata (Extraction.swift).
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeAEATests",
            dependencies: [
                "NativeAEA",
                // `ExtractionProgress`, for the progress test.
                .product(name: "Disk", package: "Disk"),
                // Reading extracted trees: items, extended attributes, ACLs, `decmpfs`.
                .product(name: "DiskTestSupport", package: "Disk"),
                // `.diskLifetimes`.
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                // The decoding engine's source protocol, for a source that cancels its consumer (CancellationTests).
                .product(name: "BytesCompressionAsync", package: "BytesCompression"),
                // Encoders for single compressed files' fixtures (gzip, Zstandard: CompressedFileTests).
                .product(name: "BytesCompression", package: "BytesCompression"),
                // Compression's encoders (`AppleCompression`) for the xip fixtures' pbzx blocks and TOC (XIPTests).
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ]
        ),
        .executableTarget(
            name: "NativeAEABenchmarks",
            dependencies: [
                "NativeAEA",
                // `ExtractionProgress`, for the progress benchmark.
                .product(name: "Disk", package: "Disk"),
                // The segment benchmarks' decoders: BytesCompression's, and Compression's as the reference.
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeAEABenchmarks",
            swiftSettings: [
                .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
