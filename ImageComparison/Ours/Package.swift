// swift-tools-version: 6.4

import PackageDescription

// BytesImage in ImageComparison's harness: the same arguments, clock, counters, and lines as C/peers.c and Rust/src/main.rs.
let package = Package(
    name: "ours",
    platforms: [.macOS(.v27)],
    dependencies: [.package(path: "../../BytesImage"), .package(path: "../../Bytes")],
    targets: [
        .executableTarget(
            name: "ours",
            dependencies: [.product(name: "BytesImage", package: "BytesImage"), .product(name: "Bytes", package: "Bytes")],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
        ),
    ]
)
