// swift-tools-version: 6.4

import PackageDescription

// BytesJSON (../Bytes) against the fastest JSON parsers there are, in one process and on the same bytes: simdjson and glaze (C++), yyjson (C), sonic-rs and
// serde_json (Rust), and Foundation. Benchmarks only; nothing depends on this package. `./compare` builds the Rust library and runs it.
//
// Needs `Tools/test-data fetch json-corpus simdjson yyjson glaze sonic-rs`, and cargo.

let testData = Context.packageDirectory + "/../TestData"

let package = Package(
    name: "JSONComparison",
    platforms: [.macOS(.v27)],
    products: [
        // For Typed, which decodes types.
        .library(name: "References", targets: ["Comparing", "CReferences", "CxxReferences", "RustReferences"]),
    ],
    dependencies: [.package(path: "../Bytes")],
    targets: [
        // The references, as their projects build them for speed. Each function returns a number that depends on what it read, so that none can be left out.
        .target(
            name: "CReferences",
            cSettings: [.define("NDEBUG"), .unsafeFlags(["-O3", "-mcpu=native", "-I\(testData)/yyjson/src"])]
        ),
        .target(
            name: "CxxReferences",
            dependencies: ["CReferences"],
            cxxSettings: [
                // (`-pthread` is what turns on simdjson's second thread for JSON Lines.)
                .define("NDEBUG"), .unsafeFlags(["-O3", "-mcpu=native", "-pthread", "-I\(testData)/simdjson/singleheader", "-I\(testData)/glaze/include"]),
            ]
        ),
        .target(
            name: "RustReferences",
            dependencies: ["CReferences"],
            linkerSettings: [.unsafeFlags(["-L\(Context.packageDirectory)/.build-rust/release"]), .linkedLibrary("json_references")]
        ),
        // Texts, contestants, the clock, and the table.
        .target(name: "Comparing", dependencies: ["CReferences"], swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]),
        .executableTarget(
            name: "json-compare",
            dependencies: ["Comparing", "CReferences", "CxxReferences", "RustReferences", .product(name: "BytesJSON", package: "Bytes"), .product(name: "BytesJSONAsync", package: "Bytes"), .product(name: "Bytes", package: "Bytes")],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
        ),
    ],
    cxxLanguageStandard: .cxx2b
)
