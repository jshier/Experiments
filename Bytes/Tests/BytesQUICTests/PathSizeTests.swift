import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// Finding the largest datagram a path carries, and losing it again.
struct PathSizeTests {
    /// A connected link whose client may send datagrams up to `maximum`, and whose path carries them up to `limit`.
    private func link(maximum: Int, limit: Int, _ options: QUICTestServer.Options = QUICTestServer.Options()) -> QUICTestLink {
        var configuration = QUICConfiguration()
        configuration.maximumDatagramByteCount = maximum
        let link = QUICTestLink(options, configuration)
        link.network.maximumDatagram = limit
        #expect(link.connect())
        return link
    }

    /// Uploads `count` bytes; true if all arrived.
    private func upload(_ count: Int, _ link: QUICTestLink, during: (QUICTestLink) -> Void = { _ in }) -> Bool {
        let id = link.client.openStream()!, data = SampleBytes.random(count)
        var written = 0
        let isDone = link.run { link in
            during(link)
            if written < count {
                written += link.client.write(data.span.bytes.extracting(written...), to: id)
                if written == count { link.client.finish(id) }
            }
            return written == count && link.client.isDelivered(id)
        }
        return isDone && link.server.streams[id.rawValue]?.received == data && link.server.violations.isEmpty && link.client.error == nil
    }

    @Test(arguments: [
        (1452, 1200, 1200), (1452, 1349, 1200), (1452, 1350, 1350), (1452, 1451, 1350), (1452, 1452, 1452), (1452, .max, 1452),
        (1400, .max, 1400), (1400, 1390, 1350), (1200, .max, 1200), (9216, 1452, 1452), (9216, 3000, 1452), (9216, 4096, 4096),
        (9216, 9000, 8192), (9216, .max, 9216), (65527, .max, 65527), (65527, 20000, 16384),
    ] as [(Int, Int, Int)])
    func search(maximum: Int, limit: Int, expected: Int) {
        let link = link(maximum: maximum, limit: limit)
        #expect(upload(1 << 20, link))
        let (path, recovery) = (link.client.path, link.client.recoveryState)
        #expect(path.current == expected && link.largestSent <= maximum)
        // Lost probes aren't congestion.
        #expect(recovery.slowStartThreshold == .max && recovery.lostPacketCount == 0)
        #expect(recovery.datagramByteCount == expected)
    }

    @Test func serverSaysLess() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.maximumUDPPayloadSize = 1300 }
        let link = link(maximum: 9216, limit: .max, options)
        #expect(upload(500_000, link) && link.largestSent == 1300)
    }

    /// A request and its answer are never padded to look for more.
    @Test func smallRequestsSendNoProbe() {
        let link = link(maximum: 9216, limit: .max)
        #expect(upload(20_000, link) && link.largestSent == 1200)
        #expect(!link.client.path.isProbing)
    }

    /// The path gets smaller in the middle of an upload: the larger datagrams' contents go again in small ones.
    @Test(arguments: [(9216, 1300, 1200), (9216, 1452, 1452), (9216, 5000, 4096), (1452, 1200, 1200), (1452, 1400, 1350)])
    func pathShrinks(maximum: Int, limit: Int, expected: Int) {
        let link = link(maximum: maximum, limit: .max)
        var largest = 0, start: UInt64 = 0
        #expect(upload(5 << 19, link) { link in
            largest = max(largest, link.client.path.current)
            if start == 0, link.server.streams[0]?.received.count ?? 0 > 1 << 19 {
                link.network.maximumDatagram = limit
                start = link.now
            }
        })
        #expect(largest == maximum && link.client.path.current == expected, "\(largest), \(link.client.path)")
        #expect(link.now - start < 10_000_000_000, "\((link.now - start) / 1_000_000) ms")
    }

    /// Losses that take every size alike don't shrink the datagrams.
    @Test func ordinaryLoss() {
        let link = link(maximum: 1452, limit: .max)
        link.network.loss = 30
        #expect(upload(1 << 20, link))
        #expect(link.client.path.current == 1452 && link.client.recoveryState.lostPacketCount > 5)
    }
}
