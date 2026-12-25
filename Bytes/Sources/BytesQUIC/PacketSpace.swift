import Bytes
package import BytesCrypto

// A packet number space (RFC 9000, 12.3): its keys, what was received in it and is to be acknowledged, what was sent in it
// and isn't acknowledged yet, and its CRYPTO stream. There's one for Initial, one for Handshake, one for 1-RTT packets.

/// A frame that was sent and may have to be sent again. Never its bytes: what they stand for.
package struct SentFrame: BitwiseCopyable, Sendable {
    package enum Kind: UInt8, BitwiseCopyable, Sendable {
        /// `offset`: the largest number acknowledged.
        case acknowledgement
        /// `offset`, `count`.
        case crypto
        /// `stream`, `offset`, `count`, `isFinal`.
        case stream
        /// `stream`.
        case resetStream, stopSending
        /// `offset`: the limit sent; `stream` where it's one's.
        case maximumData, maximumStreamData, maximumStreamsBidirectional, maximumStreamsUnidirectional
        /// `offset`: the sequence number.
        case retireConnectionID
        /// `offset`: the limit; nothing to repeat.
        case blocked
        /// Only the tests' server sends it.
        case handshakeDone
    }

    package var kind: Kind
    package var isFinal = false
    package var count: UInt32 = 0
    package var stream: UInt64 = 0
    package var offset: UInt64 = 0

    package init(_ kind: Kind, stream: UInt64 = 0, offset: UInt64 = 0, count: Int = 0, isFinal: Bool = false) {
        self.kind = kind
        self.stream = stream
        self.offset = offset
        self.count = UInt32(truncatingIfNeeded: count)
        self.isFinal = isFinal
    }

    package var range: Range<UInt64> { offset..<(offset &+ UInt64(count)) }
}

/// A packet that was sent and counts as in flight.
package struct SentPacket: BitwiseCopyable, Sendable {
    package var number: UInt64
    package var time: UInt64
    /// Its first frame's place among all the space's.
    package var firstFrame: UInt64
    package var frameCount: UInt32
    package var byteCount: UInt16
    package var isAckEliciting: Bool
    /// Neither acknowledged nor lost.
    package var isOutstanding: Bool
    /// Its contents are being sent again, though it isn't lost.
    package var isRepeated = false
    /// Whether it only tried a larger datagram.
    package var isSizeProbe = false
}

package struct PacketSpace: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    // Keys, once there are any and until they're discarded, or this goes.
    package var receiveKeys = SecretCell<QUICPacketKeys?>(nil)
    package var receiveHeader = SecretCell<QUICHeaderProtection?>(nil)
    package var sendKeys = SecretCell<QUICPacketKeys?>(nil)
    package var sendHeader = SecretCell<QUICHeaderProtection?>(nil)
    package var isDiscarded = false

    // What was received.
    /// Numbers received, except those below `receivedFloor`.
    package var received = NumberRanges()
    /// Every number below it counts as received.
    package var receivedFloor: UInt64 = 0
    package var largestReceivedTime: UInt64 = 0
    /// Ack-eliciting packets received since the last ACK frame.
    package var unacknowledgedCount = 0
    /// When an ACK frame has to go out; `.max` for never.
    package var acknowledgementDeadline = UInt64.max
    /// A stream ended in the packet being received: nothing more may follow for a while.
    package var hasStreamEnded = false
    /// How often packets are acknowledged when they come fast.
    package var frequency = AcknowledgementFrequency()

    // What was sent.
    package var nextNumber: UInt64 = 0
    package var largestAcknowledged: UInt64?
    package var packets = Ring(filler: SentPacket(
        number: 0, time: 0, firstFrame: 0, frameCount: 0, byteCount: 0, isAckEliciting: false, isOutstanding: false
    ))
    package var frames = Ring(filler: SentFrame(.blocked))
    /// The place, among all the space's frames ever, of the first in `frames`.
    package var firstFrame: UInt64 = 0
    package var ackElicitingInFlight = 0
    package var lastAckElicitingTime: UInt64 = 0
    /// When the oldest packet sent before an acknowledged one counts as lost; `.max` for never.
    package var lossTime = UInt64.max
    /// Packets to send whatever the congestion window says, to have something acknowledged.
    package var probeCount = 0

    // The CRYPTO stream.
    package var cryptoOut = SendBuffer(limit: 1 << 20)
    package var cryptoIn = ReceiveBuffer()

    /// The ranges an ACK frame carries, and the most kept: older gaps are given up on.
    package static var maximumRangeCount: Int { 32 }

    package init() {}

    /// The largest number received plus one.
    package var expectedNumber: UInt64 { received.last?.upperBound ?? receivedFloor }

    package mutating func setKeys(receive: TLSSecret, send: TLSSecret) {
        receiveKeys.value = QUICPacketKeys(secret: receive)
        receiveHeader.value = QUICHeaderProtection(secret: receive)
        setSendKeys(send)
    }

    /// For early data, which nothing is received in answer to.
    package mutating func setSendKeys(_ secret: TLSSecret) {
        sendKeys.value = QUICPacketKeys(secret: secret)
        sendHeader.value = QUICHeaderProtection(secret: secret)
    }

    package mutating func dropSendKeys() {
        sendKeys.clear()
        sendHeader.clear()
    }

    package mutating func dropReceiveKeys() {
        receiveKeys.clear()
        receiveHeader.clear()
    }

    /// Forgets the packets sent, as if there had been none, but for their numbers; returns the bytes that were in flight.
    package mutating func forgetSent() -> Int {
        let bytes = bytesInFlight
        packets.removeAll()
        firstFrame &+= UInt64(frames.count)
        frames.removeAll()
        (ackElicitingInFlight, probeCount, lossTime) = (0, 0, .max)
        return bytes
    }

    /// Forgets the keys and everything sent and received; returns the bytes that were in flight.
    package mutating func discard() -> Int {
        let bytes = forgetSent()
        dropReceiveKeys()
        dropSendKeys()
        isDiscarded = true
        (unacknowledgedCount, acknowledgementDeadline) = (0, .max)
        _ = cryptoOut.release()
        cryptoIn.discard()
        return bytes
    }

    package var bytesInFlight: Int {
        var bytes = 0
        for position in 0..<packets.count where packets[position].isOutstanding {
            bytes &+= Int(packets[position].byteCount)
        }
        return bytes
    }

    // MARK: Receiving

    @inline(__always)
    package func isDuplicate(_ number: UInt64) -> Bool {
        number < receivedFloor || received.contains(number)
    }

    /// Records a packet whose frames were processed.
    ///
    /// - Parameters:
    ///   - number: Its number, not a duplicate's.
    ///   - isAckEliciting: Whether it wants an acknowledgement.
    ///   - byteCount: Its size.
    ///   - now: The time.
    ///   - delay: How long the acknowledgement of one packet may wait.
    ///   - roundTrip: The round trip's estimate; 0 has every second packet acknowledged at once.
    @inline(__always)
    package mutating func didReceive(_ number: UInt64, isAckEliciting: Bool, byteCount: Int = 0, now: UInt64, delay: UInt64, roundTrip: UInt64 = 0) {
        let expected = expectedNumber
        received.insert(number..<(number &+ 1))
        if number >= expected { largestReceivedTime = now }
        if received.count > Self.maximumRangeCount {
            receivedFloor = received.removeFirst().upperBound
        }
        guard isAckEliciting else { return }
        unacknowledgedCount &+= 1
        frequency.didReceive(byteCount: byteCount, now: now, roundTrip: roundTrip)
        // RFC 9000, 13.2.1 and 13.2.2: the second one, or a gap, or a packet from before one, at once. From a sender that has many on their
        // way at a time, a few more than the second.
        //
        // A stream's end is acknowledged at once too, with what came before it. The caller has what it waited for and may not come back until its
        // next request, and a server left without the acknowledgement would send the end again, and think its path worse than it is. (Over a short
        // path that costs next to nothing, and the next request, which is likely to follow, brings the acknowledgement for free.)
        let isEnd = hasStreamEnded && roundTrip >= Pacer.shortestRoundTrip && unacknowledgedCount >= 2
        hasStreamEnded = false
        if unacknowledgedCount >= frequency.threshold || number != expected || isEnd {
            acknowledgementDeadline = 0
        } else if unacknowledgedCount >= 2 {
            acknowledgementDeadline = min(acknowledgementDeadline, now &+ min(delay, max(roundTrip / 4, 250_000)))
        } else {
            acknowledgementDeadline = min(acknowledgementDeadline, now &+ delay)
        }
    }

    /// Writes an ACK frame at `offset`, as many ranges as fit, and records it; returns the end.
    package mutating func writeAcknowledgement(
        into output: inout MutableRawSpan, at offset: Int, end: Int, now: UInt64, delayExponent: UInt64
    ) -> Int {
        guard let last = received.last, end &- offset >= 32 else { return offset }
        var position = offset
        let delay = min((now &- min(now, largestReceivedTime)) / 1000 &>> delayExponent, (1 << 30) - 1)
        output.storeBytes(of: UInt8(0x02), toByteOffset: position, as: UInt8.self)
        position &+= 1
        output.put(last.upperBound &- 1, &position)
        output.put(delay, &position)
        // The number of ranges after the first: one byte, which 31 fit.
        let countPosition = position
        position &+= 1
        output.put(last.upperBound &- 1 &- last.lowerBound, &position)
        var written = 0, previous = last, index = received.count &- 2
        while index >= 0, end &- position >= 16, written < Self.maximumRangeCount &- 1 {
            let range = received.ranges[index]
            output.put(previous.lowerBound &- range.upperBound &- 1, &position)
            output.put(range.upperBound &- 1 &- range.lowerBound, &position)
            previous = range
            written &+= 1
            index &-= 1
        }
        output.storeBytes(of: UInt8(truncatingIfNeeded: written), toByteOffset: countPosition, as: UInt8.self)
        unacknowledgedCount = 0
        acknowledgementDeadline = .max
        frames.append(SentFrame(.acknowledgement, offset: last.upperBound &- 1))
        return position
    }

    /// The peer has seen an ACK frame up to `largest`: what's below needs no more acknowledging. (The last range always
    /// stays, for the numbers' decoding.)
    package mutating func acknowledgementArrived(upTo largest: UInt64) {
        guard received.count > 1, let last = received.last else { return }
        let bound = min(largest &+ 1, last.lowerBound)
        guard bound > receivedFloor else { return }
        received.removeAll(below: bound)
        receivedFloor = bound
    }

    // MARK: Sending

    /// Records the packet just sent, whose frames are the last `frameCount` in `frames`.
    package mutating func didSend(_ number: UInt64, byteCount: Int, frameCount: Int, isAckEliciting: Bool, isSizeProbe: Bool = false, now: UInt64) {
        packets.append(SentPacket(
            number: number, time: now, firstFrame: firstFrame &+ UInt64(frames.count &- frameCount), frameCount: UInt32(frameCount),
            byteCount: UInt16(byteCount), isAckEliciting: isAckEliciting, isOutstanding: true, isSizeProbe: isSizeProbe
        ))
        if isAckEliciting {
            ackElicitingInFlight &+= 1
            lastAckElicitingTime = now
        }
    }

    /// The place of the first packet numbered `number` or more.
    package func position(atOrAfter number: UInt64) -> Int {
        var low = 0, high = packets.count
        while low < high {
            let middle = (low &+ high) &>> 1
            if packets[middle].number < number { low = middle &+ 1 } else { high = middle }
        }
        return low
    }

    package func frame(_ index: Int, of packet: SentPacket) -> SentFrame {
        frames[Int(packet.firstFrame &- firstFrame) &+ index]
    }

    /// Takes a packet off those outstanding.
    package mutating func settle(at position: Int) {
        if packets[position].isAckEliciting { ackElicitingInFlight &-= 1 }
        packets[position].isOutstanding = false
    }

    /// Drops the records of the oldest packets that aren't outstanding.
    package mutating func removeSettled() {
        var count = 0, frameCount = 0
        while count < packets.count, !packets[count].isOutstanding {
            frameCount &+= Int(packets[count].frameCount)
            count &+= 1
        }
        guard count > 0 else { return }
        packets.removeFirst(count)
        frames.removeFirst(frameCount)
        firstFrame &+= UInt64(frameCount)
    }
}

package extension MutableRawSpan {
    /// Stores a QUIC integer in the fewest bytes at `position`, and moves it past them.
    ///
    /// - Precondition: `value` is below 2⁶², and there's room.
    @inline(__always)
    mutating func put(_ value: UInt64, _ position: inout Int) {
        guard let count = QUICVarint.quic.byteCount(of: value) else { preconditionFailure("An integer QUIC can't carry") }
        QUICVarint.quic.encode(value, byteCount: count, to: &self, at: position)
        position &+= count
    }
}

/// How many packets one ACK frame answers: two, or, from a sender that has more than sixteen on their way, an eighth of what arrived in the last round
/// trip (a millisecond at least), up to 64 (RFC 9000, 13.2.2, leaves the number to the receiver). Each acknowledgement costs both sides a system call
/// and more, and seven eighths of a sender's window keep it as busy as all of it does. The number follows a window that shrinks after a round trip,
/// and until then an acknowledgement waits no longer than a quarter of one.
package struct AcknowledgementFrequency: BitwiseCopyable, Sendable {
    package private(set) var threshold = 2
    /// The bytes of that many packets, or 0 when every second one is acknowledged.
    package private(set) var burstByteCount = 0
    private var roundStart: UInt64 = 0
    private var count = 0
    private var byteCount = 0

    package init() {}

    @inline(__always)
    package mutating func didReceive(byteCount: Int, now: UInt64, roundTrip: UInt64) {
        count &+= 1
        self.byteCount &+= byteCount
        guard now &- roundStart >= max(roundTrip, 1_000_000) else { return }
        // (A pause isn't a round of much: what came before it says nothing of what comes now.)
        threshold = roundTrip == 0 || now &- roundStart >= 2 &* max(roundTrip, Recovery.granularity) ? 2 : min(max(count / 8, 2), 64)
        burstByteCount = threshold > 2 ? self.byteCount / count &* threshold : 0
        (roundStart, count, self.byteCount) = (now, 0, 0)
    }
}
