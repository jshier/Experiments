// swift-tools-version: 6.4

import PackageDescription

// NativeArchives's benchmarks, a package of their own so that NativeArchives builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "NativeArchivesBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../Disk"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
        // package-benchmark's commands don't have `@DirectParsing`: the fork parses such types only with this trait (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["DynamicParsing"]),
    ],
    targets: [
        // The archive layer's own benchmarks: catalogs, selection, link resolution over synthetic names.
        .executableTarget(
            name: "NativeArchivesBenchmarks",
            dependencies: [
                .product(name: "NativeArchives", package: "NativeArchives"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                // The packages' destinations.
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "BytesBenchmarkCores", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "NativeArchivesBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
