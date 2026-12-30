// swift-tools-version: 6.4

import PackageDescription

// Texts decoded into Swift types: BytesJSON's `JSONTextDecoder` against Foundation's `JSONDecoder`, swift-serialization, and, for what other languages do with the same types,
// glaze (C++), sonic-rs, and serde_json (Rust). `--job enums`: enums whose cases have values, in serde's three representations. Apart from JSONComparison, since the macros need swift-syntax. `./compare` runs it.
//
// swift-serialization is the fork beside this repository. DIRECT_JSON=PATH adds kemchenj/direct-json from a clone (it has no licence, so nothing of it is here).

let directJSON = Context.environment["DIRECT_JSON"]

let package = Package(
    name: "JSONTyped",
    platforms: [.macOS(.v27)],
    dependencies: [.package(path: ".."), .package(path: "../../Bytes"), .package(path: "../../BytesSerialization"), .package(path: "../../../swift-serialization")] + (directJSON.map { [.package(name: "DirectJSON", path: $0)] } ?? []),
    targets: [
        .executableTarget(
            name: "json-typed",
            dependencies: [
                .product(name: "References", package: "JSONComparison"), .product(name: "BytesJSON", package: "Bytes"), .product(name: "BytesJSONMacros", package: "Bytes"), .product(name: "BytesJSONAsync", package: "Bytes"), .product(name: "Bytes", package: "Bytes"),
                .product(name: "BytesSerializationJSON", package: "BytesSerialization"),
                .product(name: "Serialization", package: "swift-serialization"), .product(name: "SerializationJSON", package: "swift-serialization"),
            ] + (directJSON == nil ? [] : [.product(name: "DirectJSON", package: "DirectJSON")]),
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")] + (directJSON == nil ? [] : [.define("DIRECT_JSON")])
        ),
    ]
)
