import Benchmark
import BytesBenchmarkFixtures
import BytesTestSupport

func registerQUICStreamBenchmarks() {
    let bytes = QUICStreamsFixture.count * QUICStreamsFixture.messageByteCount
    for (name, streams, datagrams) in [("10 at a time", 10, 1), ("at once", 1000, 100)] {
        let sending = Lazy { QUICStreamsFixture(receiving: 0) }
        register("QUIC client send 1000 streams \(name): Bytes", configuration: Fixtures.quicConfiguration, sending, check: { $1 == bytes }) {
            $0.send(batch: streams)
        }
        let receiving = Lazy { QUICStreamsFixture(receiving: 51) }
        register("QUIC client receive 1000 streams \(name): Bytes", configuration: Fixtures.quicConfiguration, receiving, check: { $1 == bytes }) {
            $0.receive(batch: datagrams)
        }
    }
    let both = Lazy { QUICStreamsFixture(receiving: 12) }
    register("Allocations:QUIC_client_streams", configuration: Fixtures.allocationConfiguration, both, check: { $1 == 2 * bytes }) {
        $0.send(batch: 1000) + $0.receive(batch: 100)
    }
}
