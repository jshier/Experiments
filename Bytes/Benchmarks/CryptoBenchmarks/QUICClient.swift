import Benchmark
import Bytes
import BytesBenchmarkFixtures
import BytesCrypto
import BytesTestSupport

// BytesQUIC's client: packets with a stream's data received and sent, a megabyte at a time, and the gates (the fixtures are
// BytesBenchmarkFixtures', in Bytes).

func registerQUICClientBenchmarks() {
    for (name, suite) in [("AES-128-GCM", TLSCipherSuite.aes128GCMSHA256), ("ChaCha20-Poly1305", .chaCha20Poly1305SHA256)] {
        // Setup's checked run, and the iterations.
        let receiving = Lazy { QUICClientFixture(suite, receiving: 51) }
        register("QUIC client receive 1 MB \(name): Bytes", configuration: Fixtures.quicConfiguration, receiving, check: { $1 == 1 << 20 }) { $0.receive() }
        let sending = Lazy { QUICClientFixture(suite, receiving: 0) }
        register("QUIC client send 1 MB \(name): Bytes", configuration: Fixtures.quicConfiguration, sending, check: { $1 == 1 << 20 }) { $0.sendMegabyte() }
    }
    let both = Lazy { QUICClientFixture(.aes128GCMSHA256, receiving: 12) }
    register("Allocations:QUIC_client_packets", configuration: Fixtures.allocationConfiguration, both) { $0.receive() + $0.sendMegabyte() }
    registerQUICStreamBenchmarks()
    registerQUICDatagramBenchmarks()
}

extension Fixtures {
    /// `largeConfiguration` with the iterations bounded by the data made for them.
    static var quicConfiguration: Benchmark.Configuration {
        .init(metrics: [.wallClock, .instructions, .cycles, .throughput], warmupIterations: 0, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: 50)
    }
}
