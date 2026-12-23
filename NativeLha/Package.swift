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

// LHA archives (`.lzh`, `.lha`, LArc's `.lzs`): headers of every level, names in the encodings their writers used, and
// extraction with every file decoded in the writers. The codecs are BytesCompression's. All Swift.
let package = Package(
    name: "NativeLha",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeLha", targets: ["NativeLha"]),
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
        .package(path: "../NativeMacEncodings"),
    ],
    targets: [
        .target(
            name: "NativeLha",
            dependencies: [
                // Byte cursors, CRC-16/ARC, code pages.
                .product(name: "Bytes", package: "Bytes"),
                // The headers' fixed fields as `@BinaryRecord`s.
                .product(name: "BytesMacros", package: "Bytes"),
                // Verification's workers.
                .product(name: "BytesAsync", package: "Bytes"),
                // The methods' decoders.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // The mapped archive, reading payloads, and writing the tree.
                .product(name: "Disk", package: "Disk"),
                // The MacBinary header MacLHA puts before a file's forks.
                .product(name: "NativeMacEncodings", package: "NativeMacEncodings"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeLhaTests",
            dependencies: [
                "NativeLha",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "LHATestArchives", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
        .executableTarget(
            name: "NativeLhaBenchmarks",
            dependencies: [
                "NativeLha",
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeLhaBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
