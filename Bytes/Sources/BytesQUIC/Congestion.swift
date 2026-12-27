// The congestion window: CUBIC (RFC 9438) after a slow start that ends when round trips grow (HyStart++, RFC 9406). And the pace at which the
// window's datagrams leave (RFC 9002, 7.7). Times are nanoseconds.

package struct CongestionWindow: BitwiseCopyable, Sendable {
    /// What's left of the window after a loss.
    package static var decrease: Double { 0.7 }
    /// CUBIC's steepness, in datagrams a second cubed.
    static var steepness: Double { 0.4 }
    /// How fast a NewReno sender that's cut as little as this one would grow, in datagrams a round trip (RFC 9438, 4.3).
    static var friendliness: Double { 3 * (1 - decrease) / (1 + decrease) }

    /// The most a datagram of this connection has.
    package private(set) var datagramByteCount: Int
    package private(set) var byteCount: Int
    package private(set) var slowStartThreshold = Int.max

    // CUBIC, in bytes and seconds.
    /// The window before the last loss: where the curve is flat.
    private var plateau = 0.0
    /// The window before the last loss, whatever it means for the plateau.
    private var previous = 0.0
    /// When the curve began; nil until the first acknowledgement after a loss.
    private var start: UInt64?
    /// How long the curve takes to the plateau.
    private var climb = 0.0
    /// What NewReno's window would be.
    private var friendly = 0.0
    /// The part of a byte the window is owed.
    private var remainder = 0.0
    /// Since when there has been nothing to fill the window with.
    private var pause: UInt64?

    // HyStart++.
    private var slowStart = SlowStart()

    package init(datagramByteCount: Int) {
        self.datagramByteCount = datagramByteCount
        byteCount = min(10 * datagramByteCount, max(14720, 2 * datagramByteCount))
    }

    /// The size of the connection's datagrams changed. The window has room for two.
    package mutating func setDatagramByteCount(_ count: Int) {
        datagramByteCount = count
        byteCount = max(byteCount, 2 &* count)
    }

    package var isInSlowStart: Bool { byteCount < slowStartThreshold }

    /// A round trip was measured.
    package mutating func addSample(_ sample: UInt64, now: UInt64) {
        guard isInSlowStart, slowStartThreshold == .max else { return }
        slowStart.addSample(sample, now: now)
    }

    /// A packet arrived that was sent after the last loss.
    ///
    /// - Parameters:
    ///   - acknowledged: Its size.
    ///   - time: When it was sent.
    ///   - now: The time.
    ///   - roundTrip: The smoothed round trip.
    ///   - isLimited: Whether the window is what holds the sender back: otherwise it says nothing about the network that all of it arrived.
    package mutating func didAcknowledge(_ acknowledged: Int, sentAt time: UInt64, now: UInt64, roundTrip: UInt64, isLimited: Bool) {
        guard isLimited else {
            if pause == nil { pause = now }
            return
        }
        // Time without anything to send isn't the curve's (RFC 9438, 5.8).
        if let pause, let start { self.start = start &+ (now &- min(now, pause)) }
        pause = nil
        if isInSlowStart {
            guard slowStartThreshold == .max else {
                byteCount &+= acknowledged
                return
            }
            byteCount &+= acknowledged / slowStart.divisor
            if slowStart.didAcknowledge(sentAt: time, now: now) { slowStartThreshold = byteCount }
            return
        }
        grow(acknowledged, now: now, roundTrip: roundTrip)
    }

    private mutating func grow(_ acknowledged: Int, now: UInt64, roundTrip: UInt64) {
        let window = Double(byteCount), datagram = Double(datagramByteCount)
        if start == nil {
            start = now
            // (Slow start may have ended without a loss, or a window may have grown past the plateau.)
            plateau = max(plateau, window)
            previous = max(previous, window)
            climb = ((plateau - window) / datagram / Self.steepness).cubeRoot
            friendly = window
        }
        let elapsed = Double(now &- min(now, start ?? now) &+ roundTrip) / 1e9 - climb
        let curve = Self.steepness * elapsed * elapsed * elapsed * datagram + plateau
        // (As fast as slow start's half at most.)
        let target = min(max(curve, window), 1.5 * window)
        friendly += (friendly < previous ? Self.friendliness : 1) * datagram * Double(acknowledged) / window
        var growth = (target - window) * Double(acknowledged) / window + remainder
        if friendly > window + growth { growth = friendly - window }
        let whole = growth.rounded(.down)
        remainder = growth - whole
        byteCount &+= Int(whole)
    }

    /// Packets were lost: one reduction for each round trip's.
    package mutating func reduce() {
        let window = Double(byteCount)
        // One that didn't get back to its plateau leaves room for others (RFC 9438, 4.7).
        plateau = window < plateau ? window * (1 + Self.decrease) / 2 : window
        previous = window
        slowStartThreshold = max(Int(window * Self.decrease), 2 &* datagramByteCount)
        byteCount = slowStartThreshold
        (start, pause, remainder) = (nil, nil, 0)
    }

    /// Nothing got through for a long time (RFC 9002, 7.6).
    package mutating func collapse() {
        byteCount = 2 &* datagramByteCount
        (start, pause, remainder) = (nil, nil, 0)
    }
}

/// Slow start's end (RFC 9406): when a round's shortest round trip is clearly longer than the one's before, a queue has begun to form. The window then
/// grows a quarter as fast for five rounds, to see whether it was that.
struct SlowStart: BitwiseCopyable {
    private static var sampleCount: Int { 8 }
    private static var roundCount: Int { 5 }

    /// How many bytes arriving make the window one larger.
    private(set) var divisor = 1
    /// Packets sent from then on are the next round's.
    private var roundStart: UInt64 = 0
    private var samples = 0
    private var shortest = UInt64.max, previousShortest = UInt64.max
    /// The shortest round trip of the round that ended the fast growth.
    private var baseline = UInt64.max
    private var cautiousRounds = 0

    mutating func addSample(_ sample: UInt64, now _: UInt64) {
        shortest = min(shortest, sample)
        samples &+= 1
        guard samples >= Self.sampleCount else { return }
        if divisor == 1 {
            guard previousShortest != .max else { return }
            if shortest >= previousShortest &+ min(max(previousShortest / 8, 4_000_000), 16_000_000) {
                (divisor, baseline, cautiousRounds) = (4, shortest, 0)
            }
        } else if shortest < baseline {
            // It was only a hiccup.
            (divisor, baseline) = (1, .max)
        }
    }

    /// - Returns: Whether slow start is over.
    mutating func didAcknowledge(sentAt time: UInt64, now: UInt64) -> Bool {
        guard time >= roundStart else { return false }
        // The first packet of a new round arrived.
        (previousShortest, shortest, samples, roundStart) = (shortest, .max, 0, now)
        guard divisor > 1 else { return false }
        cautiousRounds &+= 1
        return cautiousRounds >= Self.roundCount
    }
}

/// How fast datagrams leave: a window's worth over a round trip, and a quarter more (twice, in slow start), rather than all of it at once, which the
/// next router's queue may not hold.
package struct Pacer: BitwiseCopyable, Sendable {
    /// Paths shorter than this aren't paced: a clock doesn't tick that fast.
    static var shortestRoundTrip: UInt64 { 2_000_000 }
    /// Time's worth of datagrams that may leave together.
    static var burstTime: Double { 2_000_000 }

    /// Bytes that may leave now; below 0 after a datagram larger than what was left.
    private var allowance = 0.0
    private var last: UInt64 = 0
    /// Bytes a nanosecond; 0 for no limit.
    private var rate = 0.0
    private var burst = 0.0
    /// Whether what was allowed is used up, and there isn't yet as much again as is worth waking up for.
    private var isResting = false
    /// That's this time's worth: waking up for each datagram would be a timer and a system call for each. (On a slow path it's less than one, which goes when it may.)
    private static var restingTime: Double { 500_000 }
    private var worthwhile: Double { min(burst / 2, rate * Self.restingTime) }

    package init() {}

    /// Sets the pace, and adds what the time since the last call allows.
    package mutating func update(_ window: CongestionWindow, roundTrip: UInt64?, now: UInt64) {
        guard let roundTrip, roundTrip >= Self.shortestRoundTrip else {
            rate = 0
            isResting = false
            return
        }
        let isFirst = rate == 0
        rate = Double(window.byteCount) * (window.isInSlowStart ? 2 : 1.25) / Double(roundTrip)
        burst = max(Double(10 &* window.datagramByteCount), rate * Self.burstTime)
        allowance = isFirst ? burst : min(burst, allowance + rate * Double(now &- min(now, last)))
        last = max(last, now)
        if allowance > 0, allowance >= worthwhile { isResting = false }
    }

    package mutating func didSend(_ byteCount: Int) {
        allowance -= Double(byteCount)
        if allowance <= 0, rate > 0 { isResting = true }
    }

    package var allows: Bool { rate == 0 || !isResting }

    /// When the next datagram may leave, if none may now.
    package var nextTime: UInt64 { allows ? 0 : last &+ UInt64(max(0, worthwhile - allowance) / rate) &+ 1 }
}

private extension Double {
    /// Of a number that isn't negative. (Without the C library: BytesQUIC has no other use for it.)
    var cubeRoot: Double {
        guard self > 0 else { return 0 }
        // A third of the exponent is within a factor of two of it; Newton's method doubles the digits from there.
        var root = Double(sign: .plus, exponent: exponent / 3, significand: 1)
        for _ in 0..<8 {
            root = (2 * root + self / (root * root)) / 3
        }
        return root
    }
}
