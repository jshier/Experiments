import Benchmark
import BytesBenchmarking
import BytesTestSupport
import Foundation

// BytesCrypto's benchmarks, in its own package (since 2026-12-21: until then its rows were in BytesCompression's
// CompressionBenchmarks, and its signing and hash rows in BytesBenchmarks). Ciphers, AEADs, TLS records,
// hashes, MACs, KDFs, scrypt, X.509, ECC, and RSA against Apple's (CryptoKit, CommonCrypto, Security), and the
// zero-malloc and zero-syscall gates (`Thresholds/CryptoBenchmarks.Allocations:*`). The two deflate + TLS pipeline
// gates stayed in BytesCompression, which Bytes can't depend on.
//
// Fixtures are `Lazy` values (BytesTestSupport), made by the setup of a benchmark that uses them: package-benchmark
// runs each benchmark in a process of its own, and every process (and the one that lists them) runs the whole
// registration closure first, so what registration makes is made once per benchmark in the target, whichever runs.

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Fixtures.defaultConfiguration
    registerScryptBenchmarks()
    registerX509Benchmarks()
    registerECCBenchmarks()
    registerECCAllocationBenchmarks()
    registerRSABenchmarks()
    registerRSAAllocationBenchmarks()
    registerAEADBenchmarks()
    registerPrimitiveBenchmarks()
    registerSigningAndHashBenchmarks()
    registerSigningAndHashAllocationBenchmarks()
    registerCryptoAllocationBenchmarks()
    registerTLSClientBenchmarks()
    registerQUICClientBenchmarks()
    BenchmarkLimit.enforce()
}

/// Registers `name`: `run` once per iteration on the fixture. Setup makes the fixture, then runs `run` once and
/// checks its result with `check` (that first run is also the warmup: large inputs' configurations have none).
func register<F, R>(
    _ name: String, configuration: Benchmark.Configuration? = nil, _ fixture: Lazy<F>,
    check: @escaping (F, R) -> Bool = { _, _ in true }, _ run: @escaping (F) throws -> R
) {
    // Unsafe: captured by `setup`, which must be `@Sendable`. Safe: package-benchmark runs a benchmark's setup and then its body, never both at once, so a
    // buffer that they share is used by one at a time.
    nonisolated(unsafe) let run = run, check = check
    Benchmark(name, configuration: configuration ?? Benchmark.defaultConfiguration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations {
            try blackHole(run(fixture))
        }
    } setup: {
        let fixture = fixture.value
        let result = try run(fixture)
        precondition(check(fixture, result), "\(name): wrong result")
    }
}

enum Fixtures {
    /// `make()`'s result, cached in the corpus directory under `key` (shared with BytesCompression's benchmarks, which
    /// had these rows first): RSA keys take seconds to generate, and randomized signatures made fresh would vary the
    /// instruction counts, and each benchmark runs in a process of its own.
    static func cached(_ key: String, _ make: () -> [UInt8]) -> [UInt8] {
        let url = Corpus.root.appending(path: "cache").appending(path: key)
        if let data = FileManager.default.contents(atPath: url.path) { return [UInt8](data) }
        let bytes = make()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(bytes).write(to: url)
        return bytes
    }

    /// An API response: `count` records like `{"id":17,"name":"sensor-17","temperature":21.5,…}` (as
    /// BytesCompression's benchmarks make them).
    static func json(count: Int) -> [UInt8] {
        var generator = SplitMix64(seed: UInt64(count))
        var text = "["
        for index in 0..<count {
            if index > 0 { text += "," }
            let temperature = Double(generator.next() % 4000) / 100 - 5
            let active = generator.next() & 1 == 0
            text += #"{"id":\#(index),"name":"sensor-\#(index)","temperature":\#(temperature),"#
            text += #""active":\#(active),"tags":["building-\#(generator.next() % 12)","floor-\#(generator.next() % 30)"]}"#
        }
        return Array((text + "]").utf8)
    }

    /// The gates' TLS input: a 120 KB API response, then a 1.6 KB one (BytesCompression's gates' content).
    static func gateContent() -> [UInt8] {
        json(count: 1_200) + json(count: 16)
    }

    // Timing configurations count no allocations: package-benchmark's malloc interposer costs every allocation time,
    // which biases comparisons against references that allocate per call (CryptoKit). The gates count them.

    /// Most benchmarks: up to 1,000 samples in 200 ms (operations under 0.2 ms get all 1,000, a 10 ms one 20), and
    /// one warmup iteration after setup's checked run.
    static var defaultConfiguration: Benchmark.Configuration {
        .init(
            metrics: [.wallClock, .instructions, .cycles, .throughput],
            warmupIterations: 1,
            scalingFactor: .one,
            maxDuration: .milliseconds(200),
            maxIterations: 1_000
        )
    }

    /// Operations of 2–500 ms: 10 samples, or as many as fit in a second, with setup's checked run as the warmup.
    static var largeConfiguration: Benchmark.Configuration {
        .init(
            metrics: [.wallClock, .instructions, .cycles, .throughput],
            warmupIterations: 0,
            scalingFactor: .one,
            maxDuration: .seconds(1),
            maxIterations: 10
        )
    }

    /// The gates (`Thresholds/`): no allocations and no system calls. Both counts are deterministic, so a few
    /// iterations suffice; the warmup runs lazy initializers outside the measurement.
    static var allocationConfiguration: Benchmark.Configuration {
        let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
        return .init(
            metrics: [.mallocCountTotal, .syscalls],
            warmupIterations: 1,
            maxIterations: 10,
            thresholds: [.mallocCountTotal: zero, .syscalls: zero]
        )
    }

    /// The gates of what does allocate or call the system: their thresholds' counts (in `Thresholds/`), give or take
    /// `mallocs` and `syscalls` at p90, so a change either way shows.
    static func countConfiguration(mallocs: Int, syscalls: Int) -> Benchmark.Configuration {
        .init(
            metrics: [.mallocCountTotal, .syscalls],
            warmupIterations: 1,
            maxIterations: 10,
            thresholds: [
                .mallocCountTotal: BenchmarkThresholds(absolute: [.p90: mallocs]),
                .syscalls: BenchmarkThresholds(absolute: [.p90: syscalls]),
            ]
        )
    }
}
