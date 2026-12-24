import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// Streams whose data comes in every order, and what follows a sender's rate.
struct ArrivalTests {
    /// One stream's data in packets of random sizes, frames after the data, others before it, the
    /// packet twice, one changed on its way, one that skips ahead, and other streams' data. It's read in pieces, so that the ring keeps some, and wraps.
    @Test(arguments: 1...6 as ClosedRange<UInt64>) func mixture(seed: UInt64) {
        let link = QUICTestLink()
        #expect(link.connect())
        let id = link.client.openStream()!, other = link.client.openStream()!
        var random = SplitMix64(seed: seed)
        let data = SampleBytes.random(400_000, seed: seed), otherData = SampleBytes.random(60_000, seed: seed + 100)
        var sent = 0, otherSent = 0, received: [UInt8] = [], otherReceived: [UInt8] = []
        func read(_ id: QUICStreamID, _ output: inout [UInt8], atMost limit: Int) {
            var left = limit
            while left > 0 {
                let count = link.client.read(from: id) { bytes in
                    let count = min(left, bytes.byteCount)
                    output.append(copying: bytes.extracting(first: count))
                    return count
                }
                guard count > 0 else { return }
                left -= count
            }
        }
        while sent < data.count {
            let count = min(data.count - sent, 1 + Int(random.next() % 1300))
            let frame = QUICTestServer.stream(id.rawValue, data[sent..<sent + count], at: UInt64(sent), isFinal: sent + count == data.count)
            switch random.next() % 12 {
            case 0: link.deliver(link.server.packet(frame + [0x01, 0, 0, 0], level: 2))
            case 1: link.deliver(link.server.packet([0, 0, 0x01] + frame, level: 2))
            case 2:
                let packet = link.server.packet(frame, level: 2)
                link.deliver(packet)
                link.deliver(packet)
            case 3:
                var packet = link.server.packet(frame, level: 2)
                packet[packet.count - 1 - Int(random.next() % 16)] ^= 0x10
                link.deliver(packet)
                link.deliver(link.server.packet(frame, level: 2))
            case 4 where count > 700:
                // Its second half first.
                link.deliver(link.server.packet(QUICTestServer.stream(id.rawValue, data[sent + 600..<sent + count], at: UInt64(sent + 600)), level: 2))
                link.deliver(link.server.packet(frame, level: 2))
            case 5 where otherSent < otherData.count:
                let part = min(otherData.count - otherSent, 900)
                let piece = QUICTestServer.stream(other.rawValue, otherData[otherSent..<otherSent + part], at: UInt64(otherSent))
                link.deliver(link.server.packet(piece, level: 2))
                otherSent += part
                link.deliver(link.server.packet(frame, level: 2))
            default: link.deliver(link.server.packet(frame, level: 2))
            }
            sent += count
            if random.next() % 3 == 0 { read(id, &received, atMost: Int(random.next() % 20000)) }
            if random.next() % 5 == 0 { read(other, &otherReceived, atMost: .max) }
        }
        read(id, &received, atMost: .max)
        read(other, &otherReceived, atMost: .max)
        #expect(link.client.error == nil)
        #expect(received == data)
        #expect(otherReceived == Array(otherData[..<otherSent]))
    }

    /// How many packets one acknowledgement is for follows the sender's rate.
    @Test func acknowledgementFrequency() {
        var frequency = AcknowledgementFrequency(), now: UInt64 = 1_000_000_000
        func receive(_ count: Int, over time: UInt64) {
            for _ in 0..<count {
                now += time / UInt64(count)
                frequency.didReceive(byteCount: 1200, now: now, roundTrip: 10_000_000)
            }
        }
        #expect(frequency.threshold == 2 && frequency.burstByteCount == 0)
        receive(410, over: 41_000_000)
        #expect((10...13).contains(frequency.threshold) && frequency.burstByteCount == 1200 * frequency.threshold)
        receive(8200, over: 41_000_000)
        #expect(frequency.threshold == 64)
        // A slow sender, and one that paused, are answered as RFC 9000 recommends.
        receive(20, over: 41_000_000)
        #expect(frequency.threshold == 2 && frequency.burstByteCount == 0)
        receive(8200, over: 41_000_000)
        receive(1, over: 100_000_000)
        #expect(frequency.threshold == 2)
    }
}
