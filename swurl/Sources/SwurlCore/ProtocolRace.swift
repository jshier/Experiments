/// What `--http3` does when: QUIC and TCP to the same server, whichever works. Only the decisions: it's told the time and what happened, and
/// says what's next, so it can be tested without a network.
///
/// QUIC starts, and TCP a while after it, or as soon as QUIC has failed everywhere. TCP that connects wins if no server has answered over QUIC. One that has
/// isn't believed at once: anybody on the way can write a first packet, and what comes after it may be lost. So TCP's connection is
/// kept until QUIC's handshake is over (which the caller sees), and used if QUIC fails or takes too long over it.
///
/// An attempt on a socket that an earlier connection had may stay without an answer though the server is there: whoever is on the way, or the server, may take it for the old
/// connection's. So after a short silence, or an error, the same address is tried on a new socket, beside it, and TCP's while begins only then.
package struct ProtocolRace {
    package enum Step: Equatable {
        /// Try QUIC with the next address.
        case startQUIC
        /// Try the address again that was tried on a kept socket, on a new one.
        case startQUICAnew
        /// Start connecting by TCP.
        case startTCP
        /// TCP's connection is the one.
        case useTCP
        /// Nothing is left to try.
        case giveUp
        /// Nothing before then, unless something happens.
        case wait(until: UInt64)
    }

    private enum Plain { case none, waiting, connecting, connected, failed }

    /// How long after its first answer a server's handshake may hold TCP back: the rest of it comes with the first packet or a round trip
    /// later. Not after its last: whoever repeats a packet would hold TCP back for good.
    package static let answerPatience: UInt64 = 1_000_000_000
    /// How long the last address tried may be silent once TCP has failed: the first packet and the one that repeats it, a second later,
    /// have been everywhere by then. (A host that refuses TCP and drops UDP shouldn't take QUIC's half a minute.)
    package static let silenceLimit: UInt64 = 3_000_000_000
    /// How long a server may take to answer on a kept socket: longer than most are away, and no longer than anybody minds. (One that was further away has more time.)
    package static let keptSocketPatience: UInt64 = 150_000_000

    private let deadline: UInt64
    private let delay: UInt64
    private var plain: Plain
    private var plainStart: UInt64
    private var waitingCount: Int
    private var runningCount = 0
    private var nextStart: UInt64
    private var lastStart: UInt64
    /// When a server first answered over QUIC, of the attempts still running.
    private var firstHeard: UInt64?
    /// When the address that's tried on a kept socket is to be tried on a new one; `nil` without one, or once it has answered or was tried again.
    private var renewalTime: UInt64?

    /// Attempts over QUIC at once: two beside TCP, six when there's nothing else.
    private var mostRunning: Int { plain == .none || plain == .failed ? 6 : 2 }

    /// - Parameters:
    ///   - addressCount: How many addresses there are for QUIC.
    ///   - hasTCP: Whether there's TCP to turn to.
    ///   - happyEyeballsDelay: How long one address is tried alone. TCP waits half of it, as curl's does.
    ///   - time: Now.
    ///   - isQUICDoubtful: Whether QUIC lately got no word from the server where TCP did (``BlockedDatagrams``): TCP waits for nothing then, and QUIC wins if it answers first.
    ///   - deadline: When it must be over; `.max` for never. Nothing holds TCP back for more than half of what's left: something must remain
    ///     for what comes after it.
    package init(addressCount: Int, hasTCP: Bool, happyEyeballsDelay: UInt64, isQUICDoubtful: Bool = false, at time: UInt64, deadline: UInt64) {
        self.deadline = deadline
        let wanted = hasTCP ? happyEyeballsDelay / 2 : happyEyeballsDelay
        delay = deadline == .max ? wanted : min(wanted, (max(deadline, time) &- time) / 2)
        plain = hasTCP ? .waiting : .none
        plainStart = isQUICDoubtful ? time : time.addingReportingOverflow(delay).overflow ? .max : time &+ delay
        waitingCount = addressCount
        nextStart = time
        lastStart = time
    }

    /// Whether a server is answering over QUIC: nothing new is started meanwhile.
    package func isAnswering(at time: UInt64) -> Bool {
        runningCount > 0 && time < patienceEnd
    }

    /// When the server that answered has held TCP back long enough; 0 without one.
    private var patienceEnd: UInt64 {
        guard let firstHeard else { return 0 }
        // (Longer for whoever gives an address longer.)
        return firstHeard.addingWithSaturation(min(max(Self.answerPatience, delay), deadline == .max ? .max : (max(deadline, firstHeard) &- firstHeard) / 2))
    }

    /// What to do now. Ask again after doing it, and after telling what happened, until there's only waiting.
    package mutating func next(at time: UInt64) -> Step {
        let isAnswering = isAnswering(at: time)
        if plain == .connected, !isAnswering { return .useTCP }
        if let renewalTime, !isAnswering, time >= renewalTime {
            self.renewalTime = nil
            lastStart = time
            runningCount &+= 1
            plainStart = max(plainStart, time.addingWithSaturation(delay))
            return .startQUICAnew
        }
        let canStart = waitingCount > 0 && runningCount < mostRunning && !isAnswering
        if canStart, time >= nextStart {
            waitingCount &-= 1
            lastStart = time
            runningCount &+= 1
            nextStart = time.addingReportingOverflow(delay).overflow ? .max : time &+ delay
            return .startQUIC
        }
        if plain == .waiting, renewalTime == nil, !isAnswering, time >= plainStart {
            plain = .connecting
            return .startTCP
        }
        let isSilenceOver = plain == .failed && !canStart && firstHeard == nil && time >= lastStart &+ Self.silenceLimit
        if plain == .none || plain == .failed, renewalTime == nil, runningCount == 0 && waitingCount == 0 || isSilenceOver { return .giveUp }

        var wake = UInt64.max
        if canStart { wake = nextStart }
        if let renewalTime { wake = min(wake, isAnswering ? patienceEnd : renewalTime) }
        if plain == .waiting, renewalTime == nil, !isAnswering { wake = min(wake, plainStart) }
        if isAnswering, waitingCount > 0 && runningCount < mostRunning || plain != .none && plain != .failed { wake = min(wake, patienceEnd) }
        if plain == .failed, !canStart, firstHeard == nil { wake = min(wake, lastStart &+ Self.silenceLimit) }
        return .wait(until: wake)
    }

    // MARK: What happened

    /// One attempt over QUIC failed: the next address needn't wait, nor TCP if that was the last. (`localhost` is ::1 first, where a server
    /// often has nothing. TCP started then would win against the address that works.)
    package mutating func didFailQUIC(at time: UInt64) {
        runningCount &-= 1
        firstHeard = nil
        nextStart = min(nextStart, time)
        if waitingCount == 0 { plainStart = min(plainStart, time) }
    }

    /// The attempt just started is on a kept socket. (One at a time.)
    ///
    /// - Parameter roundTrip: How long the server took to answer before. It has twice that, however far away it is.
    package mutating func didTakeKeptSocket(at time: UInt64, patience: UInt64 = keptSocketPatience, roundTrip: UInt64 = 0) {
        let patience = max(patience, roundTrip.addingWithSaturation(roundTrip))
        renewalTime = time.addingWithSaturation(deadline == .max ? patience : min(patience, (max(deadline, time) &- time) / 2))
    }

    /// That socket had an error before any answer, which says nothing of the address: it's tried again at once, if it hasn't been.
    package mutating func didFailKeptSocket(at time: UInt64) {
        runningCount &-= 1
        if renewalTime != nil { renewalTime = time }
    }

    /// The server answered on that socket: it's as good as a new one.
    package mutating func didHearKeptSocket() { renewalTime = nil }

    /// A server answered over QUIC, on an attempt still running. (Told again, the first time counts.)
    package mutating func didHear(at time: UInt64) { firstHeard = min(firstHeard ?? time, time) }

    package mutating func didConnectTCP() { plain = .connected }
    package mutating func didFailTCP() { plain = .failed }
}

private extension UInt64 {
    func addingWithSaturation(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
