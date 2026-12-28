import Benchmark
import BytesBenchmarkFixtures
import BytesTestSupport

func registerQUICDatagramBenchmarks() {
    let bytes = QUICDatagramsFixture.count * QUICDatagramsFixture.payloadByteCount
    let sending = Lazy { QUICDatagramsFixture(receiving: 0) }
    register("QUIC client send 10000 datagrams: Bytes", configuration: Fixtures.quicConfiguration, sending, check: { $1 == bytes }) { $0.send() }
    let receiving = Lazy { QUICDatagramsFixture(receiving: 51) }
    register("QUIC client receive 10000 datagrams: Bytes", configuration: Fixtures.quicConfiguration, receiving, check: { $1 == bytes }) { $0.receive() }
    let both = Lazy { QUICDatagramsFixture(receiving: 12) }
    register("Allocations:QUIC_client_datagrams", configuration: Fixtures.allocationConfiguration, both, check: { $1 == 2 * bytes }) { $0.send() + $0.receive() }
}
