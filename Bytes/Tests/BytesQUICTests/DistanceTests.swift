import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// Uploads over long and narrow paths, on the link's own clock.
struct DistanceTests {
    private static let data = SampleBytes.random(6 << 20)

    /// A connection to a server that takes as much as there is, over a path of `delay` milliseconds each way.
    private static func link(delay: UInt64, _ configuration: QUICConfiguration = QUICConfiguration(), seed: UInt64 = 1) -> QUICTestLink {
        var options = QUICTestServer.Options()
        (options.streamWindow, options.connectionWindow) = (16 << 20, 24 << 20)
        let link = QUICTestLink(options, configuration, network: .init(delay: delay * 1_000_000), seed: seed)
        #expect(link.connect())
        return link
    }

    /// Sends the data on a stream as the connection takes it, and returns how many milliseconds the network's clock says it took.
    private static func upload(_ link: QUICTestLink) -> Int {
        let id = link.client.openStream()!, start = link.now
        var written = 0
        let isDone = link.run(limit: 10_000_000) { link in
            if written < data.count {
                written += link.client.write(data.span.bytes.extracting(written...), to: id)
                if written == data.count { link.client.finish(id) }
            }
            return link.client.isDelivered(id)
        }
        #expect(isDone && link.server.streams[id.rawValue]?.received == data)
        return Int((link.now - start) / 1_000_000)
    }

    /// The send buffer grows with what the path holds: one that didn't would send 1 MB in each round trip.
    @Test func longPath() {
        var fixed = QUICConfiguration()
        fixed.maximumStreamSendBuffer = fixed.streamSendBuffer
        let (growing, stuck) = (Self.upload(Self.link(delay: 50)), Self.upload(Self.link(delay: 50, fixed)))
        #expect(growing < 1100 && stuck > growing + 200, "\(growing) and \(stuck) ms")
    }

    /// A link of 5 MB/s with a queue of 100 KB behind a round trip of 40 ms: nearly all of it is used, and little is sent twice.
    @Test func narrowPath() {
        let link = Self.link(delay: 20)
        (link.network.bandwidth, link.network.queue) = (5_000_000, 100_000)
        let time = Self.upload(link)
        #expect(time < 1700 && link.overflowCount < 500, "\(time) ms, \(link.overflowCount) dropped")
    }

    /// Bursts with pauses between them don't make the window much larger than they are, though the pacer holds back after each one's last datagram
    /// (RFC 9002, 7.8).
    @Test func burstsLeaveTheWindow() {
        let link = Self.link(delay: 25)
        link.sendsOnlyWhenWoken = true
        for _ in 0..<60 {
            let id = link.client.openStream()!
            #expect(link.client.write(Self.data.span.bytes.extracting(first: 20000), to: id) == 20000)
            link.client.finish(id)
            #expect(link.run { $0.client.isDelivered(id) })
            link.now += 1_000_000_000
        }
        #expect(link.client.recoveryState.window < 45000, "window \(link.client.recoveryState.window)")
    }

    /// When a response has come, all of it is acknowledged, with nothing more asked of the client than what it has to send.
    @Test func responseEndsAcknowledged() {
        let link = Self.link(delay: 20)
        for index in 0..<10 {
            let id = link.client.openStream()!
            link.client.finish(id)
            let data = Self.data[..<(200_000 + index * 1200)]
            var sent = 0
            while sent < data.count {
                // 20 packets a millisecond.
                for _ in 0..<20 where sent < data.count {
                    let end = min(sent + 1100, data.count)
                    link.deliver(link.server.packet(QUICTestServer.stream(id.rawValue, data[sent..<end], at: UInt64(sent), isFinal: end == data.count), level: 2))
                    sent = end
                }
                link.pump()
                link.now += 1_000_000
            }
            #expect(link.client.nextTimeout.map { $0 > link.now + 25_000_000 } ?? true, "response \(index)")
            link.run { $0.isQuiet }
        }
    }

    /// A window's datagrams don't all leave at once: a queue for a few holds them.
    @Test func paced() {
        let link = Self.link(delay: 20)
        // Room for a third of the window, on a link that's never the limit.
        let id = link.client.openStream()!
        #expect(link.client.write(Self.data.span.bytes.extracting(first: 200_000), to: id) == 200_000)
        link.client.finish(id)
        (link.network.bandwidth, link.network.queue) = (100_000_000, 40_000)
        #expect(link.run { $0.client.isDelivered(id) })
        #expect(link.overflowCount == 0 && link.client.recoveryState.window > 100_000, "\(link.overflowCount) dropped, window \(link.client.recoveryState.window)")
    }
}
