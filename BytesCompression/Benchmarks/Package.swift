// swift-tools-version: 6.4

import PackageDescription

// BytesCompression's benchmarks, a package of their own so that BytesCompression builds, tests, and resolves without package-benchmark. Run through
// `../bench`, which knows the three builds.

/// Where Homebrew has zlib-ng.
let zlibNG = "\(Context.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew")/opt/zlib-ng"

let package = Package(
    name: "CompressionBenchmarks",
    platforms: [.macOS(.v27)],
    // Bytes' traits, each passed on to it and to BytesCompression, so the three builds are its three.
    traits: [
        .trait(name: "NEONShuffle", description: "Bytes' trait of the name."),
        .trait(name: "HardwareCRC", description: "Bytes' and BytesCompression's trait of the name."),
        .trait(name: "HardwareCrypto", description: "Bytes' trait of the name (the cipher rows)."),
        .trait(name: "Portable", description: "Bytes' and BytesCompression's trait of the name.", enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]),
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
        .package(
            path: "../../Bytes",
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
        // Rivals that only these rows need (BytesCompression's own tests use the others). Without one nothing builds: its shim.h says what to install.
        .systemLibrary(name: "CLZ4", path: "CLZ4", pkgConfig: "liblz4", providers: [.brew(["lz4"])]),
        // (Not by pkg-config: zlib-ng's file has a flag that SwiftPM warns about.)
        .systemLibrary(name: "CZlibNG", path: "CZlibNG", providers: [.brew(["zlib-ng"])]),
        // Named as when it was in Bytes, so its thresholds and baselines still match. (BytesCrypto's own rows moved to
        // Bytes' CryptoBenchmarks on 2026-12-21; the pipelines of codecs and TLS records stay here.)
        .executableTarget(
            name: "CompressionBenchmarks",
            dependencies: [
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesCompressionAsync", package: "BytesCompression"),
                // The reference libraries.
                "CLZ4",
                "CZlibNG",
                .product(name: "CLibDeflate", package: "BytesCompression"),
                .product(name: "CBrotli", package: "BytesCompression"),
                .product(name: "CZstd", package: "BytesCompression"),
                .product(name: "CLZMA", package: "BytesCompression"),
                .product(name: "CBZip2", package: "BytesCompression"),
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "RAR5TestArchives", package: "BytesCompression"),
                .product(name: "StuffItTestArchives", package: "BytesCompression"),
                .product(name: "LHATestArchives", package: "BytesCompression"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "PKZIPTestArchives", package: "BytesCompression"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "CompressionBenchmarks",
            // As BytesCompression's own targets (its Package.swift says why).
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("InternalImportsByDefault"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("ImmutableWeakCaptures"),
                .unsafeFlags(["-Xcc", "-DBYTES_PORTABLE"], .when(traits: ["Portable"])),
                .unsafeFlags(["-Xcc", "-I\(zlibNG)/include"]),
            ],
            linkerSettings: [.unsafeFlags(["-L\(zlibNG)/lib"])],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
