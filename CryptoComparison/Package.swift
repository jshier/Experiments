// swift-tools-version: 6.4

import PackageDescription

// BytesCrypto (../Bytes) against CryptoKit, Security and CommonCrypto, BoringSSL called directly, and swift-crypto
// built on BoringSSL (the swift-crypto-boring test-data set: `Tools/test-data fetch swift-crypto-boring`), and AWS-LC
// (`brew install aws-lc`). Benchmarks and differential tests only; no library depends on this package.
//
// Bytes' traits are passed on, so the builds are Bytes' three (see `bench`); `ReferenceNoAsm` builds BoringSSL from its
// portable C (`OPENSSL_NO_ASM`) instead of its assembly, chosen apart from Bytes' build so that each Bytes build can be
// measured against either.

/// Where Homebrew has AWS-LC.
let awsLC = "\(Context.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew")/opt/aws-lc"

let settings: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "CryptoComparison",
    platforms: [.macOS(.v27)],
    traits: [
        .trait(name: "NEONShuffle", description: "Bytes' trait of the name."),
        .trait(name: "HardwareCRC", description: "Bytes' trait of the name."),
        .trait(name: "HardwareCrypto", description: "Bytes' trait of the name: BytesCrypto with ARM's cryptography instructions."),
        .trait(
            name: "Portable",
            description: "Bytes' trait of the name: its C modules' portable fallbacks, and BytesCrypto's portable Swift.",
            enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]
        ),
        .trait(name: "ReferenceNoAsm", description: "BoringSSL (and swift-crypto on it) from its portable C, without its assembly."),
        .default(enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]),
    ],
    dependencies: [
        .package(
            path: "../Bytes",
            traits: [
                .trait(name: "NEONShuffle", condition: .when(traits: ["NEONShuffle"])),
                .trait(name: "HardwareCRC", condition: .when(traits: ["HardwareCRC"])),
                .trait(name: "HardwareCrypto", condition: .when(traits: ["HardwareCrypto"])),
                .trait(name: "Portable", condition: .when(traits: ["Portable"])),
            ]
        ),
        .package(
            path: "../TestData/swift-crypto-boring",
            traits: [.trait(name: "NoAsm", condition: .when(traits: ["ReferenceNoAsm"]))]
        ),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        // AWS-LC, Homebrew's dylib (keg-only, so by its path), behind a header of its own names: BoringSSL's headers declare the same functions. Without
        // it nothing builds: awslc.c says what to install.
        .target(
            name: "CAWSLC",
            cSettings: [.unsafeFlags(["-I\(awsLC)/include", "-O3"])],
            linkerSettings: [.unsafeFlags(["\(awsLC)/lib/libcrypto.dylib"])]
        ),
        // The work each row runs, one function per implementation, shared by the benchmarks and the tests.
        .target(
            name: "Contestants",
            dependencies: [
                "CAWSLC",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "Crypto", package: "swift-crypto-boring"),
                .product(name: "CryptoExtras", package: "swift-crypto-boring"),
                .product(name: "CCryptoBoringSSL", package: "swift-crypto-boring"),
            ],
            swiftSettings: settings
        ),
        .testTarget(
            name: "ContestantsTests",
            dependencies: ["Contestants", .product(name: "BytesCrypto", package: "Bytes")],
            swiftSettings: settings
        ),
        .executableTarget(
            name: "CryptoComparisonBenchmarks",
            dependencies: [
                "Contestants",
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/CryptoComparisonBenchmarks",
            swiftSettings: settings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
