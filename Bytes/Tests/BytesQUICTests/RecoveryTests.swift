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

    /// With much to send, a full window is filled again an eighth at a time, not by each acknowledgement; with little to send, or little on its way, at once.
    @Test func hold() {
        var recovery = Recovery(datagramByteCount: 1200)
        recovery.didAcknowledge(byteCount: 0, sentAt: 10, now: 20)
        let window = recovery.window, burst = min(8 * 1200, window / 8)
        recovery.bytesInFlight = window - 1199
        recovery.updateHold(waiting: 1_000_000)
        #expect(recovery.isHolding)
        recovery.bytesInFlight = window - burst + 1
        recovery.updateHold(waiting: 1_000_000)
        #expect(recovery.isHolding)
        var small = recovery
        small.updateHold(waiting: burst - 1)
        #expect(!small.isHolding)
        recovery.bytesInFlight = window - burst
        recovery.updateHold(waiting: 1_000_000)
        #expect(!recovery.isHolding)
        // Once it goes on, it does until the window is full.
        recovery.bytesInFlight = window - 1200
        recovery.updateHold(waiting: 1_000_000)
        #expect(!recovery.isHolding)
    }

    @Test func window() {
        var recovery = Recovery(datagramByteCount: 1200)
        #expect(recovery.window == 12000)
        recovery.bytesInFlight = 12000
        #expect(!recovery.hasRoom)
        // Slow start doubles it, unless the sender had nothing to fill it with.
        recovery.didAcknowledge(byteCount: 1200, sentAt: 10, now: 20)
        #expect(recovery.window == 12000)
        recovery.isApplicationLimited = false
        for _ in 0..<5 {
            recovery.didAcknowledge(byteCount: 1200, sentAt: 10, now: 20)
        }
        #expect(recovery.window == 18000)
        // Cut to seven tenths once for all that was sent before.
        recovery.didLose(byteCount: 1200)
        recovery.reduceWindow(lossSentAt: 20, now: 100)
        recovery.reduceWindow(lossSentAt: 90, now: 110)
        #expect(recovery.window == 12600 && recovery.slowStartThreshold == 12600)
        recovery.didAcknowledge(byteCount: 1200, sentAt: 95, now: 120)
        #expect(recovery.window == 12600)
        recovery.reduceWindow(lossSentAt: 300, now: 400)
        recovery.collapseWindow()
        #expect(recovery.window == 2400)
    }

    /// CUBIC (RFC 9438): back to where the loss was, slower as it gets there, and faster again past it.
    @Test func curve() {
        var window = CongestionWindow(datagramByteCount: 1200)
        window.didAcknowledge(1_200_000 - window.byteCount, sentAt: 1, now: 1, roundTrip: 1, isLimited: true)
        #expect(window.byteCount == 1_200_000)
        window.reduce()
        #expect(window.byteCount == 840_000)
        // 300 datagrams to climb: (300 / 0.4)^(1/3) = 9.09 seconds.
        var now: UInt64 = 1_000_000_000, sizes: [Int] = [], pause: UInt64 = 0
        for second in 0..<16 {
            // Two seconds with nothing to send aren't the curve's.
            if second == 5 {
                window.didAcknowledge(1200, sentAt: now, now: now, roundTrip: 100_000_000, isLimited: false)
                pause = 2_000_000_000
                now += pause
            }
            for _ in 0..<10 {
                window.didAcknowledge(window.byteCount, sentAt: now, now: now, roundTrip: 100_000_000, isLimited: true)
                now += 100_000_000
            }
            sizes.append(window.byteCount)
        }
        #expect((930_000...960_000).contains(sizes[0]) && (1_190_000...1_200_000).contains(sizes[7]))
        #expect((1_200_000...1_201_000).contains(sizes[9]) && sizes[15] > 1_300_000)
        #expect(zip(sizes, sizes.dropFirst()).allSatisfy { $0 <= $1 })
        // Lost again before it's back: the next plateau is lower.
        window.reduce()
        let floor = window.byteCount
        window.didAcknowledge(1200, sentAt: now, now: now, roundTrip: 100_000_000, isLimited: true)
        window.reduce()
        #expect(window.byteCount < floor * 71 / 100)
        // With a short round trip it grows as NewReno would, half a datagram a round trip: CUBIC's own second is hardly the start of its curve.
        var near = CongestionWindow(datagramByteCount: 1200)
        near.reduce()
        let start = near.byteCount
        for round in 0..<100 {
            near.didAcknowledge(near.byteCount, sentAt: 1, now: UInt64(round) * 1_000_000, roundTrip: 1_000_000, isLimited: true)
        }
        #expect((start + 50 * 1200...start + 110 * 1200).contains(near.byteCount))
    }

    /// HyStart++ (RFC 9406): longer round trips end slow start without a loss.
    @Test(arguments: [true, false]) func slowStartEnds(isQueue: Bool) {
        var window = CongestionWindow(datagramByteCount: 1200), now: UInt64 = 1_000_000_000
        // The queue grows for good, or one round is slow.
        for round in 0..<16 {
            let roundTrip: UInt64 = 40_000_000 + (isQueue ? UInt64(max(0, round - 5)) * 6_000_000 : round == 5 ? 10_000_000 : 0)
            for _ in 0..<10 {
                window.addSample(roundTrip, now: now)
                window.didAcknowledge(1200, sentAt: now - 1, now: now, roundTrip: roundTrip, isLimited: true)
            }
            now += roundTrip
        }
        #expect(window.isInSlowStart != isQueue)
    }

    /// No more than a few datagrams at once, and a window in a round trip.
    @Test func pace() {
        var window = CongestionWindow(datagramByteCount: 1200), pacer = Pacer(), now: UInt64 = 1_000_000_000
        window.didAcknowledge(1_188_000, sentAt: 1, now: 1, roundTrip: 1, isLimited: true)
        window.reduce() // 840 KB, 1.25 of it in 100 ms: 10.5 KB a millisecond.
        var sent = 0, largest = 0
        let start = now
        while now < start + 100_000_000 {
            pacer.update(window, roundTrip: 100_000_000, now: now)
            var burst = 0
            while pacer.allows {
                pacer.didSend(1200)
                burst += 1200
            }
            (sent, largest) = (sent + burst, max(largest, burst))
            #expect(pacer.nextTime > now && pacer.nextTime < now + 1_000_000)
            now = max(now + 1_000_000, pacer.nextTime)
        }
        #expect((1_040_000...1_090_000).contains(sent) && largest <= 24000)
        // Half a millisecond's worth goes together: 5 KB, not a timer for each.
        // (A sender that's asked again before that waits on.)
        pacer.update(window, roundTrip: 100_000_000, now: now)
        while pacer.allows { pacer.didSend(1200) }
        let next = pacer.nextTime
        #expect(next > now + 400_000)
        pacer.update(window, roundTrip: 100_000_000, now: next - 100_000)
        #expect(!pacer.allows && pacer.nextTime >= next - 1)
        pacer.update(window, roundTrip: 100_000_000, now: next + 1)
        #expect(pacer.allows)
        now = next
        // A short way isn't paced.
        pacer.update(window, roundTrip: 500_000, now: now)
        #expect(pacer.allows && pacer.nextTime == 0)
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

    /// The timeouts of the ClientHello say nothing about the Handshake packets, which start without its backoff: RFC 9002, 6.2.2 and A.11.
    @Test func backoffEndsWithTheInitialKeys() {
        let link = QUICTestLink(), start = link.now
        var most = 0
        link.delay = { [unowned link] _, _, _ in
            most = max(most, link.client.recoveryState.timeoutCount)
            return link.now < start + 3_000_000_000 ? nil : 0
        }
        // (With its Finished, which the server hasn't yet: only the keys' end can have reset it.)
        link.run { $0.events.contains(.established) }
        #expect(most >= 2)
        #expect(link.client.recoveryState.timeoutCount == 0)
    }

    @Test func backoffEndsWithTheHandshakeKeys() {
        let link = QUICTestLink()
        link.run { $0.events.contains(.established) }
        link.network.loss = 1000
        link.flying.removeAll()
        link.run { $0.client.recoveryState.timeoutCount >= 2 }
        #expect(link.client.recoveryState.timeoutCount >= 2)
        // HANDSHAKE_DONE alone, without an acknowledgement.
        link.deliver(link.server.packet([0x1E], level: 2))
        #expect(link.client.recoveryState.timeoutCount == 0)
    }
}
