// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent`.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// LHA archives (`.lzh`, `.lha`, LArc's `.lzs`): headers of every level, names in the encodings their writers used, and
// extraction with every file decoded in the writers. The codecs are BytesCompression's. All Swift.
let package = Package(
    name: "NativeLha",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeLha", targets: ["NativeLha"]),
    ],
    dependencies: [
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk"),
        .package(path: "../NativeMacEncodings"),
    ],
    targets: [
        .target(
            name: "NativeLha",
            dependencies: [
                // Byte cursors, CRC-16/ARC, code pages.
                .product(name: "Bytes", package: "Bytes"),
                // The headers' fixed fields as `@BinaryRecord`s.
                .product(name: "BytesMacros", package: "Bytes"),
                // Verification's workers.
                .product(name: "BytesAsync", package: "Bytes"),
                // The methods' decoders.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // The mapped archive, reading payloads, and writing the tree.
                .product(name: "Disk", package: "Disk"),
                // The MacBinary header MacLHA puts before a file's forks.
                .product(name: "NativeMacEncodings", package: "NativeMacEncodings"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeLhaTests",
            dependencies: [
                "NativeLha",
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "LHATestArchives", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
    ]
)
