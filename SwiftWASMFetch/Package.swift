// swift-tools-version: 6.3

import PackageDescription

let package = Package(
    name: "SwiftWASMFetch",
    products: [
        .library(name: "SwiftWASMFetch", targets: ["SwiftWASMFetch"]),
        .executable(name: "FetchDemo", targets: ["FetchDemo"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftwasm/JavaScriptKit.git", from: "0.65.0"),
    ],
    targets: [
        .target(
            name: "SwiftWASMFetch",
            dependencies: [
                .product(name: "JavaScriptKit", package: "JavaScriptKit"),
                .product(name: "JavaScriptEventLoop", package: "JavaScriptKit"),
            ]
        ),
        .executableTarget(
            name: "FetchDemo",
            dependencies: [
                "SwiftWASMFetch",
                .product(name: "JavaScriptKit", package: "JavaScriptKit"),
                .product(name: "JavaScriptEventLoop", package: "JavaScriptKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
