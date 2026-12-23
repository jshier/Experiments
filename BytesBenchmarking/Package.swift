// swift-tools-version: 6.4

import PackageDescription

// What the benchmark suites share that needs package-benchmark: the limit on a benchmark's whole run (`BenchmarkLimit`). A package of its
// own, used only by benchmark executables, so that nothing depending on Bytes (the Unwrap app) resolves package-benchmark.
let package = Package(
    name: "BytesBenchmarking",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "BytesBenchmarking", targets: ["BytesBenchmarking"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: [
        .target(
            name: "BytesBenchmarking",
            dependencies: [.product(name: "Benchmark", package: "benchmark")],
            swiftSettings: [.swiftLanguageMode(.v6), .strictMemorySafety()]
        ),
    ]
)
