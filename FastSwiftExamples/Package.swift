// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
]

let package = Package(
    name: "FastSwiftExamples",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    products: [
        .library(name: "Base64Ladder", targets: ["Base64Ladder"]),
        .library(name: "Examples", targets: ["Examples"]),
    ],
    dependencies: [
        .package(path: "../NativeISO8601"),
        .package(path: "../HTTPBytes"),
        // Read-only: used only by the last rung of the ladder.
        .package(path: "../Bytes"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: [
        .target(
            name: "Base64Ladder",
            dependencies: [.product(name: "BytesBase64", package: "Bytes")],
            swiftSettings: strictSettings
        ),
        .target(
            name: "Examples",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "NativeISO8601", package: "NativeISO8601"),
                .product(name: "HTTP1", package: "HTTPBytes"),
                .product(name: "HTTPBytes", package: "HTTPBytes"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "Base64LadderTests",
            dependencies: ["Base64Ladder"],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "ExamplesTests",
            dependencies: ["Examples"],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "ExampleBenchmarks",
            dependencies: [
                "Examples",
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/ExampleBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6)],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        .executableTarget(
            name: "Base64Benchmarks",
            dependencies: [
                "Base64Ladder",
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/Base64Benchmarks",
            swiftSettings: [.swiftLanguageMode(.v6)],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
