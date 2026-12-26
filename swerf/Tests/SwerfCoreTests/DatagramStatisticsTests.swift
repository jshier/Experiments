import Bytes
import BytesTestSupport
import SwerfCore
import Testing

/// Loss, order, and jitter, against iperf3's arithmetic.
struct DatagramStatisticsTests {
    /// `iperf_udp_recv`'s, line by line, with its types: times in seconds and microseconds, differences in floating point.
    private struct Reference {
        var packetCount: UInt64 = 0, errorCount: UInt64 = 0, outOfOrderCount: UInt64 = 0
        var jitter = 0.0
        private var previousTransit = 0.0, isFirst = true

        mutating func count(_ number: UInt64, sent: UInt64, arrived: UInt64) {
            if number >= packetCount + 1 {
                if number > packetCount + 1 { errorCount += (number - 1) - packetCount }
                packetCount = number
            } else {
                outOfOrderCount += 1
                if errorCount > 0 { errorCount -= 1 }
            }
            let transit = Double(arrived / 1_000_000_000) - Double(sent / 1_000_000_000) + Double(Int64(arrived / 1000 % 1_000_000) - Int64(sent / 1000 % 1_000_000)) / 1_000_000
            if isFirst { previousTransit = transit }
            isFirst = false
            let change = abs(transit - previousTransit)
            previousTransit = transit
            jitter += (change - jitter) / 16
        }
    }

    @Test func `gaps are losses until what's missing comes`() {
        var statistics = DatagramStatistics()
        for number in [1, 2, 5, 3, 6] { statistics.count(number, sent: 0, arrived: 0) }
        #expect(statistics.packetCount == 6)
        #expect(statistics.errorCount == 1)
        #expect(statistics.outOfOrderCount == 1)
    }

    /// Lost, overtaken, and doubled datagrams at random, through the header and back.
    @Test(arguments: [false, true], 0..<20 as Range<UInt64>) func `as iperf3 counts`(uses64Bits: Bool, seed: UInt64) throws {
        var random = SplitMix64(seed: seed), numbers: [Int] = []
        let first = uses64Bits && seed % 2 == 1 ? 1 << 33 : 1
        for number in first..<(first + 2000) {
            switch UInt8.random(in: 0..<100, using: &random) {
            case 0..<10: break
            case 10..<15: numbers += [number, number]
            default: numbers.append(number)
            }
        }
        for _ in 0..<200 {
            let index = Int.random(in: 0..<(numbers.count - 8), using: &random)
            numbers.swapAt(index, index + Int.random(in: 1..<8, using: &random))
        }
        var own = DatagramStatistics(), reference = Reference(), time: UInt64 = 5_000_000_000
        for number in numbers {
            // (Whole microseconds, which is all a header has.)
            time += UInt64.random(in: 1..<2000, using: &random) * 1000
            var room = [UInt8](repeating: 0, count: DatagramHeader.largestByteCount)
            DatagramHeader.write(number, sent: time, uses64Bits: uses64Bits, to: &room)
            let header = try #require(DatagramHeader.read(room, uses64Bits: uses64Bits))
            #expect(header.number == number && header.sent == time)
            let arrived = time + UInt64.random(in: 20..<5000, using: &random) * 1000
            own.count(header.number, sent: header.sent, arrived: arrived)
            reference.count(UInt64(number), sent: time, arrived: arrived)
        }
        #expect(UInt64(own.packetCount) == reference.packetCount)
        #expect(UInt64(own.errorCount) == reference.errorCount && own.errorCount > 0)
        #expect(UInt64(own.outOfOrderCount) == reference.outOfOrderCount && own.outOfOrderCount > 0)
        #expect(abs(own.jitter - reference.jitter) < 1e-9 && own.jitter > 0)
    }

    /// The sender's clock can be ahead: only changes count.
    @Test func `clocks needn't agree`() {
        var own = DatagramStatistics(), other = DatagramStatistics()
        for number in 1...50 {
            let sent = UInt64(number) * 1_000_000, delay = UInt64(number % 3) * 10000
            own.count(number, sent: sent, arrived: sent + delay)
            other.count(number, sent: sent + 9_000_000_000, arrived: sent + delay)
        }
        #expect(own.jitter == other.jitter && own.jitter > 0)
    }

    @Test func `jitter starts again, and counts don't`() {
        var statistics = DatagramStatistics()
        for (number, arrived) in [(1, 0), (3, 900_000), (4, 5_000_000)] as [(Int, UInt64)] { statistics.count(number, sent: 0, arrived: arrived) }
        #expect(statistics.jitter > 0)
        statistics.restartJitter()
        #expect(statistics.jitter == 0 && statistics.packetCount == 4 && statistics.errorCount == 1)
        statistics.count(5, sent: 0, arrived: 70_000_000)
        #expect(statistics.jitter == 0)
    }

    /// Numbers of 32 bits begin again after 2^32; too short a datagram has none.
    @Test func headers() {
        var room = [UInt8](repeating: 0xFF, count: 16)
        DatagramHeader.write(1 << 32 + 7, sent: 3_000_002_000, uses64Bits: false, to: &room)
        #expect(room == [0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0, 7, 0xFF, 0xFF, 0xFF, 0xFF])
        #expect(DatagramHeader.read(room, uses64Bits: false)?.number == 7)
        for (count, uses64Bits) in [(0, false), (11, false), (15, true)] {
            #expect(DatagramHeader.read([UInt8](repeating: 1, count: count), uses64Bits: uses64Bits) == nil)
        }
        // A number that no test gets to isn't one: the numbers of 256 streams can be added up.
        #expect(DatagramHeader.read([UInt8](repeating: 0xFF, count: 16), uses64Bits: true) == nil)
        for (number, isRead) in [(0, true), (1 << 54, true), (1 << 54 + 1, false), (.max, false)] {
            DatagramHeader.write(number, sent: 0, uses64Bits: true, to: &room)
            #expect(DatagramHeader.read(room, uses64Bits: true)?.number == (isRead ? number : nil))
        }
        #expect(!DatagramHeader.largestNumber.multipliedReportingOverflow(by: 2 * TestSettings.Limits.streamCount).overflow)
    }
}
