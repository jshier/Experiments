// swift-tools-version: 6.4

import PackageDescription

// Disk's benchmarks, a package of their own so that Disk builds, tests, and resolves without package-benchmark. Run through `../bench`, which knows the
// build that counts Disk's system calls.
let package = Package(
    name: "DiskBenchmarks",
    platforms: [.macOS(.v27)],
    // `SyscallCounting` turns on Disk's trait of that name, which adds its file system calls to the rows (`Disk syscalls`).
    traits: [
        .trait(name: "SyscallCounting", description: "Count Disk's file system calls (the `Disk syscalls` metric)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(path: "..", traits: [.trait(name: "SyscallCounting", condition: .when(traits: ["SyscallCounting"]))]),
        .package(path: "../../Bytes"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../../BytesBenchmarking"),
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.47.0"),
    ],
    targets: [
        .executableTarget(
            name: "DiskBenchmarks",
            dependencies: [
                .product(name: "Disk", package: "Disk"),
                .product(name: "DiskTestSupport", package: "Disk"),
                .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesTestSupport", package: "Bytes"),
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "BytesBenchmarkCores", package: "BytesBenchmarking"),
                .product(name: "BytesAsync", package: "Bytes"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "DiskBenchmarks",
            // As Disk's own targets (its Package.swift says why).
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("InternalImportsByDefault"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("ImmutableWeakCaptures"),
            ],
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
