// swift-tools-version: 6.4

import PackageDescription

// NativeMacEncodings's benchmarks, a package of their own so that NativeMacEncodings builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "NativeMacEncodingsBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../Disk"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "NativeMacEncodingsBenchmarks",
            dependencies: [
                .product(name: "NativeMacEncodings", package: "NativeMacEncodings"),
                .product(name: "NativeMacEncodingsTestSupport", package: "NativeMacEncodings"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "NativeMacEncodingsBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
