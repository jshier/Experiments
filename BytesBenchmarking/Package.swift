// swift-tools-version: 6.4

import PackageDescription

// What the benchmark suites share that needs package-benchmark: the limit on a benchmark's whole run (`BenchmarkLimit`). A package of its
// own, used only by benchmark executables, so that nothing depending on Bytes (the Unwrap app) resolves package-benchmark.
let package = Package(
    name: "BytesBenchmarking",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "BytesBenchmarking", targets: ["BytesBenchmarking"]),
        // `MeasuredCores`, for the suites whose counts follow the cores: of its own, so that the others don't build BytesAsync.
        .library(name: "BytesBenchmarkCores", targets: ["BytesBenchmarkCores"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
        // (Without its default traits: which build of Bytes is measured is the suites' choice.)
        .package(path: "../Bytes", traits: []),
    ],
    targets: [
        .target(
            name: "BytesBenchmarking",
            dependencies: [.product(name: "Benchmark", package: "benchmark")],
            swiftSettings: [.swiftLanguageMode(.v6), .strictMemorySafety()]
        ),
        .target(
            name: "BytesBenchmarkCores",
            dependencies: [.product(name: "BytesAsync", package: "Bytes")],
            swiftSettings: [.swiftLanguageMode(.v6), .strictMemorySafety(), .enableUpcomingFeature("InternalImportsByDefault")]
        ),
    ]
)
