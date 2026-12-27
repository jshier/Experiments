// swift-tools-version: 6.4

import PackageDescription

// HTTPBytes (../HTTPBytes) against the fastest HTTP code of C, C++, Rust, and Zig, in one process and on the same bytes. Benchmarks only; nothing depends
// on this package. `./compare` builds the Rust and Zig libraries and runs it.
//
// Needs `Tools/test-data fetch qifs http-corpus http-top1k hpack-test-case picohttpparser llhttp cursed-http ls-hpack ls-qpack nghttp2 nghttp3 ada hparse quiche`,
// cargo, and zig.

let testData = Context.packageDirectory + "/../TestData"

// What the references' configure scripts would find here.
let found: [CSetting] = ["HAVE_ARPA_INET_H", "HAVE_NETINET_IN_H", "HAVE_UNISTD_H", "HAVE_TIME_H", "HAVE_CLOCK_GETTIME", "NGHTTP2_STATICLIB", "NGHTTP3_STATICLIB"]
    .map { .define($0) } + [.define("HAVE_DECL_CLOCK_MONOTONIC", to: "1"), .define("XXH_HEADER_NAME", to: "\"xxhash.h\"")]

let package = Package(
    name: "HTTPComparison",
    platforms: [.macOS(.v27)],
    dependencies: [.package(path: "../HTTPBytes"), .package(path: "../Bytes")],
    targets: [
        // The references, as their projects build them for speed.
        .target(
            name: "CReferences",
            cSettings: found + [
                .define("NDEBUG"),
                .unsafeFlags(["-O3", "-mcpu=apple-m1", "-Wno-shorten-64-to-32"] + [
                    "llhttp/include", "picohttpparser", "ls-hpack", "ls-hpack/deps/xxhash", "ls-qpack", "nghttp2/lib/includes", "nghttp3/lib/includes",
                ].map { "-I\(testData)/\($0)" }),
            ]
        ),
        .target(name: "CxxReferences", cxxSettings: [.define("NDEBUG"), .unsafeFlags(["-O3", "-mcpu=apple-m1", "-I\(testData)/ada/include"])]),
        .target(
            name: "RustReferences",
            dependencies: ["CReferences"],
            linkerSettings: [.unsafeFlags(["-L\(Context.packageDirectory)/.build-rust/release"]), .linkedLibrary("http_references")]
        ),
        .target(
            name: "ZigReferences",
            linkerSettings: [.unsafeFlags(["-L\(Context.packageDirectory)/.build-zig/release"]), .linkedLibrary("zig_references")]
        ),
        // The rounds, the clock and counts, and the tables.
        .target(name: "Comparing", dependencies: ["CReferences"], swiftSettings: [.enableUpcomingFeature("ExistentialAny")]),
        .executableTarget(
            name: "http-compare",
            dependencies: [
                "Comparing", "CReferences", "CxxReferences", "RustReferences", "ZigReferences",
                .product(name: "HTTPBytes", package: "HTTPBytes"), .product(name: "HTTP1", package: "HTTPBytes"),
                .product(name: "HTTP2", package: "HTTPBytes"), .product(name: "HTTP3", package: "HTTPBytes"),
                .product(name: "Bytes", package: "Bytes"), .product(name: "BytesTestSupport", package: "Bytes"),
            ],
            swiftSettings: [.enableExperimentalFeature("Lifetimes"), .enableUpcomingFeature("ExistentialAny")]
        ),
    ],
    cxxLanguageStandard: .cxx2b
)
