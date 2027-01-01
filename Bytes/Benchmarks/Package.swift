// swift-tools-version: 6.4

import PackageDescription

// Bytes' benchmarks, a package of their own so that Bytes builds, tests, and resolves without package-benchmark. Run through `../bench`, which knows the
// three builds; `Tools/bench-table Bytes/Benchmarks OLD NEW` compares baselines. (The other folders here, CryptoTiming, SecretScan, and CryptoTables, are
// Bytes' own executables.)
let commonSettings: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
    // As Bytes' own targets (its Package.swift says why).
    .unsafeFlags(["-Xcc", "-DBYTES_PORTABLE"], .when(traits: ["Portable"])),
]

let package = Package(
    name: "BytesBenchmarks",
    platforms: [.macOS(.v27)],
    // Bytes' traits, each passed on to it, so the three builds are its three.
    traits: [
        .trait(name: "NEONShuffle", description: "Bytes' trait of the name."),
        .trait(name: "HardwareCRC", description: "Bytes' trait of the name."),
        .trait(name: "HardwareCrypto", description: "Bytes' trait of the name."),
        .trait(name: "Portable", description: "Bytes' trait of the name.", enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]),
        .default(enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]),
    ],
    dependencies: [
        .package(
            path: "..",
            traits: [
                .trait(name: "NEONShuffle", condition: .when(traits: ["NEONShuffle"])),
                .trait(name: "HardwareCRC", condition: .when(traits: ["HardwareCRC"])),
                .trait(name: "HardwareCrypto", condition: .when(traits: ["HardwareCrypto"])),
                .trait(name: "Portable", condition: .when(traits: ["Portable"])),
            ]
        ),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "BytesBenchmarks",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "BytesBenchmarks",
            swiftSettings: commonSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // BytesCrypto's benchmarks and its zero-malloc and zero-syscall gates (Thresholds/CryptoBenchmarks.*), against CryptoKit, CommonCrypto, and Security.
        .executableTarget(
            name: "CryptoBenchmarks",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTLS", package: "Bytes"),
                // The TLS and QUIC rows' fixtures.
                .product(name: "BytesBenchmarkFixtures", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "CryptoBenchmarks",
            swiftSettings: commonSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // BytesJSON against JSONSerialization.
        .executableTarget(
            name: "JSONBenchmarks",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "BytesJSONAsync", package: "Bytes"),
                .product(name: "BytesJSONMacros", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "JSONBenchmarks",
            swiftSettings: commonSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // Base64's fastest rival. Without it nothing builds: its shim.h says what to install.
        .systemLibrary(name: "CSIMDUTF", path: "CSIMDUTF", pkgConfig: "simdutf", providers: [.brew(["simdutf"])]),
        // Named as when Base64 was its own package, so its thresholds and baselines still match.
        .executableTarget(
            name: "Base64Benchmarks",
            dependencies: [
                "CSIMDUTF",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Base64Benchmarks",
            swiftSettings: commonSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
