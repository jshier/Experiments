// swift-tools-version: 6.4

import PackageDescription

// swing's gates, a package of their own so that the tool builds without package-benchmark.
let package = Package(
    name: "SwingBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: [
        .executableTarget(
            name: "SwingBenchmarks",
            dependencies: [
                .product(name: "SwingCore", package: "swing"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/SwingBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
