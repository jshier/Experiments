/// What a receiver knows of a stream's datagrams, by iperf3's rules (`iperf_udp_recv`).
///
/// They're numbered from 1. A number past the next is a gap, which counts as lost; one before it came out of order, and takes back a loss. Jitter is
/// RFC 1889's: how much the time from sending to arriving changes, smoothed over 16.
package struct DatagramStatistics: Equatable, Sendable {
    /// The highest number seen.
    package var packetCount = 0
    package var errorCount = 0
    package var outOfOrderCount = 0
    /// In seconds.
    package var jitter = 0.0
    private var lastTransit: Int64 = 0
    private var hasTransit = false

    package init() {}

    /// Counts a datagram.
    ///
    /// - Parameters:
    ///   - number: Its number.
    ///   - sent: When it was sent, in nanoseconds on the sender's clock.
    ///   - arrived: When it came, in nanoseconds on this machine's.
    @inline(__always)
    package mutating func count(_ number: Int, sent: UInt64, arrived: UInt64) {
        if number > packetCount {
            errorCount &+= number &- 1 &- packetCount
            packetCount = number
        } else {
            outOfOrderCount &+= 1
            if errorCount > 0 { errorCount &-= 1 }
        }
        // (The clocks needn't agree: only the difference between two such times is used.)
        let transit = Int64(bitPattern: arrived &- sent)
        let change = hasTransit ? (transit &- lastTransit).magnitude : 0
        hasTransit = true
        lastTransit = transit
        jitter += (Double(change) * 1e-9 - jitter) / 16
    }

    /// The omitted part is over: jitter starts again; the counts go on, and are subtracted by whoever reports them.
    package mutating func restartJitter() {
        jitter = 0
        hasTransit = false
    }
}

/// A datagram's first bytes: when it was sent, and its number. The rest is payload.
package enum DatagramHeader {
    /// The most a header takes: 4 + 4 + 8.
    package static let largestByteCount = 16

    @inline(__always)
    package static func write(_ number: Int, sent: UInt64, uses64Bits: Bool, to room: inout MutableRawSpan) {
        let (seconds, rest) = sent.quotientAndRemainder(dividingBy: 1_000_000_000)
        room.storeBytes(of: UInt32(truncatingIfNeeded: seconds).bigEndian, toByteOffset: 0, as: UInt32.self)
        room.storeBytes(of: UInt32(truncatingIfNeeded: rest / 1000).bigEndian, toByteOffset: 4, as: UInt32.self)
        if uses64Bits {
            room.storeBytes(of: UInt64(number).bigEndian, toByteOffset: 8, as: UInt64.self)
        } else {
            room.storeBytes(of: UInt32(truncatingIfNeeded: number).bigEndian, toByteOffset: 8, as: UInt32.self)
        }
    }

    /// Numbers past it are nobody's: no test gets there, and sums of them would overflow. (Results have the same limit.)
    package static let largestNumber = 1 << 54

    /// - Returns: `nil` for a datagram too short to have one, or with a number past ``largestNumber``.
    @inline(__always)
    package static func read(_ datagram: RawSpan, uses64Bits: Bool) -> (number: Int, sent: UInt64)? {
        guard datagram.byteCount >= (uses64Bits ? 16 : 12) else { return nil }
        func word(_ offset: Int) -> UInt64 {
            // Unsafe: a load at an offset. Safe: the header's bytes are there, as was just seen.
            unsafe UInt64(UInt32(bigEndian: datagram.unsafeLoadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        let number = uses64Bits ? Int((word(8) & 0x7FFF_FFFF) << 32 | word(12)) : Int(word(8))
        guard number <= largestNumber else { return nil }
        return (number, word(0) &* 1_000_000_000 &+ word(4) &* 1000)
    }
}
