// swift-tools-version: 6.4

import PackageDescription

// MQTT's benchmarks, a package of their own so that MQTT builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "MQTTBenchmarks",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "MQTTBenchmarks",
            dependencies: [
                .product(name: "MQTT", package: "MQTT"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "MQTTBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
