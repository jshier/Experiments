import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// When acknowledgements go out, what counts as lost, and what the window does (RFC 9002).
struct RecoveryTests {
    private static let millisecond: UInt64 = 1_000_000

    @Test func roundTrips() {
        var recovery = Recovery(datagramByteCount: 1200)
        #expect(recovery.probeTimeout == 333 * Self.millisecond + 4 * 333 * Self.millisecond / 2)
        recovery.addSample(100 * Self.millisecond, acknowledgementDelay: 50 * Self.millisecond, now: 1)
        #expect(recovery.smoothed == 100 * Self.millisecond && recovery.variation == 50 * Self.millisecond)
        // The delay comes off, but not below the shortest seen.
        recovery.addSample(140 * Self.millisecond, acknowledgementDelay: 20 * Self.millisecond, now: 2)
        #expect(recovery.smoothed == 102_500_000 && recovery.variation == 42_500_000)
        recovery.addSample(110 * Self.millisecond, acknowledgementDelay: 20 * Self.millisecond, now: 3)
        #expect(recovery.latest == 110 * Self.millisecond && recovery.minimum == 100 * Self.millisecond)
        #expect(recovery.smoothed == (7 * 102_500_000 + 110 * Self.millisecond) / 8)
    }

    @Test func window() {
        var recovery = Recovery(datagramByteCount: 1200)
        #expect(recovery.window == 12000)
        recovery.bytesInFlight = 12000
        #expect(!recovery.hasRoom)
        // Slow start doubles it, unless the sender had nothing to fill it with.
        recovery.didAcknowledge(byteCount: 1200, sentAt: 10)
        #expect(recovery.window == 12000)
        recovery.isApplicationLimited = false
        for _ in 0..<5 {
            recovery.didAcknowledge(byteCount: 1200, sentAt: 10)
        }
        #expect(recovery.window == 18000)
        // Halved once for all that was sent before.
        recovery.didLose(byteCount: 1200)
        recovery.reduceWindow(lossSentAt: 20, now: 100)
        recovery.reduceWindow(lossSentAt: 90, now: 110)
        #expect(recovery.window == 9000 && recovery.slowStartThreshold == 9000)
        recovery.didAcknowledge(byteCount: 1200, sentAt: 95)
        #expect(recovery.window == 9000)
        // A datagram a window, from then on.
        recovery.bytesInFlight = 9000
        for _ in 0..<7 {
            recovery.didAcknowledge(byteCount: 1200, sentAt: 200)
        }
        #expect((9900...10200).contains(recovery.window))
        recovery.reduceWindow(lossSentAt: 300, now: 400)
        recovery.collapseWindow()
        #expect(recovery.window == 2400)
    }

    /// One packet's acknowledgement waits, the second one's doesn't, nor a gap's.
    @Test func acknowledgementTiming() {
        let link = QUICTestLink()
        #expect(link.connect())
        link.client.ping()
        #expect(link.run { $0.isQuiet })
        _ = drain(link)
        let start = link.now
        link.deliver(link.server.packet([0x01], level: 2))
        #expect(drain(link) == 0)
        let deadline = link.client.nextTimeout
        #expect(deadline == start + 25 * Self.millisecond)
        link.now = start + 25 * Self.millisecond
        #expect(drain(link) == 1)
        for _ in 0..<2 {
            link.deliver(link.server.packet([0x01], level: 2))
        }
        #expect(drain(link) == 1)
        link.server.nextNumber += 1
        link.deliver(link.server.packet([0x01], level: 2))
        #expect(drain(link) == 1)
        // What wants no answer gets none.
        link.deliver(link.server.packet([0x02, 0, 0, 0, 0], level: 2))
        #expect(drain(link) == 0)
    }

    /// Everything the client has to send now, thrown away: how many datagrams.
    private func drain(_ link: QUICTestLink) -> Int {
        var buffer = [UInt8](repeating: 0, count: 1500), count = 0
        while buffer.withUnsafeMutableBytes({ bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            return link.client.nextDatagram(into: &span, now: link.now)
        }) > 0 {
            count += 1
        }
        return count
    }

    /// Nothing arrives for a while in the middle of an upload: probes find out when it does again, and all is delivered.
    @Test func outage() {
        let link = QUICTestLink()
        #expect(link.connect())
        let id = link.client.openStream()!, data = SampleBytes.random(300_000)
        let written = link.client.write(data.span.bytes, to: id)
        #expect(written == data.count)
        link.client.finish(id)
        link.run { $0.server.streams[0]?.received.count ?? 0 > 50_000 }
        link.network.loss = 1000
        let start = link.now
        link.run { $0.now > start + 8_000_000_000 }
        #expect(link.client.recoveryState.window == 2400 || link.client.recoveryState.timeoutCount >= 3)
        link.network.loss = 0
        #expect(link.run { $0.client.isDelivered(id) })
        #expect(link.server.streams[0]?.received == data)
    }
}
