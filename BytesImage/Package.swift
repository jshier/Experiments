// swift-tools-version: 6.4

import PackageDescription

// BytesImage: decoders of image formats, on Bytes and BytesCompression. PNG first. Settings as theirs: Swift 7's upcoming
// features everywhere (`commonSettings`), strict memory safety in the library (`strictSettings`: every `unsafe` expression
// marked, with a comment saying why it's safe).
let commonSettings: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]
let strictSettings: [SwiftSetting] = commonSettings + [.strictMemorySafety()]

// As in BytesCompression: Swift modules compile Bytes' C headers' functions themselves, so each needs the define too.
let portableSwiftSettings: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-DBYTES_PORTABLE"], .when(traits: ["Portable"]))]

let package = Package(
    name: "BytesImage",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    products: [
        .library(name: "BytesImage", targets: ["BytesImage"]),
        // Decoding from tasks, on a dispatch queue.
        .library(name: "BytesImageAsync", targets: ["BytesImageAsync"]),
        // Test and benchmark support: an encoder that writes any PNG the format allows, and a plain decoder to compare with.
        .library(name: "BytesImageTestSupport", targets: ["BytesImageTestSupport"]),
    ],
    // Bytes' traits, passed on, for its three builds (see BytesCompression's manifest).
    traits: [
        .trait(name: "NEONShuffle", description: "Bytes' trait of the name: NEON instructions that Swift can't express."),
        .trait(name: "HardwareCRC", description: "Bytes' trait of the name: checksums with the CPU's instructions."),
        .trait(
            name: "Portable",
            description: "Build as for a CPU without NEON: Swift's portable paths, to measure them here.",
            enabledTraits: ["NEONShuffle", "HardwareCRC"]
        ),
        .default(enabledTraits: ["NEONShuffle", "HardwareCRC"]),
    ],
    dependencies: [
        .package(path: "../Bytes", traits: [
            .trait(name: "NEONShuffle", condition: .when(traits: ["NEONShuffle"])),
            .trait(name: "HardwareCRC", condition: .when(traits: ["HardwareCRC"])),
            .trait(name: "Portable", condition: .when(traits: ["Portable"])),
        ]),
        .package(path: "../BytesCompression", traits: [
            .trait(name: "NEONShuffle", condition: .when(traits: ["NEONShuffle"])),
            .trait(name: "HardwareCRC", condition: .when(traits: ["HardwareCRC"])),
            .trait(name: "Portable", condition: .when(traits: ["Portable"])),
        ]),
    ],
    targets: [
        .target(
            name: "BytesImage",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
            ],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        .target(
            name: "BytesImageAsync",
            dependencies: [
                "BytesImage",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
            ],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        .testTarget(
            name: "BytesImageAsyncTests",
            dependencies: [
                "BytesImage", "BytesImageAsync", "BytesImageTestSupport",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        .target(
            name: "BytesImageTestSupport",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
            ],
            path: "Tests/BytesImageTestSupport",
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        .testTarget(
            name: "BytesImageTests",
            dependencies: [
                "BytesImage", "BytesImageTestSupport",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
    ]
)
