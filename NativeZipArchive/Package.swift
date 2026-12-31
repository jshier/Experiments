// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan, Bytes' readers) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent` (every one here is annotated).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "NativeZipArchive",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeZip", targets: ["NativeZip"]),
        // `URL` and `Data` for it: apart, so that a tool without Foundation launches without it.
        .library(name: "NativeZipFoundation", targets: ["NativeZipFoundation"]),
        // `nunzip` is in ../NativeArchives (on the archive layer's command-line support).
    ],
    dependencies: [
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        // Writing the tree: files, directories, links, metadata, in parallel (and its call counts, with the trait).
        .package(path: "../Disk"),
    ],
    targets: [
        .target(
            name: "NativeZip",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesMacros", package: "Bytes"),
                // Every compression method: DEFLATE and Deflate64, bzip2, LZMA, xz, Zstandard.
                .product(name: "BytesCompression", package: "BytesCompression"),
                // A large entry decoded by several tasks.
                .product(name: "BytesCompressionAsync", package: "BytesCompression"),
                // WinZip AES: AES, HMAC-SHA1, PBKDF2.
                .product(name: "BytesCrypto", package: "Bytes"),
                // The handoff between a large entry's decoding task and its writer (`AsyncHandoff`).
                .product(name: "BytesAsync", package: "Bytes"),
                // Writing the tree, and the mapped archive (`MappedFile`).
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .target(
            name: "NativeZipFoundation",
            dependencies: [
                "NativeZip",
                .product(name: "BytesFoundation", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeZipTests",
            dependencies: [
                "NativeZip", "NativeZipFoundation",
                .product(name: "Disk", package: "Disk"),
                // Describing a machine (`SystemResources`), for large entries' decoders.
                .product(name: "BytesAsync", package: "Bytes"),
                // Reading extracted trees: items, extended attributes, ACLs.
                .product(name: "DiskTestSupport", package: "Disk"),
                // `.diskLifetimes`.
                .product(name: "DiskTesting", package: "Disk"),
                // SHA-256, for what the split sets' manifest records.
                .product(name: "BytesCrypto", package: "Bytes"),
                // Building archives (`append(_:as:_:)`).
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "BytesReferenceCodecs", package: "BytesCompression"),
                .product(name: "PKZIPTestArchives", package: "BytesCompression"),
            ],
            // Archives and vectors the tests load from their own directory (#filePath).
            exclude: ["Fixtures"],
            // Not strict memory safety: the tests call zlib's C API directly to make reference streams.
            swiftSettings: [
                .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ]
        ),
    ]
)
