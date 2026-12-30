import Bytes

// Datagrams (RFC 9221): messages that arrive whole or not at all, in any order, never sent again. (What UDP carries is a datagram too: there it's always the
// connection's `nextDatagram`, `receive`, and "largest datagram", here "datagram frame", or a datagram's payload.)

/// What became of a datagram given to ``QUICClientConnection/sendDatagram(_:)``.
public enum QUICDatagramResult: Sendable {
    /// It's waiting to be sent, and may still be dropped for newer ones.
    case queued
    /// It's larger than ``QUICClientConnection/maximumDatagramPayload``, which moves with the path.
    case tooLarge
    /// The server doesn't take datagrams, or the connection isn't established, or is over.
    case unavailable
}

public extension QUICClientConnection {
    /// The largest payload ``sendDatagram(_:)`` takes now; nil if the server takes none, or the connection isn't established.
    ///
    /// It grows as larger packets are found to get through, which are looked for while streams or datagrams have enough to send, and may shrink again: what waits then
    /// and is too large is dropped, and counted. It's never more than fits the buffer last given to ``nextDatagram(into:now:)``.
    var maximumDatagramPayload: Int? {
        guard state == .established, peerParameters.maximumDatagramFrameSize > 0 else { return nil }
        let count = maximumDatagramPayload(in: min(pathSize.current, Int(bufferByteCount)))
        return count >= 0 ? count : nil
    }

    /// Queues a datagram: it goes out with the next packets the congestion window and the pace allow, beside what streams have to send, once.
    ///
    /// With ``QUICConfiguration/datagramSendBuffer`` full, the oldest that wait are dropped for it, and counted in ``droppedOutgoingDatagramCount``; so are those that
    /// have waited longer than ``QUICConfiguration/maximumDatagramAge``.
    ///
    /// None are sent as early data: that begins at `.established`.
    ///
    /// - Parameters:
    ///   - payload: The datagram, copied; it may be empty.
    ///   - now: The time, which its age counts from.
    mutating func sendDatagram(_ payload: RawSpan, now: UInt64) -> QUICDatagramResult {
        guard let maximum = maximumDatagramPayload else { return .unavailable }
        guard payload.byteCount <= maximum else { return .tooLarge }
        return outgoingDatagrams.append(payload, time: now) ? .queued : .tooLarge
    }

    /// The same for a payload in two parts: a header of the protocol above, and the rest.
    mutating func sendDatagram(_ header: RawSpan, _ payload: RawSpan, now: UInt64) -> QUICDatagramResult {
        guard let maximum = maximumDatagramPayload else { return .unavailable }
        guard header.byteCount &+ payload.byteCount <= maximum else { return .tooLarge }
        return outgoingDatagrams.append(header, payload, time: now) ? .queued : .tooLarge
    }

    /// How many datagrams wait to be sent. (Some may be too old by now: that's found out when the next packet is made.)
    var waitingDatagramCount: Int { outgoingDatagrams.count }

    /// The largest datagram ``sendDatagram(_:now:)`` can queue now without dropping older ones. (The path may take less: ``maximumDatagramPayload``.)
    var datagramRoom: Int { outgoingDatagrams.freeByteCount }

    /// Takes back the datagrams that wait to be sent, all of them, which aren't counted as dropped. Those that arrived stay.
    mutating func removeAllDatagrams() { outgoingDatagrams.removeAll() }

    /// Whether datagrams have arrived that weren't read. There's no event for them: look after each `receive(_:now:)`, or after a batch.
    var hasDatagrams: Bool { !incomingDatagrams.isEmpty }

    /// Reads the oldest datagram that arrived, where it is, and drops it. Call it until it returns nil.
    ///
    /// With ``QUICConfiguration/datagramReceiveBuffer`` full, the oldest are dropped for new ones, and counted in ``droppedIncomingDatagramCount``.
    ///
    /// - Parameter body: Gets the payload, which may be empty.
    /// - Returns: What `body` did, or nil without calling it if there's none.
    /// - Throws: What `body` throws: the datagram stays then.
    @inline(__always)
    mutating func readDatagram<Result, E: Error>(_ body: (RawSpan) throws(E) -> Result) throws(E) -> Result? {
        guard !incomingDatagrams.isEmpty else { return nil }
        let result = try body(incomingDatagrams.first)
        incomingDatagrams.removeFirst()
        return result
    }

    /// Datagrams that were queued and never sent: newer ones needed their room, they waited too long, or packets got smaller.
    var droppedOutgoingDatagramCount: UInt64 { outgoingDatagrams.droppedCount }

    /// Datagrams that arrived and were dropped unread, for want of room.
    var droppedIncomingDatagramCount: UInt64 { incomingDatagrams.droppedCount }
}

extension QUICClientConnection {
    /// The largest payload that fits a UDP datagram of `byteCount` bytes alone, whatever its packet's number; below 0 for none.
    func maximumDatagramPayload(in byteCount: Int) -> Int {
        // The first byte, the ID, the number, the tag; and the frame's type, without a length: it goes to the packet's end.
        let path = byteCount &- 1 &- destination.count &- 4 &- QUICPacket.tagByteCount &- 1
        // The server's limit is for the whole frame, whose length counts, if there's one. (There needn't be; but then the packet has to be full.)
        let peer = Int(clamping: peerParameters.maximumDatagramFrameSize)
        let peerPayload = peer &- 1 &- (peer <= 1 + 1 + 63 ? 1 : peer <= 1 + 2 + 16383 ? 2 : 4)
        return min(path, peerPayload, outgoingDatagrams.byteLimit)
    }

    /// Writes as many of the waiting datagrams as fit.
    mutating func writeDatagrams(into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        var position = start
        while !outgoingDatagrams.isEmpty {
            let count = outgoingDatagrams.first.byteCount, room = end &- position
            let lengthByteCount = count < 64 ? 1 : count < 16384 ? 2 : 4
            if 1 &+ lengthByteCount &+ count <= room {
                output.storeBytes(of: 0x31 as UInt8, toByteOffset: position, as: UInt8.self)
                QUICVarint.quic.encode(UInt64(count), byteCount: lengthByteCount, to: &output, at: position &+ 1)
                position &+= 1 &+ lengthByteCount
            } else if 1 &+ count <= room {
                // Without its length, to the packet's end: what's left over, up to three bytes, is padding in front of it.
                let type = end &- count &- 1
                output.fillWithZeros(position..<type)
                output.storeBytes(of: 0x30 as UInt8, toByteOffset: type, as: UInt8.self)
                position = type &+ 1
            } else {
                break
            }
            output.copyBytes(from: outgoingDatagrams.first, toByteOffset: position)
            position &+= count
            outgoingDatagrams.removeFirst()
        }
        return position
    }

    /// Whether the first datagram gets a packet with nothing in front of it: it has waited for one, or what there is to acknowledge would take its room, and can wait.
    @inline(never)
    func startsWithDatagram(room: Int, now: UInt64) -> Bool {
        let count = outgoingDatagrams.first.byteCount &+ 1
        guard count <= room else { return false }
        if isDatagramOwed { return true }
        // (An ACK frame takes 5 bytes at the least. One that takes more, and is in the way, has the datagram owed the next packet.)
        guard spaces[2].unacknowledgedCount > 0, count &+ 5 > room, spaces[2].acknowledgementDeadline > now else { return false }
        return !hasControlFrames && !(isStreamsTurn && isStreamDataPending)
    }

    /// Writes datagrams and streams' data into a packet, whose turn it is first: in a long run each gets half the bytes.
    mutating func writeDatagramsAndStreams(into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        if isStreamsTurn, isStreamDataPending, !isDatagramOwed {
            isStreamsTurn = false
            let position = writeStreams(into: &output, at: start, end: end)
            return writeDatagrams(into: &output, at: position, end: end)
        }
        let position = writeDatagrams(into: &output, at: start, end: end)
        // What's in front (an acknowledgement, other frames) may leave too little room for the next one, which fits a packet of its own: that's the next packet, and
        // streams have the rest of this one. It would wait as long as every packet had something in front, otherwise.
        isDatagramOwed = position == start
        // Packets that datagrams fill could be larger, if the path takes that: worth a look once there were a few dozen.
        if (position &- start) &* 4 >= (end &- start) &* 3 { filledByteCount &+= position &- start }
        guard isStreamDataPending else { return position }
        isStreamsTurn = position > start
        return writeStreams(into: &output, at: position, end: end)
    }

    /// Drops those at the front that are too old, or that no packet of up to `limit` bytes has room for: the path's size went down after they were queued, or the
    /// driver's buffer is smaller than the last one.
    @inline(never)
    mutating func dropDatagrams(limit: Int, now: UInt64) {
        let maximum = maximumDatagramPayload(in: limit), age = configuration.maximumDatagramAge
        while !outgoingDatagrams.isEmpty {
            let time = outgoingDatagrams.firstTime
            guard outgoingDatagrams.first.byteCount > maximum || age > 0 && now > time && now &- time > age else { return }
            outgoingDatagrams.dropFirst()
        }
    }
}

/// Datagrams one after another in one buffer, made once, when the first comes. When it's full, the oldest go.
package struct DatagramQueue: ~Copyable {
    /// (Not private, as `StreamIndex.Entry` isn't.)
    struct Entry: BitwiseCopyable {
        var offset: UInt32
        var count: UInt32
        /// When it came.
        var time: UInt64
    }

    /// The buffer's size. A datagram takes its bytes rounded up to 8, and 8 at least, which bounds the entries too.
    package let byteLimit: Int
    private var storage: RawStorage?
    private var entries = Ring(filler: Entry(offset: 0, count: 0, time: 0))
    /// Where the next one goes, unless it's too near the end. (With the entries' first at the same place, the buffer is full.)
    private var tail = 0
    package private(set) var droppedCount: UInt64 = 0

    package init(byteLimit: Int) { self.byteLimit = min(max(0, byteLimit), Int(UInt32.max)) & ~7 }

    package var isEmpty: Bool { @inline(__always) get { entries.isEmpty } }
    package var count: Int { entries.count }

    /// The oldest.
    ///
    /// - Precondition: There's one.
    package var first: RawSpan {
        @inline(__always) @_lifetime(borrow self) get {
            let entry = entries[0]
            guard let storage else { return RawSpan() }
            // Unsafe: a span whose lifetime is set by hand. Safe: `append` checked the entry's bytes to be in the storage, which this queue keeps; writing to it
            // needs a mutation of the queue, which the borrow excludes.
            let span = unsafe RawSpan(_unsafeStart: storage.base + Int(entry.offset), byteCount: Int(entry.count))
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    /// Removes the oldest.
    @inline(__always)
    package mutating func removeFirst() { entries.removeFirst() }

    /// When the oldest came.
    ///
    /// - Precondition: There's one.
    package var firstTime: UInt64 { entries[0].time }

    /// Removes them all, which counts as none dropped.
    package mutating func removeAll() { entries.removeAll() }

    /// Removes the oldest, and counts it.
    package mutating func dropFirst() {
        entries.removeFirst()
        droppedCount &+= 1
    }

    /// Copies a datagram in, dropping the oldest until there's room; false if there never will be, which counts as one dropped.
    package mutating func append(_ bytes: RawSpan, _ rest: RawSpan = RawSpan(), time: UInt64 = 0) -> Bool {
        let count = bytes.byteCount &+ rest.byteCount
        guard count <= byteLimit else {
            droppedCount &+= 1
            return false
        }
        let size = max(8, (count &+ 7) & ~7)
        guard size <= byteLimit else {
            droppedCount &+= 1
            return false
        }
        var offset = place(for: size)
        while offset == nil {
            dropFirst()
            offset = place(for: size)
        }
        guard let offset else { return false }
        let storage = storage ?? RawStorage(byteCount: byteLimit)
        self.storage = storage
        // Unsafe: writes into the allocation. Safe: `place(for:)` gives places with `size` bytes before the buffer's end; `bytes` and `rest`, other objects'
        // memory or an earlier datagram's no longer, are at most as many together.
        bytes.withUnsafeBytes { source in
            if let base = source.baseAddress { unsafe (storage.base + offset).copyMemory(from: base, byteCount: source.count) }
        }
        rest.withUnsafeBytes { source in
            if let base = source.baseAddress { unsafe (storage.base + offset + bytes.byteCount).copyMemory(from: base, byteCount: source.count) }
        }
        entries.append(Entry(offset: UInt32(truncatingIfNeeded: offset), count: UInt32(truncatingIfNeeded: count), time: time))
        tail = offset &+ size
        return true
    }

    /// The largest one there's room for beside the others.
    package var freeByteCount: Int {
        guard let first = entries.first else { return byteLimit }
        let start = Int(first.offset)
        return entries[entries.count &- 1].offset < first.offset ? start &- tail : max(byteLimit &- tail, start)
    }

    /// Where `size` bytes in one piece are free, if they are: after the newest, or at the buffer's start.
    private func place(for size: Int) -> Int? {
        guard let first = entries.first else { return 0 }
        // (The newest begins before the oldest: the free bytes are between them. Otherwise they're at the two ends.)
        let start = Int(first.offset)
        if entries[entries.count &- 1].offset < first.offset { return start &- tail >= size ? tail : nil }
        if byteLimit &- tail >= size { return tail }
        return start >= size ? 0 : nil
    }
}
