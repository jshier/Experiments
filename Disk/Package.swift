// swift-tools-version: 6.4

import PackageDescription

// As in Bytes: Swift 7's upcoming features everywhere, strict memory safety in the library (every `unsafe` expression
// marked, with a comment saying why it's safe).
let commonSettings: [SwiftSetting] = [
    // `@_lifetime`: `EntryPath` is `~Escapable`, a view of the caller's bytes.
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    // A plain `nonisolated async` function runs on its caller's executor; the entry points that leave it are
    // `@concurrent`.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]
// `DISK_SYSCALL_COUNTING`: the `SyscallCounting` trait compiles a counter into every file system call Disk makes
// (zero cost when off, the default). The benchmarks report it as the `Disk syscalls` metric:
//
//     swift package --traits SyscallCounting --disable-sandbox benchmark     (or ./bench syscalls)
let librarySettings: [SwiftSetting] = commonSettings + [
    .strictMemorySafety(),
    // `@_extern(c)`: libdispatch's `dispatch_async_f`, which Swift's Dispatch marks unavailable (Lanes.swift).
    .enableExperimentalFeature("Extern"),
    .define("DISK_SYSCALL_COUNTING", .when(traits: ["SyscallCounting"])),
]

let package = Package(
    name: "Disk",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "Disk", targets: ["Disk"]),
        // Reading extracted trees in tests (items, extended attributes, ACLs, APFS compression): Disk's, NativeAEA's,
        // and NativeZip's. No Swift Testing, like Bytes' BytesTestSupport.
        .library(name: "DiskTestSupport", targets: ["DiskTestSupport"]),
        // Swift Testing's side: the `.diskLifetimes` trait every suite that touches Disk carries, like Bytes'
        // BytesTesting.
        .library(name: "DiskTesting", targets: ["DiskTesting"]),
    ],
    traits: [
        .trait(
            name: "SyscallCounting",
            description: "Count every file system call Disk makes, by kind (for the benchmarks' syscall metric)."
        ),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        // `FilePath`, `FileDescriptor`, `Errno` on Linux, whose toolchain has no `System` (Apple's, on macOS).
        .package(url: "https://github.com/apple/swift-system", from: "1.6.0"),
        .package(path: "../Bytes"),
        .package(path: "../BytesCompression"),
    ],
    targets: [
        .target(
            name: "Disk",
            dependencies: [
                // Linux: swift-system's `FilePath` (Apple's `System` on macOS), and the calls Swift's Glibc module
                // doesn't export (`openat2`, `renameat2`, `copy_file_range`, `O_PATH`).
                .product(name: "SystemPackage", package: "swift-system", condition: .when(platforms: [.linux])),
                .target(name: "CDiskLinux", condition: .when(platforms: [.linux])),
                // Spans, `ByteLanes` (path validation), readers for the Apple Archive metadata blobs, `RawStorage`.
                .product(name: "Bytes", package: "Bytes"),
                // Folder listings.
                .product(name: "FileBytes", package: "Bytes"),
                // The records: AppleSingle's and AppleDouble's headers and entries, `copyfile`'s attribute header,
                // `decmpfs`' header, an ACL blob's entry (swift-syntax: everything downstream builds it already).
                .product(name: "BytesMacros", package: "Bytes"),
                // APFS compression's encoders (LZBITMAP, LZFSE, LZVN, zlib) and decoders (rewriting a fork that
                // didn't pay).
                .product(name: "BytesCompression", package: "BytesCompression"),
                // The waits: `wait(in:_:)`, `WaiterQueue`, `AsyncLimiter`, `AsyncIndexPool`, `AsyncLatch`.
                .product(name: "BytesAsync", package: "Bytes"),
            ],
            swiftSettings: librarySettings
        ),
        .target(name: "CDiskLinux"),
        .target(
            name: "DiskTestSupport",
            // BytesTestSupport: `ExternalTool` for `hdiutil` (`TestVolume`); Bytes: reading `decmpfs` headers;
            // BytesCrypto: manifests' SHA-256s.
            dependencies: [
                "Disk", .product(name: "Bytes", package: "Bytes"), .product(name: "BytesCrypto", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
            ],
            swiftSettings: commonSettings + [.strictMemorySafety()]
        ),
        .target(
            name: "DiskTesting",
            // DiskTestSupport: `DiskLifetimes`; BytesTesting: `LifetimeChecks`.
            dependencies: ["DiskTestSupport", .product(name: "BytesTesting", package: "Bytes")],
            swiftSettings: commonSettings + [.strictMemorySafety()]
        ),
        .testTarget(
            name: "DiskTests",
            dependencies: [
                "Disk",
                "DiskTestSupport",
                "DiskTesting",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesTesting", package: "Bytes"),
            ],
            swiftSettings: commonSettings
        ),
        .executableTarget(
            name: "DiskBenchmarks",
            dependencies: [
                "Disk",
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/DiskBenchmarks",
            swiftSettings: commonSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
