// swift-tools-version: 6.4

import PackageDescription

// Benchmarks `Bytes` (../Bytes) against Apple's swift-binary-parsing (`BinaryParsing`) on the same work:
// our parsers ported to `ParserSpan`, and its six example parsers ported to `Bytes`.

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("Lifetimes"),
]

// Which swift-binary-parsing: its main branch at the commit measured (the default), `BINARY_PARSING=0.0.4` (the
// latest tag), or `BINARY_PARSING=/absolute/path/swift-binary-parsing`, a local checkout (the patched fork of
// COMPARISON.md's experiments). Package.resolved records the default.
let binaryParsing: Package.Dependency = switch Context.environment["BINARY_PARSING"] {
case nil, "", "main": .package(url: "https://github.com/apple/swift-binary-parsing", revision: "b98530d677cbc5e55fa07362e10ead062adc2ab0")
case let version? where version.first?.isNumber == true: .package(url: "https://github.com/apple/swift-binary-parsing", exact: Version(stringLiteral: version))
case let path?: .package(path: path)
}

let package = Package(
    name: "BinaryParsingComparison",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: "../Bytes"),
        binaryParsing,
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
    ],
    targets: [
        .target(
            name: "Workloads",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BinaryParsing", package: "swift-binary-parsing"),
                .product(name: "BytesMacros", package: "Bytes"),
            ],
            swiftSettings: settings
        ),
        .testTarget(
            name: "WorkloadsTests",
            dependencies: ["Workloads", .product(name: "BytesTestSupport", package: "Bytes")],
            swiftSettings: settings
        ),
        .executableTarget(
            name: "ComparisonBenchmarks",
            dependencies: [
                "Workloads",
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/ComparisonBenchmarks",
            swiftSettings: settings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
