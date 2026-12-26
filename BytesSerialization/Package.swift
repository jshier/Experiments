// swift-tools-version: 6.4

import PackageDescription

// swift-serialization's JSON types (`@JSONDeserializable`, or written by hand) read by BytesJSON: its index of the text, its numbers and strings, and the types' own code, which
// is generic over what it reads from. The library is the fork beside this repository, and isn't changed for this.

let package = Package(
    name: "BytesSerialization",
    platforms: [.macOS(.v27), .iOS(.v27)],
    products: [.library(name: "BytesSerializationJSON", targets: ["BytesSerializationJSON"])],
    dependencies: [.package(path: "../Bytes"), .package(path: "../../swift-serialization")],
    targets: [
        .target(
            name: "BytesSerializationJSON",
            dependencies: [
                .product(name: "BytesJSON", package: "Bytes"),
                .product(name: "Serialization", package: "swift-serialization"), .product(name: "SerializationJSON", package: "swift-serialization"),
            ],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny"), .enableUpcomingFeature("InternalImportsByDefault"), .strictMemorySafety()]
        ),
        .testTarget(
            name: "BytesSerializationJSONTests",
            dependencies: ["BytesSerializationJSON", .product(name: "BytesTestSupport", package: "Bytes"), .product(name: "SerializationJSON", package: "swift-serialization")],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
        ),
    ]
)
