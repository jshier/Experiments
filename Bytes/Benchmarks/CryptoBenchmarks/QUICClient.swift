import Benchmark
import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLSTestSupport

// BytesQUIC's client: 1-RTT packets with a stream's data opened and read, and written and sealed, a megabyte at a time;
// and the gates: nothing allocated a packet either way. A received datagram is decrypted where it is, so each one serves
// once: the fixture has as many megabytes as the benchmark's iterations, made ahead.

final class QUICClientFixture {
    static let megabyte = 1 << 20
    /// What an Ethernet frame leaves for UDP's payload over IPv6.
    static let datagramByteCount = 1452
    /// Datagrams handed over at a time, as `recvmsg_x` would.
    static let batch = 32

    let link: QUICTestLink
    let id: QUICStreamID
    /// Datagrams of `datagramByteCount` one after another, each megabyte's.
    private var datagrams: [[UInt8]] = []
    private var next = 0
    private var buffer = [UInt8](repeating: 0, count: 2048)
    private let plaintext: [UInt8]
    var checksum: UInt64 = 0

    /// - Parameter megabytes: How many megabytes can be received.
    init(_ suite: TLSCipherSuite, receiving megabytes: Int) {
        var options = QUICTestServer.Options()
        options.tls.suite = suite
        (options.streamWindow, options.connectionWindow) = (1 << 40, 1 << 40)
        var configuration = QUICConfiguration()
        configuration.maximumDatagramByteCount = Self.datagramByteCount
        link = QUICTestLink(options, configuration)
        precondition(link.connect())
        id = link.client.openStream()!
        plaintext = SampleBytes.random(Self.megabyte)
        // The largest frame that fits: a short header of 5 bytes, a frame's of 13 at its longest here, and the tag.
        let count = Self.datagramByteCount - 5 - 13 - 16
        var offset: UInt64 = 0
        for _ in 0..<megabytes {
            var bytes: [UInt8] = [], position = 0
            bytes.reserveCapacity(Self.megabyte / count * Self.datagramByteCount + 2 * Self.datagramByteCount)
            while position < Self.megabyte {
                let data = plaintext[position..<min(position + count, Self.megabyte)]
                var frames = QUICTestServer.stream(id.rawValue, data, at: offset)
                frames += [UInt8](repeating: 0, count: Self.datagramByteCount - 5 - 16 - frames.count)
                bytes += link.server.packet(frames, level: 2)
                position += data.count
                offset += UInt64(data.count)
            }
            datagrams.append(bytes)
        }
    }

    /// Opens and reads a megabyte, acknowledging it as the driver's loop would.
    @inline(never)
    func receive() -> Int {
        precondition(next < datagrams.count, "More iterations than megabytes")
        var offset = 0, received = 0, now = link.now
        let end = datagrams[next].count
        while offset < end {
            datagrams[next].withUnsafeMutableBytes { bytes in
                for _ in 0..<Self.batch where offset < end {
                    var datagram = MutableRawSpan(_unsafeStart: bytes.baseAddress! + offset, byteCount: Self.datagramByteCount)
                    link.client.receive(&datagram, now: now)
                    offset += Self.datagramByteCount
                }
            }
            while let event = link.client.nextEvent() {
                precondition(event == .streamReadable(id))
            }
            while case let count = link.client.read(from: id, { bytes in
                checksum &+= UInt64(bytes.byte(at: bytes.byteCount - 1))
                return bytes.byteCount
            }), count > 0 {
                received += count
            }
            while send(now) > 0 {}
            now += 1000
        }
        next += 1
        link.now = now
        return received
    }

    @inline(__always)
    private func send(_ now: UInt64) -> Int {
        buffer.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            return link.client.nextDatagram(into: &span, now: now)
        }
    }

    /// Writes, seals, and has acknowledged a megabyte.
    @inline(never)
    func sendMegabyte() -> Int {
        var written = 0, now = link.now
        let plaintext = plaintext
        while written < Self.megabyte || !link.client.hasDeliveredEverything {
            written += link.client.write(plaintext.span.bytes.extracting(written...), to: id)
            var sent = 0
            while sent < Self.batch, send(now) > 0 {
                sent += 1
            }
            now += 100_000
            acknowledge(now)
        }
        while link.client.nextEvent() != nil {}
        link.now = now
        return written
    }

    /// One ACK frame for every packet so far, made without allocating.
    private func acknowledge(_ now: UInt64) {
        // (Not the number the client left out, last of all perhaps.)
        let skipped = link.client.skippedPacketNumber, next = link.client.nextPacketNumber
        let largest = next - (skipped == next - 1 ? 2 : 1)
        let count = buffer.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            return link.server.writeAcknowledgement(from: 0, to: largest, omitting: skipped, into: &span)
        }
        buffer.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeStart: bytes.baseAddress!, byteCount: count)
            link.client.receive(&span, now: now)
        }
    }
}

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
        .init(metrics: [.wallClock, .instructions, .throughput], warmupIterations: 0, scalingFactor: .one, maxDuration: .seconds(1), maxIterations: 50)
    }
}
