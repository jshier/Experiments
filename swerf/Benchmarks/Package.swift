// swift-tools-version: 6.4

import PackageDescription

// swerf's gates, a package of their own so that the tool builds without package-benchmark. Whole programs are compared by `../compare`.
let package = Package(
    name: "SwerfBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
        // package-benchmark's commands don't have `@DirectParsing`: the fork parses such types only with this trait (NativeArchives/ARCHITECTURE.md, "The argument-parser branch").
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["DynamicParsing"]),
    ],
    targets: [
        .executableTarget(
            name: "SwerfBenchmarks",
            dependencies: [
                .product(name: "SwerfCore", package: "swerf"),
                .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Benchmarks/SwerfBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
