// swift-tools-version: 6.4

import PackageDescription

// Standalone: Xcode's toolchain and the SDK only, no other package of this repository.
let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    // Nonisolated async functions run on their caller's executor (SE-0461); no default actor isolation.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "AsyncSequenceLaziness",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "AsyncSequenceLaziness", targets: ["AsyncSequenceLaziness"]),
        .executable(name: "laziness", targets: ["laziness"]),
    ],
    targets: [
        .target(name: "AsyncSequenceLaziness", swiftSettings: settings),
        .executableTarget(name: "laziness", dependencies: ["AsyncSequenceLaziness"], swiftSettings: settings),
        .testTarget(
            name: "AsyncSequenceLazinessTests",
            dependencies: ["AsyncSequenceLaziness"],
            swiftSettings: settings
        ),
    ]
)
