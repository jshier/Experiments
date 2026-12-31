// swift-tools-version: 6.4

import PackageDescription

// NativeAEA's benchmarks, a package of their own so that NativeAEA builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "NativeAEABenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../BytesCompression"),
        .package(path: "../../Disk"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "NativeAEABenchmarks",
            dependencies: [
                .product(name: "NativeAEA", package: "NativeAEA"),
                .product(name: "NativeAEAFoundation", package: "NativeAEA"),
                // `ExtractionProgress`, for the progress benchmark.
                .product(name: "Disk", package: "Disk"),
                // The segment benchmarks' decoders: BytesCompression's, and Compression's as the reference.
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "BytesBenchmarkCores", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "NativeAEABenchmarks",
            swiftSettings: [
                .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
