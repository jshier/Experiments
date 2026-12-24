// A server that acknowledges packets it hasn't received (RFC 9000, 21.4) makes a client send faster than the network allows. To
// catch it, a 1-RTT number is left out now and then: whoever acknowledges that one is lying.

/// Which packet number is left out next, and which was last.
///
/// One is remembered. The next isn't left out before something above the last was acknowledged, so a server that acknowledges
/// everything it's sent, received or not, has met it.
struct NumberSkips: Sendable {
    /// The number last left out; `.max` for none.
    private(set) var skipped = UInt64.max
    /// The number from which on the next is due.
    private(set) var due: UInt64
    /// How many were left out.
    private(set) var count = 0
    /// The least distance to the next: a quarter of the range it's chosen from.
    private var period: UInt64 = 64
    /// Of a generator (SplitMix64's) that only has to be more trouble to predict than an honest acknowledgement.
    private var state: UInt64

    /// Rare enough in a long transfer to cost nothing: every 32,768 packets at the most, 163,840 at the least.
    private static let longestPeriod: UInt64 = 1 << 15

    init(seed: UInt64) {
        state = seed
        due = 0
        due = distance()
    }

    /// Whether `number`, which comes next, is to be left out.
    @inline(__always)
    func isDue(_ number: UInt64) -> Bool { number >= due }

    /// Leaves `number` out, unless the last one hasn't been put to the test yet.
    ///
    /// - Parameters:
    ///   - number: The next packet's.
    ///   - acknowledged: The largest number acknowledged.
    /// - Returns: The number to use in its place.
    mutating func skip(_ number: UInt64, acknowledged: UInt64?) -> UInt64 {
        guard skipped == .max || acknowledged ?? 0 > skipped else { return number }
        skipped = number
        count &+= 1
        period = min(period &* 2, Self.longestPeriod)
        due = number &+ 1 &+ distance()
        return number &+ 1
    }

    /// `period` to five times that.
    private mutating func distance() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var bits = state
        bits = (bits ^ (bits &>> 30)) &* 0xBF58_476D_1CE4_E5B9
        bits = (bits ^ (bits &>> 27)) &* 0x94D0_49BB_1331_11EB
        return period &+ (bits ^ (bits &>> 31)) % (4 &* period)
    }
}
