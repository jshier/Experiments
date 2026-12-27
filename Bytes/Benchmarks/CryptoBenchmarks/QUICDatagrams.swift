import Benchmark
import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport

// QUIC's datagrams (RFC 9221), 10,000 of 100 bytes each way: eleven to a packet, through the connection's one buffer for each direction.

final class QUICDatagramsFixture {
    static let count = 10000
    static let payloadByteCount = 100
    private static let datagramByteCount = 1200
    /// How many wait to be sent at once.
    private static let batch = 1000

    let link: QUICTestLink
    private let payload = SampleBytes.random(payloadByteCount)
    /// Packets with ten thousand of the server's datagrams for each round, one after another.
    private var rounds: [[UInt8]] = []
    private var next = 0
    private var buffer = [UInt8](repeating: 0, count: 2048)

    /// - Parameter rounds: How many times ten thousand can be received.
    init(receiving rounds: Int) {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.maximumDatagramFrameSize = 65535 }
        var configuration = QUICConfiguration()
        configuration.maximumDatagramFrameByteCount = 65535
        configuration.maximumDatagramByteCount = Self.datagramByteCount
        link = QUICTestLink(options, configuration)
        precondition(link.connect())
        let frame = QUICTestServer.datagram(payload), room = Self.datagramByteCount - 21
        for _ in 0..<rounds {
            var bytes: [UInt8] = [], count = 0
            while count < Self.count {
                var frames: [UInt8] = []
                while count < Self.count, frames.count + frame.count <= room {
                    frames += frame
                    count += 1
                }
                bytes += link.server.packet(frames + [UInt8](repeating: 0, count: room - frames.count), level: 2)
            }
            self.rounds.append(bytes)
        }
    }

    /// Reads ten thousand, 32 packets arriving at a time.
    @inline(never)
    func receive() -> Int {
        precondition(next < rounds.count, "More iterations than rounds")
        var offset = 0, received = 0
        let end = rounds[next].count
        while offset < end {
            rounds[next].withUnsafeMutableBytes { bytes in
                for _ in 0..<32 where offset < end {
                    var datagram = MutableRawSpan(_unsafeStart: bytes.baseAddress! + offset, byteCount: Self.datagramByteCount)
                    link.client.receive(&datagram, now: link.now)
                    offset += Self.datagramByteCount
                }
            }
            while let count = link.client.readDatagram({ $0.byteCount }) {
                received += count
            }
            while link.sendDatagram(with: &buffer) {}
            link.now += 1000
        }
        next += 1
        return received
    }

    /// Sends ten thousand until their packets were acknowledged.
    @inline(never)
    func send() -> Int {
        var sent = 0
        let payload = payload
        for _ in 0..<(Self.count / Self.batch) {
            for _ in 0..<Self.batch where link.client.sendDatagram(payload.span.bytes, now: link.now) == .queued {
                sent += Self.payloadByteCount
            }
            link.deliverEverything(with: &buffer)
        }
        precondition(link.client.droppedOutgoingDatagramCount == 0)
        return sent
    }
}

func registerQUICDatagramBenchmarks() {
    let bytes = QUICDatagramsFixture.count * QUICDatagramsFixture.payloadByteCount
    let sending = Lazy { QUICDatagramsFixture(receiving: 0) }
    register("QUIC client send 10000 datagrams: Bytes", configuration: Fixtures.quicConfiguration, sending, check: { $1 == bytes }) { $0.send() }
    let receiving = Lazy { QUICDatagramsFixture(receiving: 51) }
    register("QUIC client receive 10000 datagrams: Bytes", configuration: Fixtures.quicConfiguration, receiving, check: { $1 == bytes }) { $0.receive() }
    let both = Lazy { QUICDatagramsFixture(receiving: 12) }
    register("Allocations:QUIC_client_datagrams", configuration: Fixtures.allocationConfiguration, both, check: { $1 == 2 * bytes }) { $0.send() + $0.receive() }
}
