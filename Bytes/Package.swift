// swift-tools-version: 6.4

import CompilerPluginSupport
import PackageDescription

// Swift 6 language mode is the default at tools-version 6.4. Every target gets `commonSettings`: Swift 7's upcoming
// features, so the code is written as Swift 7 will need it. Library targets also get strict memory safety
// (`strictSettings`): every `unsafe` expression marked, with a comment saying why it's safe.
let commonSettings: [SwiftSetting] = [
    // `@_lifetime`: `Bytes` is `~Escapable` and hands out spans that borrow the memory it reads.
    .enableExperimentalFeature("Lifetimes"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    // Imports are internal unless marked `public import` (inlinable code and public API need the module).
    .enableUpcomingFeature("InternalImportsByDefault"),
    // A plain `nonisolated async` function runs on its caller's executor; work meant to leave it is `@concurrent`.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]
let strictSettings: [SwiftSetting] = commonSettings + [.strictMemorySafety()]

// The `Portable` trait defines `BYTES_PORTABLE` for the C headers. Swift modules compile the headers'
// `static inline` functions themselves, including ones inlined from `Bytes` into the module using it, so
// each Swift target here needs the define too (SwiftPM doesn't pass a C target's defines to its users, and has no
// Swift setting for a Clang define but `unsafeFlags`).
let portableCSettings: [CSetting] = [.define("BYTES_PORTABLE", .when(traits: ["Portable"]))]
let portableSwiftSettings: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-DBYTES_PORTABLE"], .when(traits: ["Portable"]))]

// `@BitFields` and `@BinaryRecord`: packed flags and fixed records that read and write themselves. (`.macro` needs
// `import CompilerPluginSupport`; without it the manifest fails as "unable to type-check this expression in
// reasonable time" rather than naming `.macro`: ~/Scratch/swift-bugs/27.)
let macroTargets: [Target] = [
    .macro(
        name: "BytesMacrosPlugin",
        dependencies: [
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"), // String literals' values (`@Magic(ascii:)`).
        ],
        swiftSettings: commonSettings
    ),
    .target(
        name: "BytesJSONMacros",
        dependencies: ["BytesJSON", "BytesMacrosPlugin"],
        swiftSettings: strictSettings + portableSwiftSettings
    ),
    .target(
        name: "BytesMacros",
        dependencies: ["Bytes", "BytesMacrosPlugin"],
        swiftSettings: strictSettings + portableSwiftSettings
    ),
    .testTarget(
        name: "BytesMacrosTests",
        dependencies: [
            "Bytes",
            "BytesJSON",
            "BytesJSONMacros",
            "BytesMacros",
            "BytesMacrosPlugin",
            .product(name: "MacroTesting", package: "swift-macro-testing"),
            // (`MacroSpec`: expansions that are only made where the conformance is missing.)
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
        ],
        swiftSettings: commonSettings + portableSwiftSettings
    ),
]

// Helpers for tests and benchmarks across the repository's packages: not library API. `BytesTestSupport` has no
// Swift Testing dependency, so benchmark executables and other packages' sources (SocketStream's workloads) can use
// it; `BytesTesting` adds what needs Swift Testing (the `.bulk` trait). (`BytesReferenceCodecs`, the SDK's zlib and
// Compression as reference codecs, moved with BytesCompression to its package.)
let supportTargets: [Target] = [
    .target(
        name: "BytesTestSupport",
        swiftSettings: strictSettings
    ),
    .target(
        name: "BytesTesting",
        dependencies: ["BytesTestSupport"],
        swiftSettings: strictSettings
    ),
]

let package = Package(
    name: "Bytes",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    products: [
        .library(name: "Bytes", targets: ["Bytes"]),
        // (BytesCompression is a package of its own, ../BytesCompression, since 2026-11-23.)
        .library(name: "BytesCrypto", targets: ["BytesCrypto"]),
        .library(name: "BytesTLS", targets: ["BytesTLS"]),
        .library(name: "BytesQUIC", targets: ["BytesQUIC"]),
        .library(name: "BytesAsync", targets: ["BytesAsync"]),
        .library(name: "BytesMacros", targets: ["BytesMacros"]),
        // `@JSONRecord`: structs and enums that read themselves from JSON and write themselves as it.
        .library(name: "BytesJSONMacros", targets: ["BytesJSONMacros"]),
        .library(name: "BytesFoundation", targets: ["BytesFoundation"]),
        .library(name: "BytesBase64", targets: ["BytesBase64"]),
        // Whole files on the calling thread, for tools whose launch pays for every library: no Foundation, System, or Dispatch.
        // (Here rather than in Disk, whose dependencies a client would resolve: swift-system.)
        .library(name: "FileBytes", targets: ["FileBytes"]),
        // JSON values, read and written (`JSONValue`).
        .library(name: "BytesJSON", targets: ["BytesJSON"]),
        // JSON Lines and large arrays read over several cores.
        .library(name: "BytesJSONAsync", targets: ["BytesJSONAsync"]),
        // Foundation's types as `JSONDecoder` reads them, for BytesJSON's `JSONTextDecoder`.
        .library(name: "BytesJSONFoundation", targets: ["BytesJSONFoundation"]),
        // Sockets on macOS: addresses, `kqueue`, batches of datagrams, deadlines, threads.
        .library(name: "BytesSockets", targets: ["BytesSockets"]),
        // Command lines read as `getopt_long` reads them, for tools that replace one written with it (swerf, swing).
        .library(name: "BytesCommandLine", targets: ["BytesCommandLine"]),
        // Passwords asked for at the terminal (`unwrap`, swerf).
        .library(name: "BytesTerminal", targets: ["BytesTerminal"]),
        // Test and benchmark support (above).
        .library(name: "BytesTestSupport", targets: ["BytesTestSupport"]),
        .library(name: "BytesTesting", targets: ["BytesTesting"]),
        // `ScriptedQUICServer`, for clients' tests.
        .library(name: "BytesQUICTestSupport", targets: ["BytesQUICTestSupport"]),
    ],
    // Three builds, for measuring each (see Benchmarks/RESULTS.md):
    // - default: the C modules' NEON and CRC instructions (what Apple silicon gets);
    // - `--traits Portable`: the C modules empty, Swift's portable paths (what other CPUs get), on Apple silicon;
    // - `--disable-default-traits`: no C modules, Swift only.
    traits: [
        .trait(
            name: "NEONShuffle",
            description: "Pack and unpack odd-width byte groups with NEON table lookups (the CBytesNEON C module)."
        ),
        .trait(
            name: "HardwareCRC",
            description: "CRC-32 with ARM's CRC32 and carry-less multiply instructions (the CBytesCRC C module)."
        ),
        .trait(
            name: "HardwareCrypto",
            description: "AES, SHA-1, SHA-256, SHA-512, and GHASH with ARM's cryptography instructions (the CBytesCrypto C module)."
        ),
        .trait(
            name: "Portable",
            description: "Build as for a CPU without NEON: the C modules empty, Swift's portable paths, to measure them here. The trait, not a BYTES_PORTABLE define, selects the Swift paths (the define alone empties the C modules and breaks the build).",
            enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]
        ),
        .default(enabledTraits: ["NEONShuffle", "HardwareCRC", "HardwareCrypto"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        // `BenchmarkLimit`: five seconds a benchmark, setup included.
        .package(path: "../BytesBenchmarking"),
        // Through 604 (Swift 6.4's), as TCA26, swift-case-paths, and swift-macro-testing allow it.
        .package(url: "https://github.com/swiftlang/swift-syntax", "603.0.0"..<"605.0.0"),
        .package(url: "https://github.com/pointfreeco/swift-macro-testing", from: "0.6.5"),
        // BytesCryptoTests' reference: swift-crypto's `Crypto`, which is CryptoKit re-exported on Apple's platforms and
        // CryptoKit's API over BoringSSL elsewhere.
        .package(url: "https://github.com/apple/swift-crypto", from: "5.2.0"),
    ],
    targets: [
        // NEON instruction wrappers (`tbl`, `uzp`, `zip`, `addp`) Swift inlines; empty elsewhere.
        .target(name: "CBytesNEON", cSettings: portableCSettings),
        // Carry-less multiply and CRC32 instruction wrappers for `CRC32`; empty on CPUs without them.
        .target(name: "CBytesCRC", cSettings: portableCSettings),
        // ARM's AES, SHA-1/256/512, and PMULL instruction wrappers, and PSTATE.DIT's register, for BytesCrypto; empty on
        // CPUs without them and under `Portable`.
        .target(name: "CBytesCrypto", cSettings: portableCSettings),
        .target(
            name: "Bytes",
            dependencies: [
                .target(name: "CBytesNEON", condition: .when(traits: ["NEONShuffle"])),
                .target(name: "CBytesCRC", condition: .when(traits: ["HardwareCRC"])),
            ],
            // `import Builtin`, for branch-weight and value-range hints the standard library doesn't expose.
            swiftSettings: strictSettings + portableSwiftSettings + [.enableExperimentalFeature("BuiltinModule")]
        ),
        .testTarget(
            name: "BytesTests",
            dependencies: ["Bytes", "BytesTestSupport", "BytesTesting"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        // The asynchronous parts: `ByteBuffer.receive`, lending spans to tasks, and asynchronous pipeline stages. (The
        // parallel codecs' `async` entry points moved with BytesCompression, to its BytesCompressionAsync.)
        .target(
            name: "BytesAsync",
            dependencies: ["Bytes"],
            // Extern: `sched_getaffinity`, which glibc's module doesn't show (`SystemResources`).
            swiftSettings: strictSettings + portableSwiftSettings + [.enableExperimentalFeature("Extern")]
        ),
        .testTarget(
            name: "BytesAsyncTests",
            dependencies: ["Bytes", "BytesAsync", "BytesTesting"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        // `Data` with spans (standard library ones only), apart so `Bytes` needn't depend on Foundation.
        .target(
            name: "BytesFoundation",
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "BytesFoundationTests",
            dependencies: ["BytesFoundation"],
            swiftSettings: strictSettings
        ),
        // Base64 (RFC 4648), encoding and decoding, vectorized with `ByteLanes`. Its own module, not part of `Bytes`:
        // adding code to a module can change how the rest of it inlines (LZBITMAP's decoder, 12–15%), so the core's
        // codegen stays as it was.
        .target(
            name: "BytesBase64",
            dependencies: ["Bytes"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        .target(name: "FileBytes", swiftSettings: strictSettings),
        .testTarget(
            name: "FileBytesTests",
            dependencies: ["FileBytes", "BytesTestSupport"],
            swiftSettings: commonSettings
        ),
        // JSON (RFC 8259) for messages and reports: values in memory, read strictly, written compactly or as cJSON does.
        .target(name: "BytesJSON", dependencies: ["Bytes"], swiftSettings: strictSettings + portableSwiftSettings),
        .testTarget(
            name: "BytesJSONTests",
            dependencies: ["Bytes", "BytesJSON", "BytesTestSupport", "BytesTesting"],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // Apart, so that BytesJSON needn't depend on concurrency.
        .target(name: "BytesJSONAsync", dependencies: ["BytesAsync", "BytesJSON"], swiftSettings: strictSettings),
        .testTarget(name: "BytesJSONAsyncTests", dependencies: ["BytesAsync", "BytesJSON", "BytesJSONAsync", "BytesTesting", "BytesTestSupport"], swiftSettings: commonSettings),
        // Dates, `Data`, `URL`, and `Decimal` for `JSONTextDecoder`, apart so BytesJSON needn't depend on Foundation.
        .target(name: "BytesJSONFoundation", dependencies: ["Bytes", "BytesBase64", "BytesJSON"], swiftSettings: strictSettings),
        .testTarget(name: "BytesJSONFoundationTests", dependencies: ["BytesJSON", "BytesJSONFoundation"], swiftSettings: commonSettings),
        // What programs with sockets of their own share (swurl, swerf). macOS only: `kqueue`, `sendmsg_x`.
        .target(name: "BytesSockets", dependencies: ["Bytes"], swiftSettings: strictSettings),
        .target(name: "BytesCommandLine", swiftSettings: strictSettings),
        .testTarget(name: "BytesCommandLineTests", dependencies: ["BytesCommandLine"], swiftSettings: commonSettings),
        .testTarget(name: "BytesTestSupportTests", dependencies: ["BytesTestSupport"], swiftSettings: commonSettings),
        // Apart from BytesCommandLine, which so stays without BytesCrypto.
        .target(name: "BytesTerminal", dependencies: ["Bytes", "BytesCrypto"], swiftSettings: strictSettings + portableSwiftSettings),
        .testTarget(
            name: "BytesTerminalTests",
            dependencies: ["Bytes", "BytesCrypto", "BytesTerminal", "BytesTesting"],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        .testTarget(
            name: "BytesSocketsTests",
            dependencies: ["Bytes", "BytesSockets", "BytesTestSupport", "BytesTesting"],
            swiftSettings: commonSettings
        ),
        .testTarget(
            name: "BytesBase64Tests",
            dependencies: ["Bytes", "BytesBase64", "BytesTestSupport"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        // Cryptography on spans, every primitive in Swift: AEADs (AES-GCM, ChaCha20-Poly1305), AES-CTR and CBC
        // decryption, hashes (SHA-1/2, BLAKE2, MD5), HMAC, KDFs (PBKDF2, HKDF, scrypt), TLS 1.3's and 1.2's key schedules and
        // record layer, P-256/P-384 ECDSA and ECDH, HPKE, RSA verification, DER/PEM/X.509. With `HardwareCrypto`, ARM's
        // AES, SHA, and PMULL instructions through CBytesCrypto's one-instruction wrappers; without it (and under
        // `Portable`), constant-time portable Swift (bitsliced AES, GHASH by integer products).
        .target(
            name: "BytesCrypto",
            dependencies: [
                "Bytes",
                // PEM's Base64.
                "BytesBase64",
                .target(name: "CBytesCrypto", condition: .when(traits: ["HardwareCrypto"])),
            ],
            // `import Builtin`, for carry chains written as LLVM's own overflow intrinsics (ECField's `addWithCarry` and
            // `subtractWithBorrow`, which P256Field, Residue, and RSA's limb loops use).
            swiftSettings: strictSettings + portableSwiftSettings + [.enableExperimentalFeature("BuiltinModule"), .enableExperimentalFeature("RawLayout")]
        ),
        .testTarget(
            name: "BytesCryptoTests",
            dependencies: [
                "Bytes", "BytesCrypto", "BytesTestSupport", "BytesTesting",
                // `import Crypto` on every platform: CryptoKit itself on Apple's (an `@_exported import`), so the
                // tests compare with CryptoKit there and with BoringSSL on Linux, written once (`Crypto.SHA256` apart
                // from BytesCrypto's own `SHA256`).
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            // Not strict memory safety: CryptoKit, the reference, takes `Data`.
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // A TLS client (1.3, and 1.2 with forward secrecy and AEADs) without I/O: the handshake as messages per encryption
        // level (what QUIC needs too), the same over records, and certificate validation. Here for BytesCrypto's `package` key
        // schedule and record protection.
        .target(
            name: "BytesTLS",
            // BytesBase64 for trust stores' PEM.
            dependencies: ["Bytes", "BytesBase64", "BytesCrypto"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        // TLS 1.3 and 1.2 servers in memory, for BytesTLS's tests and benchmarks: not a library, no product.
        .target(
            name: "BytesTLSTestSupport",
            dependencies: ["Bytes", "BytesCrypto", "BytesTLS", "BytesTestSupport"],
            // Not strict memory safety: it signs with Security's RSA.
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        .testTarget(
            name: "BytesTLSTests",
            dependencies: ["Bytes", "BytesCrypto", "BytesTLS", "BytesTLSTestSupport", "BytesTestSupport", "BytesTesting"],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // A QUIC version 1 client transport without I/O (RFC 9000, 9001, 9002): datagrams in and out, streams, loss recovery.
        // Here for BytesCrypto's `package` packet protection.
        .target(
            name: "BytesQUIC",
            dependencies: ["Bytes", "BytesCrypto", "BytesTLS"],
            swiftSettings: strictSettings + portableSwiftSettings
        ),
        // A small QUIC server in memory, for BytesQUIC's tests and benchmarks, and one on a socket that follows a script, for its clients'.
        .target(
            name: "BytesQUICTestSupport",
            dependencies: ["Bytes", "BytesCrypto", "BytesTLS", "BytesQUIC", "BytesTLSTestSupport", "BytesTestSupport"],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        .testTarget(
            name: "BytesQUICTests",
            dependencies: [
                "Bytes", "BytesCrypto", "BytesTLS", "BytesQUIC", "BytesQUICTestSupport", "BytesTLSTestSupport", "BytesTestSupport", "BytesTesting",
            ],
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // (The codecs' tests and benchmarks, and the reference libraries they compare with, moved with BytesCompression
        // to ../BytesCompression.)
        .executableTarget(
            name: "BytesBenchmarks",
            dependencies: [
                "Bytes",
                "BytesAsync",
                "BytesTestSupport",
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/BytesBenchmarks",
            swiftSettings: commonSettings + portableSwiftSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // BytesCrypto's benchmarks and its zero-malloc and zero-syscall gates (Thresholds/CryptoBenchmarks.*), against
        // CryptoKit, CommonCrypto, and Security: BytesCompression's CompressionBenchmarks' crypto rows and
        // BytesBenchmarks' until 2026-12-21. Here, it reaches BytesCrypto's `package` API (signing, SHA-224's helpers).
        .executableTarget(
            name: "CryptoBenchmarks",
            dependencies: [
                "Bytes",
                "BytesCrypto",
                "BytesTLS",
                "BytesQUIC",
                "BytesQUICTestSupport",
                "BytesTLSTestSupport",
                "BytesTestSupport",
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/CryptoBenchmarks",
            swiftSettings: commonSettings + portableSwiftSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // One secret-handling operation of BytesCrypto run many times with a chosen secret, printing the instructions
        // and cycles it took: `Tools/ct-check` compares them across secrets (constant time, decision 3 of
        // Writeups/Codecs-Crypto-Plan-2026-11-28.md). Here, not in BytesCompression, for the `package` signing hooks.
        .executableTarget(
            name: "CryptoTiming",
            dependencies: [
                "Bytes",
                "BytesCommandLine",
                "BytesCrypto",
                "BytesTestSupport",
            ],
            path: "Benchmarks/CryptoTiming",
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // Searches its own memory for what an operation left of its secrets.
        .executableTarget(
            name: "SecretScan",
            dependencies: [
                "Bytes", "BytesCommandLine", "BytesCrypto", "BytesQUIC", "BytesQUICTestSupport", "BytesTestSupport", "BytesTLS", "BytesTLSTestSupport",
            ],
            path: "Benchmarks/SecretScan",
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // Writes BytesCrypto's precomputed curve tables (ECGeneratorTables.swift) from its own arithmetic.
        .executableTarget(
            name: "CryptoTables",
            dependencies: ["BytesCrypto"],
            path: "Benchmarks/CryptoTables",
            swiftSettings: commonSettings + portableSwiftSettings
        ),
        // BytesJSON against JSONSerialization.
        .executableTarget(
            name: "JSONBenchmarks",
            dependencies: [
                "Bytes",
                "BytesJSON",
                "BytesJSONAsync",
                "BytesJSONMacros",
                "BytesTestSupport",
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/JSONBenchmarks",
            swiftSettings: commonSettings + portableSwiftSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
        // Named as when Base64 was its own package, so its thresholds and baselines still match.
        .executableTarget(
            name: "Base64Benchmarks",
            dependencies: [
                "Bytes",
                "BytesBase64",
                "BytesTestSupport",
                .product(name: "BytesBenchmarking", package: "BytesBenchmarking"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/Base64Benchmarks",
            swiftSettings: commonSettings + portableSwiftSettings,
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ] + macroTargets + supportTargets
)
