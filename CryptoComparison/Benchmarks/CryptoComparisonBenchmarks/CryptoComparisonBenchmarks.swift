import Benchmark
import BytesTestSupport
import Contestants

// Every BytesCrypto primitive against the other libraries that have it (MATRIX.md). Rows are named
// "<primitive> <size> [core|API]: <implementation>"; each runs one operation per (scaled) iteration on a fixture made in
// setup. Timing rows measure time, instructions, and CPU; the "Allocations:" rows, single-threaded and apart (the
// malloc interposer perturbs timing), count mallocs and system calls.

/// Under ~50 µs an operation: 1,000 per iteration, as "(K)" in the tables.
var small: Benchmark.Configuration { Benchmark.Configuration(
    metrics: [.wallClock, .instructions, .cycles, .cpuTotal], warmupIterations: 2, scalingFactor: .kilo, maxDuration: .seconds(1), maxIterations: 200
) }
/// Longer operations: one per iteration.
var large: Benchmark.Configuration { Benchmark.Configuration(
    metrics: [.wallClock, .instructions, .cycles, .cpuTotal, .throughput], warmupIterations: 2, scalingFactor: .one, maxDuration: .seconds(1),
    maxIterations: 1000
) }
/// Mallocs and system calls per operation (one per iteration, a few iterations).
var counting: Benchmark.Configuration { Benchmark.Configuration(
    metrics: [.mallocCountTotal, .syscalls], warmupIterations: 2, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: 20
) }

let benchmarks: @Sendable () -> Void = {
    registerAll()
}

/// The rows. Which implementations each has is fixed by the primitive (MATRIX.md), so registration lists them without
/// making a fixture.
func registerAll() {
    for algorithm in HashAlgorithm.allCases {
        let implementations: [Implementation] = algorithm == .sha224
            ? [.bytes, .commonCrypto, .boringSSL, .awsLC] : [.bytes, .cryptoKit, .commonCrypto, .boringSSL, .awsLC, .swiftCrypto]
        for (size, label) in [(64, "64 B"), (1 << 20, "1 MB")] {
            let fixture = Lazy { HashContest(algorithm, size: size) }
            register("\(algorithm.rawValue) \(label)", fixture, implementations, isSmall: size < 4096) { $0.run($1) }
            let mac = Lazy { HMACContest(algorithm, size: size) }
            register("HMAC-\(algorithm.rawValue) \(label)", mac, implementations, isSmall: size < 4096) { $0.run($1) }
        }
    }
    for algorithm in OtherHashAlgorithm.allCases {
        for (size, label) in [(64, "64 B"), (1 << 20, "1 MB")] {
            let fixture = Lazy { OtherHashContest(algorithm, size: size) }
            register("\(algorithm.rawValue) \(label)", fixture, algorithm.implementations, isSmall: size < 4096) { $0.run($1) }
        }
    }
    register("HKDF-SHA-256 32 B", Lazy { HKDFContest() }, [.bytes, .cryptoKit, .boringSSL, .swiftCrypto], isSmall: true) { $0.run($1) }
    for (algorithm, count) in [(HashAlgorithm.sha1, 66), (.sha1, 20), (.sha256, 32)] {
        register("PBKDF2-HMAC-\(algorithm.rawValue) x1000 \(count) B", Lazy { PBKDF2Contest(algorithm, outputByteCount: count) },
                 [.bytes, .commonCrypto, .boringSSL, .swiftCrypto], isSmall: false) { $0.run($1) }
    }
    for bits in [128, 256] {
        for (size, label) in [(1024, "1 KB"), (1 << 20, "1 MB")] {
            let fixture = Lazy { AESCTRContest(keyBits: bits, size: size) }
            // The key's schedule made in every call, by everybody; and kept by those that can (CommonCrypto's cryptor runs on from call to call).
            register("AES-\(bits)-CTR \(label), new key", fixture, [.bytes, .commonCrypto, .boringSSL, .awsLC, .swiftCrypto], isSmall: size < 4096) {
                $0.run($1)
            }
            register("AES-\(bits)-CTR \(label)", fixture, AESCTRContest.keyKeepers, isSmall: size < 4096) { $0.runKeyKept($1) }
        }
    }
    for bits in [128, 256] {
        for (size, label) in [(1024, "1 KB"), (1 << 20, "1 MB")] {
            register("AES-\(bits)-CBC decrypt \(label)", Lazy { AESCBCContest(keyBits: bits, size: size) },
                     [.bytes, .commonCrypto, .boringSSL], isSmall: size < 4096) { $0.run($1) }
        }
        register("QUIC header protection AES-\(bits)", Lazy { HeaderProtectionContest(aesKeyBits: bits) }, [.bytes, .commonCrypto, .boringSSL],
                 isSmall: true) { $0.run($1) }
    }
    register("QUIC header protection ChaCha20", Lazy { HeaderProtectionContest(aesKeyBits: nil) }, [.bytes, .boringSSL], isSmall: true) { $0.run($1) }
    let aeadSizes = [(0, "0 B"), (16, "16 B"), (64, "64 B"), (1350, "1,350 B"), (1373, "1,373 B"), (16384, "16 KB"), (1 << 20, "1 MB")]
    for algorithm in AEADAlgorithm.allCases {
        for (size, label) in aeadSizes {
            let fixture = Lazy { AEADContest(algorithm, size: size) }
            register("\(algorithm.rawValue) seal \(label)", fixture, AEADContest.implementations, isSmall: size < 65536) { $0.seal($1) }
            register("\(algorithm.rawValue) open \(label)", fixture, AEADContest.implementations, isSmall: size < 65536, checks: true) {
                $0.open($1)
            }
        }
    }
    // The multi-core forms (Bytes only: no other library has one), on the performance cores.
    let lanes = parallelLanes
    for (size, label) in [(1 << 20, "1 MB"), (16 << 20, "16 MB")] {
        for algorithm in AEADAlgorithm.allCases {
            let fixture = Lazy { AEADContest(algorithm, size: size) }
            register("\(algorithm.rawValue) seal \(label) \(lanes) lanes", fixture, [.bytes], isSmall: false, threaded: true) { contest, _ in
                contest.sealLanes(lanes)
            }
            register("\(algorithm.rawValue) open \(label) \(lanes) lanes", fixture, [.bytes], isSmall: false, checks: true, threaded: true) { contest, _ in
                contest.openLanes(lanes)
            }
        }
        for bits in [128, 256] {
            register("AES-\(bits)-CTR \(label) \(lanes) lanes", Lazy { AESCTRContest(keyBits: bits, size: size) }, [.bytes], isSmall: false, threaded: true) {
                contest, _ in contest.runLanes(lanes)
            }
        }
    }
    for (cost, parallelism, lanes) in [(1 << 14, 1, 1), (1 << 14, 4, 1), (1 << 14, 4, 4)] {
        let label = "scrypt N=2^14 r=8 p=\(parallelism)" + (lanes > 1 ? " \(lanes) lanes" : "")
        let implementations: [Implementation] = lanes > 1 ? [.bytes] : [.bytes, .boringSSL, .swiftCrypto]
        let fixture = Lazy { ScryptContest(cost: cost, parallelism: parallelism, lanes: lanes) }
        // The memory (16 MB) made in every call, by everybody; and kept, which only ours can.
        register(label, fixture, implementations, isSmall: false, threaded: lanes > 1) { $0.run($1) }
        register("\(label), memory kept", fixture, [.bytes], isSmall: false, threaded: lanes > 1) { contest, _ in contest.runMemoryKept() }
    }
    for curve in CurveName.allCases {
        let fixture = Lazy { CurveContest(curve) }
        for operation in CurveOperation.allCases {
            register("\(curve.rawValue) \(operation.rawValue)", fixture, CurveContest.implementations(operation), isSmall: true) {
                $0.run($1, operation)
            }
        }
    }
    let x25519 = Lazy { X25519Contest() }
    for operation in X25519Operation.allCases {
        register("X25519 \(operation.rawValue)", x25519, X25519Contest.implementations, isSmall: true) { $0.run($1, operation) }
    }
    let ed25519 = Lazy { Ed25519Contest() }
    register("Ed25519 sign 64 B", ed25519, Ed25519Contest.implementations, isSmall: true) { $0.run($1, .sign) }
    register("Ed25519 verify 64 B", ed25519, Ed25519Contest.implementations, isSmall: true, checks: true) { $0.run($1, .verify) }
    for bits in [2048, 3072, 4096] {
        let fixture = Lazy { RSASignContest(bits: bits) }
        for operation in RSASignOperation.allCases {
            register("RSA-\(bits) \(operation.rawValue)", fixture, RSASignContest.implementations, isSmall: false) { $0.run($1, operation) }
        }
    }
    let p521 = Lazy { P521Contest() }
    for operation in P521Contest.operations {
        register("P-521 \(operation.rawValue)", p521, P521Contest.implementations(operation), isSmall: false) { $0.run($1, operation) }
    }
    for bits in [2048, 3072, 4096] {
        let fixture = Lazy { RSAContest(bits: bits) }
        for operation in RSAOperation.allCases {
            register("RSA-\(bits) \(operation.rawValue)", fixture, RSAContest.implementations, isSmall: true, checks: true) {
                $0.run($1, operation)
            }
        }
    }
    let hpke = Lazy { HPKEContest() }
    register("HPKE P-256 AES-256-GCM seal 32 B", hpke, [.bytes, .cryptoKit, .boringSSL, .swiftCrypto], isSmall: true) { $0.seal($1) }
    register("HPKE P-256 AES-256-GCM open 32 B", hpke, [.bytes, .cryptoKit, .boringSSL, .swiftCrypto], isSmall: true) { $0.open($1) }
    let mlkem = Lazy { MLKEMContest() }
    for operation in MLKEMOperation.allCases {
        register("ML-KEM-768 \(operation.rawValue)", mlkem, MLKEMContest.implementations, isSmall: true) { $0.run($1, operation) }
    }
    for (name, label) in [("Apple Root CA - G3", "G3 (P-384)"), ("ACCVRAIZ1", "ACCVRAIZ1 (RSA-4096)")] {
        let fixture = Lazy { try! X509Contest(name) }
        register("X.509 parse \(label)", fixture, [.bytes, .security, .boringSSL], isSmall: true) { $0.parse($1) }
        register("X.509 parse and check self-signature \(label)", fixture, [.bytes, .boringSSL], isSmall: true, checks: true) { $0.verify($1) }
    }
    let keys = Lazy { KeyParsingContest() }
    register("P-256 public key DER parse", keys, [.bytes, .cryptoKit, .boringSSL, .swiftCrypto], isSmall: true) { $0.parseDER($1) }
    register("P-256 public key PEM parse", keys, [.bytes, .cryptoKit, .swiftCrypto], isSmall: true) { $0.parsePEM($1) }
}

/// A timing row and an allocation row for each implementation listed.
///
/// - Parameters:
///   - checks: The operation returns 1 for success (opens, verifies, parses): setup requires it, so a row can't time a
///     failure path in a build the tests don't cover.
///   - threaded: The operation runs on several threads: no allocation row (the malloc interposer counts only
///     single-threaded work reliably).
func register<F>(
    _ title: String, _ fixture: Lazy<F>, _ implementations: [Implementation], isSmall: Bool, checks: Bool = false, threaded: Bool = false,
    _ operation: @escaping (F, Implementation) -> UInt8
) {
    // Unsafe: captured by a `@Sendable` setup. Safe: a benchmark's setup and body run in turn, never both at once.
    nonisolated(unsafe) let operation = operation
    for implementation in implementations {
        Benchmark("\(title): \(implementation.rawValue)", configuration: isSmall ? small : large) { benchmark in
            let fixture = fixture.value
            for _ in benchmark.scaledIterations {
                blackHole(operation(fixture, implementation))
            }
        } setup: {
            let result = operation(fixture.value, implementation)
            precondition(!checks || result == 1, "\(title): \(implementation.rawValue) failed")
        }
        guard !threaded else { continue }
        Benchmark("Allocations: \(title): \(implementation.rawValue)", configuration: counting) { benchmark in
            let fixture = fixture.value
            for _ in benchmark.scaledIterations {
                blackHole(operation(fixture, implementation))
            }
        } setup: {
            _ = operation(fixture.value, implementation)
        }
    }
}
