// swift-tools-version: 6.4

import PackageDescription

// WebSockets by HTTPBytes and swurl beside those of C, C++, Rust, Node, NIO, and the system. Benchmarks only; nothing depends on this package. `./compare` builds
// everybody and runs them: README.md. A program each, so that one's memory isn't another's.

let settings: [SwiftSetting] = [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
let nio: [Target.Dependency] = ["NIOCore", "NIOPosix", "NIOHTTP1", "NIOWebSocket"].map { .product(name: $0, package: "swift-nio") }

let package = Package(
    name: "WebSocketComparison",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: "../swurl"), .package(path: "../HTTPBytes"), .package(path: "../Bytes"),
        .package(url: "https://github.com/apple/swift-nio", exact: "2.106.1"),
    ],
    targets: [
        .executableTarget(
            name: "ws-ours",
            dependencies: [
                .product(name: "SwurlCore", package: "swurl"), .product(name: "WebSocket", package: "HTTPBytes"), .product(name: "WebSocketDeflate", package: "HTTPBytes"),
                .product(name: "Bytes", package: "Bytes"), .product(name: "BytesSockets", package: "Bytes"),
            ],
            swiftSettings: settings
        ),
        .executableTarget(name: "ws-nio", dependencies: nio, swiftSettings: settings),
        .executableTarget(name: "ws-urlsession", swiftSettings: settings),
    ]
)
