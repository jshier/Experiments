// The round trip's estimate (RFC 9002, 5) and what limits sending (7; the window itself is in Congestion.swift), shared by the packet number spaces.
// Times are nanoseconds.

package struct Recovery: Sendable {
    package static var packetThreshold: UInt64 { 3 }
    package static var granularity: UInt64 { 1_000_000 }
    package static var initialRTT: UInt64 { 333_000_000 }

    // Round trips.
    package private(set) var latest: UInt64 = 0
    package private(set) var smoothed = initialRTT
    package private(set) var variation = initialRTT / 2
    package private(set) var minimum: UInt64 = 0
    /// When the first sample was taken; nil before it.
    package private(set) var firstSampleTime: UInt64?
    /// The probe timeouts since the last acknowledgement.
    package var timeoutCount = 0

    // Congestion.
    package private(set) var congestion: CongestionWindow
    package var pacer = Pacer()
    /// The most a datagram of this connection has.
    package var datagramByteCount: Int { congestion.datagramByteCount }
    package var window: Int { congestion.byteCount }
    package var slowStartThreshold: Int { congestion.slowStartThreshold }
    package var bytesInFlight = 0
    /// When the current recovery period began: packets sent up to then don't change the window again.
    private var recoveryStart: UInt64?
    /// Whether the sender last stopped for want of data, not of window: then the window doesn't grow.
    package var isApplicationLimited = true
    package private(set) var lostPacketCount: UInt64 = 0

    package init(datagramByteCount: Int) {
        congestion = CongestionWindow(datagramByteCount: datagramByteCount)
    }

    /// The size of the connection's datagrams changed. The window has room for two.
    package mutating func setDatagramByteCount(_ byteCount: Int) {
        congestion.setDatagramByteCount(byteCount)
    }

    /// A probe of a larger datagram was lost: no sign of congestion (RFC 9000, 14.4).
    package mutating func didLoseProbe(byteCount: Int) { bytesInFlight &-= byteCount }

    /// Whether stream data waits until more of the window is open.
    ///
    /// When much is to go and the window is full, each acknowledgement opens it by a packet or two. Sent at once, those are acknowledged alone too, and it stays that way: a
    /// system call and a wake-up here and there for every packet, for the rest of the transfer. As TCP does, this waits for a few more: they're sure to come, as most
    /// of the window is on its way.
    package private(set) var isHolding = false

    /// - Parameter waiting: How many bytes are still to be sent, about.
    @inline(__always)
    package mutating func updateHold(waiting: Int) {
        let room = window &- bytesInFlight
        if room < datagramByteCount { isHolding = true } else if isHolding {
            let burst = min(Self.burstDatagramCount &* datagramByteCount, window / 8)
            isHolding = room < burst && waiting >= burst && bytesInFlight >= 2 &* burst
        }
    }

    private static var burstDatagramCount: Int { 8 }

    /// The window left for a packet that isn't a probe.
    package var hasRoom: Bool { bytesInFlight &+ datagramByteCount <= window }

    /// Whether such a packet may leave now.
    package var maySend: Bool { hasRoom && pacer.allows }

    package mutating func didSend(_ byteCount: Int) {
        bytesInFlight &+= byteCount
        pacer.didSend(byteCount)
    }

    package mutating func addSample(_ sample: UInt64, acknowledgementDelay: UInt64, now: UInt64) {
        latest = sample
        congestion.addSample(sample, now: now)
        guard firstSampleTime != nil else {
            (firstSampleTime, minimum, smoothed, variation) = (now, sample, sample, sample / 2)
            return
        }
        minimum = min(minimum, sample)
        // The delay is the peer's word: taken off only as far as the shortest round trip seen allows.
        let adjusted = sample >= minimum &+ acknowledgementDelay ? sample &- acknowledgementDelay : sample
        let difference = smoothed > adjusted ? smoothed &- adjusted : adjusted &- smoothed
        variation = (3 &* variation &+ difference) / 4
        smoothed = (7 &* smoothed &+ adjusted) / 8
    }

    /// One probe timeout without its backoff or the peer's acknowledgement delay.
    package var probeTimeout: UInt64 { smoothed &+ max(4 &* variation, Self.granularity) }

    /// How much later a packet must be acknowledged for one before it to count as lost.
    package var lossDelay: UInt64 {
        let round = max(latest, smoothed)
        return max(round &+ round / 8, Self.granularity)
    }

    package mutating func didAcknowledge(byteCount: Int, sentAt time: UInt64, now: UInt64) {
        bytesInFlight &-= byteCount
        if let recoveryStart, time <= recoveryStart { return }
        congestion.didAcknowledge(byteCount, sentAt: time, now: now, roundTrip: smoothed, isLimited: !isApplicationLimited)
    }

    package mutating func didLose(byteCount: Int) {
        bytesInFlight &-= byteCount
        lostPacketCount &+= 1
    }

    /// Packets were lost, the last of them sent at `time`: one reduction per round trip.
    package mutating func reduceWindow(lossSentAt time: UInt64, now: UInt64) {
        if let recoveryStart, time <= recoveryStart { return }
        recoveryStart = now
        congestion.reduce()
    }

    /// Nothing got through for a long time (RFC 9002, 7.6).
    package mutating func collapseWindow() {
        congestion.collapse()
        recoveryStart = nil
    }
}
