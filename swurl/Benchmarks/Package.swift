// swift-tools-version: 6.4

import PackageDescription

// swurl's benchmarks, a package of their own so that the tool builds without their references: the system's libcurl and
// URLSession, against a server in the same process. Whole programs are compared by `../compare`. Run from this directory:
//
//     swift package --disable-sandbox benchmark baseline update NAME --no-progress
//     Tools/bench-table swurl/Benchmarks OLD NEW      (from the repository root)
let package = Package(
    name: "SwurlBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../HTTPBytes"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: [
        // libcurl's easy interface, whose option setter is variadic C.
        .target(name: "CCurl", linkerSettings: [.linkedLibrary("curl")]),
        .executableTarget(
            name: "SwurlBenchmarks",
            dependencies: [
                "CCurl",
                .product(name: "SwurlCore", package: "swurl"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/SwurlBenchmarks",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
