// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "Ours",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(path: "../../swurl"), .package(path: "../../Bytes"),
        .package(url: "https://github.com/apple/swift-argument-parser", branch: "combined", traits: ["Macros"]),
    ],
    targets: [
        .executableTarget(
            name: "wt-ours",
            dependencies: [
                .product(name: "SwurlCore", package: "swurl"), .product(name: "Bytes", package: "Bytes"), .product(name: "BytesSockets", package: "Bytes"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"), .product(name: "ArgumentParserMacros", package: "swift-argument-parser"),
            ],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
        ),
    ]
)
