/// When a connection that something is awaited on is to be doubted: the server, or the way to it, may be gone, and nobody will say so. Only the decision: it's told the time and
/// what's known of the connection, and says what's next, so it can be tested without a network, or waiting.
///
/// A server that thinks for long isn't gone: its system acknowledges what comes. So the silence alone says nothing. In doubt is a connection with something under way that
/// nobody has acknowledged for a whole interval, in which it was sent again. Once everything is acknowledged there's nothing to go by, and after a while something is sent for its
/// acknowledgement (a ping), where the protocol has such a thing.
package struct SilenceWatch {
    /// How long things may take, in nanoseconds.
    package struct Limits: Sendable {
        /// The least time without an acknowledgement that means something: servers wait with theirs, and radios sleep. (Three round trips and what they vary by, if that's longer.)
        package var shortestInterval: UInt64 = 500_000_000
        /// How long something may be awaited in silence before the server is asked for a sign; twice as long after each time, and ``maximumPingCount`` times at most: servers close
        /// connections that ask too often (gRPC's, after the third with nothing in between).
        package var pingDelay: UInt64 = 5_000_000_000
        /// How long a connection is in doubt before it's over, with everything that couldn't go elsewhere.
        package var longestDoubt: UInt64 = 15_000_000_000
        /// The pause after another connection couldn't be made either: twice as long after each, up to the second.
        package var shortestPause: UInt64 = 500_000_000, longestPause: UInt64 = 8_000_000_000
        /// How long the making of another may take.
        package var longestConnecting: Duration = .seconds(10)
        /// How a connection is, by its descriptor, for a test that has no network to lose; `nil` from it for what the system and QUIC say.
        package var pathLookup: (@Sendable (Int32) -> Path?)?

        package init() {}
    }

    package enum Step: Equatable {
        /// Find out how the connection is, and tell: ``didLook(at:_:isDone:)``.
        case look
        /// Ask the server for a sign, and tell: ``didPing(at:)``.
        case ping
        /// Nothing before then, unless something comes. (`.max`: only what's sent next can tell.)
        case wait(until: UInt64)
        /// It's been in doubt for too long.
        case giveUp
    }

    /// What's known of a connection's way to its server.
    package enum Path: Equatable, Sendable {
        /// Everything that was sent has arrived.
        case acknowledged
        /// Something hasn't. Over TCP: how many bytes have, and how many segments were sent again, ever; and how long the way is, with four times what it varies by.
        case underWay(acknowledged: Int, repeats: UInt64, roundTrip: UInt64)
        /// Something hasn't, over QUIC: so many times in a row its time was up.
        case unanswered(count: Int, roundTrip: UInt64)
    }

    static let maximumPingCount = 3
    /// By when the system has sent something again for the first time, or once the round trip's time is up, if that's longer: 200 to 230 ms, seen on macOS 27.
    private static let longestFirstRepeat: UInt64 = 300_000_000
    /// Times its time must be up in a row over QUIC, which starts over with each acknowledgement.
    private static let suspiciousCount = 2

    private let limits: Limits
    /// Whether pinging is of use.
    private let canPing: Bool
    /// The last sign that the server is there: something came, or was acknowledged. Or since when something is awaited.
    private var lastSign: UInt64
    /// When something last came, or was asked for, how often it was, and whether what comes next is the answer to that.
    private var lastWord: UInt64, pingCount = 0, isPinged = false
    /// When the last look was, and the next is.
    private var nextLook: UInt64
    /// Over TCP: how many bytes had arrived when that was last known, and how many segments will have been sent again, ever, once it's twice since then.
    private var acknowledged = -1, suspiciousRepeats: UInt64?
    /// Since when it's in doubt.
    private var doubtedSince: UInt64?

    package var isInDoubt: Bool { doubtedSince != nil }

    /// - Parameter canPing: Whether the server can be asked for a sign: not over HTTP/1.1.
    package init(_ limits: Limits, canPing: Bool, at time: UInt64) {
        (self.limits, self.canPing) = (limits, canPing)
        (lastSign, lastWord, nextLook) = (time, time, time &+ limits.shortestInterval)
    }

    package func next(at time: UInt64) -> Step {
        if let doubtedSince {
            let end = doubtedSince &+ limits.longestDoubt
            if time >= end { return .giveUp }
            return time >= nextLook ? .look : .wait(until: min(nextLook, end))
        }
        if time >= nextLook { return .look }
        guard canPing, pingCount < Self.maximumPingCount else { return .wait(until: nextLook) }
        let pingTime = lastWord &+ limits.pingDelay &<< UInt64(pingCount)
        return time >= pingTime ? .ping : .wait(until: min(nextLook, pingTime))
    }

    /// Something came from the server, which is there then.
    package mutating func didHear(at time: UInt64) {
        if !isPinged { pingCount = 0 }
        isPinged = false
        (lastSign, lastWord, nextLook) = (time, time, time &+ limits.shortestInterval)
        (suspiciousRepeats, doubtedSince) = (nil, nil)
    }

    /// A request goes out, on a connection that may have others.
    package mutating func didSend(at time: UInt64) {
        // (Those before it may have been acknowledged: then nothing has been silent for longer than this.)
        guard doubtedSince == nil, nextLook > time &+ limits.shortestInterval else { return }
        lastSign = time
        suspiciousRepeats = nil
        nextLook = time &+ limits.shortestInterval
    }

    package mutating func didPing(at time: UInt64) {
        lastWord = time
        pingCount &+= 1
        isPinged = true
        didSend(at: time)
    }

    /// - Parameter isDone: Whether nothing more is sent before something comes: then there's no reason to look again.
    /// - Returns: Whether that changed what's thought of it.
    package mutating func didLook(at time: UInt64, _ path: Path, isDone: Bool) -> Bool {
        let wasInDoubt = isInDoubt
        switch path {
        case .acknowledged:
            hadSign(at: time)
            // (A body that waits for its turn, or its source, may go on at any time.)
            nextLook = isDone ? .max : time &+ limits.shortestInterval
        case let .underWay(acknowledged, repeats, roundTrip):
            if acknowledged != self.acknowledged {
                // (The first look at all has nothing to compare with.)
                self.acknowledged = acknowledged
                hadSign(at: time)
                suspiciousRepeats = repeats &+ 2
                nextLook = time &+ interval(roundTrip)
            } else {
                // (Nobody asked for the count when it fell silent. By now the first may have been sent again: at the latest then is the next one the second.)
                if suspiciousRepeats == nil { suspiciousRepeats = repeats &+ (time &- lastSign >= max(roundTrip, Self.longestFirstRepeat) ? 1 : 2) }
                judge(at: time, roundTrip, isRepeated: repeats >= suspiciousRepeats!)
            }
        case let .unanswered(count, roundTrip): judge(at: time, roundTrip, isRepeated: count >= Self.suspiciousCount)
        }
        return isInDoubt != wasInDoubt
    }

    /// What had arrived before the request that's sent now: more than that is a sign.
    package mutating func willSend(acknowledged: Int) { self.acknowledged = acknowledged }

    private func interval(_ roundTrip: UInt64) -> UInt64 { max(limits.shortestInterval, 3 &* min(roundTrip, 1 << 40)) }

    private mutating func hadSign(at time: UInt64) {
        lastSign = time
        (suspiciousRepeats, doubtedSince) = (nil, nil)
    }

    private mutating func judge(at time: UInt64, _ roundTrip: UInt64, isRepeated: Bool) {
        let end = lastSign &+ interval(roundTrip), pause = limits.shortestInterval / 4
        if time >= end, isRepeated, doubtedSince == nil { doubtedSince = time }
        nextLook = isInDoubt ? time &+ limits.shortestInterval : max(end, time &+ pause)
    }
}
