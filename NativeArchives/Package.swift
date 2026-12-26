// swift-tools-version: 6.4

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    // `@_lifetime` lets non-escapable types (Span, RawSpan) be returned and stored.
    .enableExperimentalFeature("Lifetimes"),
    // Async functions run on the caller's executor unless marked `@concurrent` (every one here is annotated).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let testSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6), .enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// One archive layer over the format packages (ARCHITECTURE.md): what unwrap, nunzip, and the
// Unwrap app share.
let package = Package(
    name: "NativeArchives",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "NativeArchives", targets: ["NativeArchives"]),
        // `unwrap`'s command, for the Unwrap app's embedded copy (its own Xcode target, an `@main` type calling it).
        .library(name: "UnwrapCommand", targets: ["UnwrapCommand"]),
        // ArchiveCommandLine is the two tools' own (`package`): no product.
        .executable(name: "unwrap", targets: ["unwrap"]),
        .executable(name: "nunzip", targets: ["nunzip"]),
    ],
    dependencies: [
        // The fork's local `unwrap` branch, through a mirror: upstream's main and every improvement not merged there yet
        // (ARCHITECTURE.md, "The argument-parser branch"). `Macros`: `@DirectParsing`, on every command and option group.
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "unwrap", traits: ["Macros"]),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
        .package(path: "../Disk"),
        .package(path: "../Native7z"),
        .package(path: "../NativeAEA"),
        .package(path: "../NativeLha"),
        .package(path: "../NativeTNEF"),
        .package(path: "../NativeCab"),
        .package(path: "../NativeMacEncodings"),
        .package(path: "../NativeRar"),
        .package(path: "../NativeStuffIt"),
        .package(path: "../NativeZipArchive"),
    ],
    targets: [
        .target(
            name: "NativeArchives",
            dependencies: [
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "NativeAEA", package: "NativeAEA"),
                .product(name: "NativeLha", package: "NativeLha"),
                .product(name: "NativeTNEF", package: "NativeTNEF"),
                .product(name: "NativeCab", package: "NativeCab"),
                .product(name: "NativeMacEncodings", package: "NativeMacEncodings"),
                .product(name: "Native7z", package: "Native7z"),
                .product(name: "NativeRar", package: "NativeRar"),
                .product(name: "NativeStuffIt", package: "NativeStuffIt"),
                .product(name: "NativeZip", package: "NativeZipArchive"),
            ],
            swiftSettings: strictSettings
        ),
        .target(
            name: "ArchiveCommandLine",
            dependencies: [
                "NativeArchives",
                // Listings' times: `Timestamp`, `UTCDateTime`, `TimeZoneRules`.
                .product(name: "Bytes", package: "Bytes"),
                // Standard output and error, written whole.
                .product(name: "FileBytes", package: "Bytes"),
                // The password prompt.
                .product(name: "BytesTerminal", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
            ],
            swiftSettings: strictSettings
        ),
        .target(
            name: "UnwrapCommand",
            dependencies: [
                "NativeArchives", "ArchiveCommandLine",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "FileBytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                // `list -j`.
                .product(name: "BytesBase64", package: "Bytes"),
                .product(name: "BytesJSON", package: "Bytes"),
                // Key and password files' bytes, cleared.
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "NativeAEA", package: "NativeAEA"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "unwrap",
            dependencies: ["UnwrapCommand"],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "nunzip",
            dependencies: [
                "NativeArchives", "ArchiveCommandLine",
                .product(name: "FileBytes", package: "Bytes"),
                .product(name: "NativeZip", package: "NativeZipArchive"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "NativeArchivesTests",
            dependencies: [
                "NativeArchives", "ArchiveCommandLine",
                // `unwrap`'s option validation.
                "UnwrapCommand",
                .product(name: "FileBytes", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
                .product(name: "NativeAEA", package: "NativeAEA"),
                .product(name: "NativeZip", package: "NativeZipArchive"),
                // The decoder counts the archive layer passes on.
                .product(name: "Native7z", package: "Native7z"),
                .product(name: "NativeRar", package: "NativeRar"),
                .product(name: "Bytes", package: "Bytes"),
                // Described machines (`SystemResources`).
                .product(name: "BytesAsync", package: "Bytes"),
                // Compressed files' fixtures.
                .product(name: "BytesCompression", package: "BytesCompression"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: testSettings
        ),
        // The archive layer's own benchmarks: catalogs, selection, link resolution over synthetic names.
        .executableTarget(
            name: "NativeArchivesBenchmarks",
            dependencies: [
                "NativeArchives",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                // The packages' destinations.
                .product(name: "Disk", package: "Disk"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/NativeArchivesBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // The decoders each format chooses against fixed counts, on this Mac: not a package-benchmark target, as it
        // takes the archives and widths as arguments and gives each width its turn.
        .executableTarget(
            name: "decoder-widths",
            dependencies: [
                "NativeArchives",
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Fixtures/DecoderWidths",
            // Extern: `proc_reset_footprint_interval` declared from Swift.
            swiftSettings: strictSettings + [.enableExperimentalFeature("Extern")]
        ),
    ]
)

// Whole archives expanded and compared with their reference tools' trees: only for Tools/bulk-tests, which sets this and builds in release, in a
// build folder of its own. (Declared always, `swift test` would build and run it.)
if Context.environment["BULK_TESTS"] != nil {
    package.targets.append(
        .testTarget(
            name: "ArchiveBulkTests",
            dependencies: [
                "NativeArchives",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "DiskTesting", package: "Disk"),
            ],
            path: "BulkTests/ArchiveBulkTests",
            swiftSettings: testSettings
        )
    )
}

#if os(Linux)
// It reads macOS's per-process footprint.
package.targets.removeAll { $0.name == "decoder-widths" }
#endif
