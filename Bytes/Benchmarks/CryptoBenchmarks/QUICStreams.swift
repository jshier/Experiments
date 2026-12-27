import Benchmark
import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport

// A stream for each message, as WebTransport and HTTP/3 have them: 1,000 of them, all open at once or ten at a time. What one costs shouldn't depend on how
// many others there are, and nothing is allocated for them once as many were open before.

final class QUICStreamsFixture {
    static let count = 1000
    /// Few enough that eleven fit in a packet.
    static let messageByteCount = 90
    private static let datagramByteCount = 1200

    let link: QUICTestLink
    private let message = SampleBytes.random(messageByteCount)
    /// Datagrams with a thousand of the server's streams for each round, one after another.
    private var rounds: [[UInt8]] = []
    private var next = 0
    private var buffer = [UInt8](repeating: 0, count: 2048)

    /// - Parameter rounds: How many times a thousand messages can be received.
    init(receiving rounds: Int) {
        var options = QUICTestServer.Options()
        options.connectionWindow = 1 << 40
        options.editParameters = { $0.initialMaximumStreamsUnidirectional = 1 << 40 }
        var configuration = QUICConfiguration()
        configuration.serverUnidirectionalStreams = 2 * Self.count
        configuration.maximumDatagramByteCount = Self.datagramByteCount
        link = QUICTestLink(options, configuration)
        precondition(link.connect())
        var number: UInt64 = 0
        for _ in 0..<rounds {
            var bytes: [UInt8] = []
            let end = number + UInt64(Self.count)
            while number < end {
                var frames: [UInt8] = []
                while number < end, frames.count + Self.messageByteCount + 12 <= Self.datagramByteCount - 21 {
                    var frame: [UInt8] = [0x0B]
                    frame.append(number * 4 + 3, as: .quic)
                    frame.append(UInt64(Self.messageByteCount), as: .quic)
                    frames += frame + message
                    number += 1
                }
                frames += [UInt8](repeating: 0, count: Self.datagramByteCount - 21 - frames.count)
                bytes += link.server.packet(frames, level: 2)
            }
            self.rounds.append(bytes)
        }
    }

    /// Reads a thousand messages, `batch` datagrams (of eleven) arriving at a time.
    @inline(never)
    func receive(batch: Int) -> Int {
        precondition(next < rounds.count, "More iterations than rounds")
        var offset = 0, received = 0
        let end = rounds[next].count
        while offset < end {
            rounds[next].withUnsafeMutableBytes { bytes in
                for _ in 0..<batch where offset < end {
                    var datagram = MutableRawSpan(_unsafeStart: bytes.baseAddress! + offset, byteCount: Self.datagramByteCount)
                    link.client.receive(&datagram, now: link.now)
                    offset += Self.datagramByteCount
                }
            }
            while let event = link.client.nextEvent() {
                guard case let .streamReadable(id) = event else { continue }
                received += link.client.read(from: id) { $0.byteCount }
            }
            while link.sendDatagram(with: &buffer) {}
            link.now += 1000
        }
        next += 1
        return received
    }

    /// Sends a thousand messages, each on its stream, `batch` streams at a time, until all were acknowledged.
    @inline(never)
    func send(batch: Int) -> Int {
        var opened = 0, written = 0
        let message = message
        while opened < Self.count {
            for _ in 0..<batch {
                let id = link.client.openStream(bidirectional: false)!
                written += link.client.write(message.span.bytes, to: id)
                link.client.finish(id)
            }
            opened += batch
            link.deliverEverything(with: &buffer)
        }
        return written
    }
}

extension QUICTestLink {
    /// Has the client write one datagram, for nobody.
    @inline(__always)
    func sendDatagram(with buffer: inout [UInt8]) -> Bool {
        buffer.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            return client.nextDatagram(into: &span, now: now) > 0
        }
    }

    /// Has the client send until everything it has was acknowledged, 32 datagrams at a time.
    func deliverEverything(with buffer: inout [UInt8]) {
        while !client.hasDeliveredEverything {
            var sent = 0
            while sent < 32, sendDatagram(with: &buffer) {
                sent += 1
            }
            now += 100_000
            // One ACK frame for every packet so far (but the number the client left out, last of all perhaps), made without allocating.
            let skipped = client.skippedPacketNumber, next = client.nextPacketNumber
            buffer.withUnsafeMutableBytes { bytes in
                var span = MutableRawSpan(_unsafeBytes: bytes)
                let count = server.writeAcknowledgement(from: 0, to: next - (skipped == next - 1 ? 2 : 1), omitting: skipped, into: &span)
                var datagram = MutableRawSpan(_unsafeStart: bytes.baseAddress!, byteCount: count)
                client.receive(&datagram, now: now)
            }
        }
        while client.nextEvent() != nil {}
    }
}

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
