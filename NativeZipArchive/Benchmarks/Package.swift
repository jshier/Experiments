// swift-tools-version: 6.4

import PackageDescription

// NativeZipArchive's benchmarks, a package of their own so that NativeZipArchive builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "NativeZipBenchmarks",
    platforms: [.macOS(.v27)],
    // `SyscallCounting` turns on Disk's trait of that name, which adds its file system calls to the rows (`Disk syscalls`):
    // `swift package --traits SyscallCounting --scratch-path .build-syscalls --disable-sandbox benchmark`.
    traits: [
        .trait(name: "SyscallCounting", description: "Count Disk's file system calls (the `Disk syscalls` metric)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../BytesCompression"),
        .package(path: "../../Disk", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "NativeZipBenchmarks",
            dependencies: [
                .product(name: "NativeZip", package: "NativeZipArchive"),
                .product(name: "NativeZipFoundation", package: "NativeZipArchive"),
                .product(name: "Disk", package: "Disk"),
                // `CRC32` for the CRC-32 rows.
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                // Compression's one-shot DEFLATE decoder, the reference row.
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "BytesBenchmarkCores", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "NativeZipBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
