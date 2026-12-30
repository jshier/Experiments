// swift-tools-version: 6.4

import PackageDescription

// NativeCab's benchmarks, a package of their own so that NativeCab builds, tests, and resolves without package-benchmark. Run here.
let package = Package(
    name: "NativeCabBenchmarks",
    platforms: [.macOS(.v27)],
    // `SyscallCounting` turns on Disk's trait of that name, which adds its file system calls to the rows (`Disk syscalls`):
    // `swift package --traits SyscallCounting --scratch-path .build-syscalls --disable-sandbox benchmark`.
    traits: [
        .trait(name: "SyscallCounting", description: "Count Disk's file system calls (the `Disk syscalls` metric)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../Bytes"),
        .package(path: "../../BytesCompression"),
        .package(path: "../../Disk", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "NativeCabBenchmarks",
            dependencies: [
                .product(name: "NativeCab", package: "NativeCab"),
                .product(name: "Disk", package: "Disk"),
                .product(name: "CabinetTestArchives", package: "BytesCompression"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "BytesBenchmarkCores", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "NativeCabBenchmarks",
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("NonisolatedNonsendingByDefault")],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
