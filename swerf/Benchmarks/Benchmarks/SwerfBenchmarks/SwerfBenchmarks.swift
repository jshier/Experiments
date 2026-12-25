@unsafe @preconcurrency import Benchmark
import BytesBenchmarking
import SwerfCore

/// What a setup makes for the runs after it.
final class Lazy<Value>: @unchecked Sendable {
    private var stored: Value?
    var value: Value { stored! }
    func make(_ body: () -> Value) { if stored == nil { stored = body() } }
}

let benchmarks: @Sendable () -> Void = {
    // A transfer's mallocs are what a worker makes at its start, however much it moves: the larger ones have the smaller ones' number.
    // (Only they are gated: calls and instructions depend on how the two ends keep pace.)
    for (name, kind, isDatagrams, megabytes) in [
        ("Send_TCP_64_MB", Transfer.Kind.sending, false, 64), ("Send_TCP_1_GB", .sending, false, 1024),
        ("Receive_TCP_64_MB", .receiving, false, 64), ("Receive_TCP_1_GB", .receiving, false, 1024),
        ("Send_UDP_4_MB", .sending, true, 4), ("Send_UDP_64_MB", .sending, true, 64),
        ("Receive_UDP_4_MB", .receiving, true, 4), ("Receive_UDP_64_MB", .receiving, true, 64),
    ] {
        let transfer = Lazy<Transfer>()
        Benchmark("Transfer:\(name)", configuration: .init(
            metrics: [.mallocCountTotal], warmupIterations: 1, maxDuration: .seconds(1), maxIterations: 20,
            thresholds: [.mallocCountTotal: .init(absolute: [.p90: 0])]
        )) { benchmark in
            for _ in benchmark.scaledIterations { transfer.value.run() }
        } setup: {
            transfer.make { Transfer(kind, isDatagrams: isDatagrams, byteCount: isDatagrams ? (megabytes << 20) / 1400 * 1400 : megabytes << 20) }
        }
    }

    BenchmarkLimit.enforce()
}
