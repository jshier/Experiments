package import SwerfCore

/// A finished test's numbers, as reports have them: one direction's.
struct Summary {
    struct Stream {
        let stream: TestStream
        let sent: Int, received: Int
        /// Datagrams, what was omitted left out.
        let senderPacketCount: Int, receiverPacketCount: Int
        /// The sender's datagrams, or the receiver's where the sender's aren't known.
        let packetCount: Int
        /// `nil` if the other end couldn't say what was lost while it didn't count.
        let lost: Int?
        /// Percent, of what was sent and of what the receiver knows of.
        let lostOfSent: Double, lostOfReceived: Double
        let outOfOrder: Int
    }

    /// Whether this end is the sender.
    let isSender: Bool
    let countsRetransmits: Bool
    /// What each end measured, and this one.
    let senderSeconds: Double, receiverSeconds: Double, seconds: Double
    let streams: [Stream]
    let sent: Int, received: Int, retransmitCount: Int
    let lost: Int, packetCount: Int, senderPacketCount: Int, receiverPacketCount: Int
    let jitter: Double

    init(_ test: Test, isSender: Bool) {
        self.isSender = isSender
        countsRetransmits = test.settings.direction == .bidirectional && !isSender ? test.remoteCountsRetransmits : test.sendersCountRetransmits
        // Every stream has the same times: the first one's stand for all.
        let first = test.streams.first, seconds = first?.seconds ?? 0
        self.seconds = seconds
        func measured(_ others: Double?) -> Double { others.map { $0 == 0 ? seconds : $0 } ?? 0 }
        senderSeconds = first?.isSender == true ? seconds : measured(first?.senderSeconds)
        receiverSeconds = first?.isSender == false ? seconds : measured(first?.receiverSeconds)

        streams = test.streams.filter { $0.isSender == isSender }.map { stream in
            let own = stream.packetCount - stream.omittedPacketCount, others = stream.peerPacketCount - stream.peerOmittedPacketCount
            let senderCount = isSender ? own : others, receiverCount = isSender ? others : own
            let isLossKnown = stream.omittedErrorCount >= 0, lost = stream.errorCount - max(stream.omittedErrorCount, 0)
            func percent(_ count: Int) -> Double { count > 0 && isLossKnown ? 100 * Double(lost) / Double(count) : 0 }
            return Stream(
                stream: stream, sent: stream.sentByteCount, received: stream.receivedByteCount, senderPacketCount: senderCount, receiverPacketCount: receiverCount,
                packetCount: (isSender ? stream.packetCount : stream.peerPacketCount) != 0 ? senderCount : receiverCount, lost: isLossKnown ? lost : nil,
                lostOfSent: percent(senderCount), lostOfReceived: percent(receiverCount), outOfOrder: stream.outOfOrderCount - stream.omittedOutOfOrderCount
            )
        }
        sent = streams.reduce(0) { $0 + $1.sent }
        received = streams.reduce(0) { $0 + $1.received }
        retransmitCount = countsRetransmits ? streams.reduce(0) { $0 + $1.stream.retransmitCount } : 0
        lost = streams.reduce(0) { $0 + ($1.lost ?? $1.stream.errorCount) }
        packetCount = streams.reduce(0) { $0 + $1.packetCount }
        senderPacketCount = streams.reduce(0) { $0 + $1.senderPacketCount }
        receiverPacketCount = streams.reduce(0) { $0 + $1.receiverPacketCount }
        jitter = streams.reduce(0) { $0 + $1.stream.jitter } / Double(max(streams.count, 1))
    }

    var lostPercent: Double { packetCount > 0 ? 100 * Double(lost) / Double(packetCount) : 0 }

    /// Bytes a second, or 0 if there was no time.
    static func rate(_ byteCount: Int, _ seconds: Double) -> Double { seconds > 0 ? Double(byteCount) / seconds : 0 }
}

/// An interval's numbers for all streams of one direction.
struct IntervalSum {
    let isSender: Bool
    let streams: [TestStream]
    /// The first stream's, whose times stand for all.
    let interval: IntervalMeasurement
    let byteCount: Int, retransmitCount: Int, packetCount: Int, lost: Int
    let jitter: Double

    /// - Parameter first: The test's first stream, of whichever direction.
    init(_ streams: [TestStream], first: TestStream, isSender: Bool) {
        self.isSender = isSender
        self.streams = streams
        interval = first.interval
        byteCount = streams.reduce(0) { $0 + $1.interval.byteCount }
        retransmitCount = streams.reduce(0) { $0 + $1.interval.retransmitCount }
        packetCount = streams.reduce(0) { $0 + $1.interval.packetCount }
        lost = streams.reduce(0) { $0 + $1.interval.errorCount }
        jitter = streams.reduce(0) { $0 + $1.interval.jitter } / Double(max(streams.count, 1))
    }
}

extension IntervalMeasurement {
    /// Percent.
    var lostPercent: Double { Self.lostPercent(errorCount, of: packetCount) }
    static func lostPercent(_ lost: Int, of count: Int) -> Double { count > 0 ? 100 * Double(lost) / Double(count) : 0 }
}

extension Test {
    /// The directions there are to report on, whether this end sends in each: the client's streams first, at either end.
    var directions: [Bool] {
        switch settings.direction {
        case .bidirectional: isClient ? [true, false] : [false, true]
        case .forward: [isClient]
        case .reverse: [!isClient]
        }
    }

    var isBidirectional: Bool { settings.direction == .bidirectional }

    /// Each direction's streams in the interval that has just been measured; `nil` if that's too short, and empty, to tell of.
    var intervalSums: [IntervalSum]? {
        guard let first = streams.first, streams.contains(where: { $0.interval.byteCount > 0 || $0.interval.seconds >= options.interval * 0.1 }) else { return nil }
        return directions.map { isSender in IntervalSum(streams.filter { $0.isSender == isSender }, first: first, isSender: isSender) }
    }
}
