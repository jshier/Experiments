import Bytes

// Streams: opening, writing, reading, and what the server's frames say about them.

public extension QUICClientConnection {
    /// Opens a stream.
    ///
    /// - Parameter bidirectional: Whether the server sends on it too.
    /// - Returns: The stream, or nil if the handshake isn't complete (and there's no early data: ``takesEarlyData``), the connection is over, or the server
    ///   allows no more now: a `.streamsAvailable` event says when it does.
    mutating func openStream(bidirectional: Bool = true) -> QUICStreamID? {
        guard state == .established || state == .handshaking && isEarly else { return nil }
        let direction = bidirectional ? 0 : 1
        guard opened[direction] < openLimit[direction] else {
            wantsStreams = true
            return nil
        }
        let id = opened[direction] &<< 2 | UInt64(direction) &<< 1
        opened[direction] &+= 1
        let limit = bidirectional ? peerParameters.initialMaximumStreamDataBidirectionalRemote : peerParameters.initialMaximumStreamDataUnidirectional
        addStream(QUICStream(
            id: id, sends: true, receives: bidirectional, sendLimit: limit, receiveLimit: UInt64(configuration.streamReceiveWindow),
            bufferLimit: configuration.streamSendBuffer
        ))
        return QUICStreamID(rawValue: id)
    }

    /// How many more streams the server allows now.
    func availableStreamCount(bidirectional: Bool = true) -> Int {
        let direction = bidirectional ? 0 : 1
        guard state == .established || state == .handshaking && isEarly, opened[direction] < openLimit[direction] else { return 0 }
        return Int(clamping: openLimit[direction] &- opened[direction])
    }

    /// Writes to a stream: copies as much as its buffer has room for, whatever the server's flow control allows now.
    ///
    /// - Parameters:
    ///   - bytes: What to write.
    ///   - id: The stream.
    /// - Returns: The bytes taken: fewer than given when the stream's buffer is full, or the connection's, and a `.streamWritable` event follows once
    ///   a quarter of it is free. 0 on a stream that can't be written any more.
    mutating func write(_ bytes: RawSpan, to id: QUICStreamID) -> Int {
        guard isLive, let index = streamIndex(id.rawValue), streams[index].sendState == .open else { return 0 }
        let allowed = min(bytes.byteCount, connectionRoom(index))
        makeSendingRoom(index, for: allowed)
        let count = streams[index].send.append(bytes.extracting(first: allowed))
        written &+= count
        if count > 0 { queueData(index) }
        if count < bytes.byteCount {
            streams[index].wantsRoom = true
            if count == allowed { queueStarved(index) }
        }
        return count
    }

    /// Writes to a stream in place: `body` appends to the stream's own buffer, so what it reads from a file is copied no
    /// more than it has to be.
    ///
    /// - Parameters:
    ///   - byteCount: The most to write.
    ///   - id: The stream.
    ///   - body: Appends to the span it's given: room for `byteCount` bytes or fewer (the buffer is a ring, which may end
    ///     before that: call again for the rest).
    /// - Returns: The bytes appended; 0, without calling `body`, if there's no room or the stream can't be written.
    /// - Throws: What `body` throws: nothing is written then.
    mutating func write<E: Error>(upTo byteCount: Int, to id: QUICStreamID, _ body: (inout OutputRawSpan) throws(E) -> Void) throws(E) -> Int {
        guard byteCount > 0, isLive, let index = streamIndex(id.rawValue), streams[index].sendState == .open else { return 0 }
        let allowed = min(byteCount, connectionRoom(index))
        guard allowed > 0, streams[index].send.freeByteCount > 0 else {
            streams[index].wantsRoom = true
            if allowed == 0 { queueStarved(index) }
            return 0
        }
        makeSendingRoom(index, for: allowed)
        let count = try streams[index].send.append(upTo: allowed, body)
        written &+= count
        if count > 0 { queueData(index) }
        return count
    }

    /// Ends a stream's sending side: the server sees the end after what was written.
    mutating func finish(_ id: QUICStreamID) {
        guard let index = streamIndex(id.rawValue), streams[index].sendState == .open else { return }
        streams[index].sendState = .finished
        streams[index].isEndPending = true
        queueData(index)
    }

    /// Whether everything written to the stream, and its end, was acknowledged, or its reset was (or the stream is gone).
    func isDelivered(_ id: QUICStreamID) -> Bool {
        guard let index = streamIndex(id.rawValue) else { return true }
        return streams[index].sendState == .done
    }

    /// How many of the bytes written to a stream the server has acknowledged, up to the first that it hasn't; `nil` for one that's gone.
    func acknowledgedByteCount(of id: QUICStreamID) -> Int? { streamIndex(id.rawValue).map { Int(streams[$0].send.base) } }

    /// Keeps the server from opening another stream in this one's place, though it may be over, until ``releasePlace(of:)``.
    ///
    /// For a program that takes the server's streams one by one: those that wait for it would be without number otherwise, as a stream that brought all it has is over.
    mutating func holdPlace(of id: QUICStreamID) { heldPlaces[id.isBidirectional ? 0 : 1] &+= 1 }

    /// Ends what ``holdPlace(of:)`` began, once for each call of it.
    mutating func releasePlace(of id: QUICStreamID) {
        let direction = id.isBidirectional ? 0 : 1
        precondition(heldPlaces[direction] > 0, "A place that wasn't held")
        heldPlaces[direction] &-= 1
        raiseStreamLimit(direction)
    }

    /// Whether something written to the stream is still to be sent, for the first time or again: the network or the server has had no room for it.
    func hasUnsentData(on id: QUICStreamID) -> Bool {
        guard let index = streamIndex(id.rawValue) else { return false }
        return streams[index].send.next < streams[index].send.end || !streams[index].send.lost.isEmpty
    }

    /// Gives up sending on a stream: what wasn't sent, or got lost, never will be, but for what ``keepReliable(first:on:)`` keeps.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - code: The application protocol's code.
    /// - Returns: The stream's final size, which counts against QUIC's limits and those of a protocol above it: the bytes sent, or that are still to arrive, if that's
    ///   more. Nil if there's nothing to reset: all of it had arrived, it never sent, or it's over. (Of a stream reset as early data, if the server doesn't take that:
    ///   only what's still to arrive.)
    @discardableResult
    mutating func reset(_ id: QUICStreamID, code: UInt64) -> UInt64? {
        guard let index = streamIndex(id.rawValue), streams[index].sendState != .done else { return nil }
        resetSending(index, code: min(code, QUICVarint.maxValue))
        return streams[index].resetSize
    }

    /// Has the first bytes of a stream arrive whatever becomes of it: any reset from now on leaves them, the one that answers the server's STOP_SENDING too. It's for
    /// what says whose stream it is, as WebTransport's header does. Say it once that's written.
    ///
    /// Without ``supportsReliableReset`` a reset is as plain as ever.
    ///
    /// - Parameters:
    ///   - byteCount: How many of the stream's bytes, from its first on.
    ///   - id: The stream.
    mutating func keepReliable(first byteCount: Int, on id: QUICStreamID) {
        guard let index = streamIndex(id.rawValue) else { return }
        streams[index].keptSize = UInt64(max(0, byteCount))
    }

    /// Has a stream go before the others whenever it has something to send: one that the others depend on, as an HTTP/3 control stream or a WebTransport session's
    /// own. It takes all the room there is for streams until it has nothing more, so it isn't for one with much to send. Of several, the last to have something goes first.
    ///
    /// (Datagrams have their share of packets nonetheless.)
    mutating func prioritize(_ id: QUICStreamID) {
        guard let index = streamIndex(id.rawValue) else { return }
        streams[index].queues.insert(.front)
        let place = UInt32(truncatingIfNeeded: index)
        if streams[index].queues.contains(.data) { dataQueue.moveToFront(place) }
        if streams[index].queues.contains(.blocked) { blockedQueue.moveToFront(place) }
    }

    /// Gives up sending on a stream, but for its first bytes, which still arrive (RESET_STREAM_AT, draft-ietf-quic-reliable-stream-reset-11): the server reads them, and
    /// then that the stream was reset. Without ``supportsReliableReset`` it's a plain ``reset(_:code:)``.
    ///
    /// Again with less, or a plain reset, lets go of more of them; with more it does nothing, and the code stays the first one.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - code: The application protocol's code.
    ///   - byteCount: How many of the bytes written have to arrive, from the stream's first on, sent already or not. (More than were written is all of them; less than
    ///     ``keepReliable(first:on:)`` keeps is as many as that.)
    /// - Returns: The stream's final size, as ``reset(_:code:)``.
    @discardableResult
    mutating func reset(_ id: QUICStreamID, code: UInt64, delivering byteCount: Int) -> UInt64? {
        guard let index = streamIndex(id.rawValue), streams[index].sendState != .done else { return nil }
        resetSending(index, code: min(code, QUICVarint.maxValue), reliableSize: UInt64(max(0, byteCount)))
        return streams[index].resetSize
    }

    /// Whether ``reset(_:code:delivering:)`` can have bytes arrive: ``QUICConfiguration/reliableResets`` asks for it, and the server offers it too.
    var supportsReliableReset: Bool { !configuration.reliableResets.isEmpty && peerParameters.allowsResetStreamAt }

    /// Asks the server to stop sending on a stream, and drops what it sent: no more events come for reading it.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - code: The application protocol's code.
    /// - Returns: The stream's final size, if it's known: how many bytes the server counts as sent on it. Otherwise ``QUICEvent/streamDiscarded(_:finalSize:)`` says it.
    @discardableResult
    mutating func stopReceiving(_ id: QUICStreamID, code: UInt64) -> UInt64? {
        guard let index = streamIndex(id.rawValue) else { return nil }
        let finalSize = streams[index].finalSize
        switch streams[index].receiveState {
        case .open:
            discardReceived(index)
            if finalSize != nil {
                // Its end is known: there's nothing to wait for.
                streams[index].receiveState = .done
                removeIfDone(index)
                return finalSize
            }
            streams[index].receiveState = .stopped
            streams[index].stopCode = min(code, QUICVarint.maxValue)
            streams[index].isStopPending = true
            queueControl(index)
        case .finished, .resetting, .reset:
            discardReceived(index)
            streams[index].receiveState = .done
            removeIfDone(index)
            return finalSize
        case .stopped, .done: break
        }
        return nil
    }

    /// Gives up on a stream, both ways. The size of what the server sent comes with ``QUICEvent/streamDiscarded(_:finalSize:)``, known already or not.
    ///
    /// - Returns: This side's final size, as ``reset(_:code:)``.
    @discardableResult
    mutating func cancel(_ id: QUICStreamID, code: UInt64) -> UInt64? {
        let size = reset(id, code: code)
        if let received = stopReceiving(id, code: code) { events.append(.streamDiscarded(id, finalSize: received)) }
        return size
    }

    /// The next bytes of a stream, to be read where they are; then ``consume(_:from:now:)`` them. Empty when there are none.
    ///
    /// They're in a ring: where it wraps, a second call after consuming the first bytes has the rest.
    @inline(__always) @_lifetime(borrow self)
    func readableBytes(of id: QUICStreamID) -> RawSpan {
        guard let index = streamIndex(id.rawValue) else { return RawSpan() }
        // Unsafe: a span made again from its address with a lifetime set by hand, since a borrow of an array's element
        // can't be returned. Safe: the bytes are in the stream's ring, which only a mutation of the connection writes to
        // or frees, and the borrow excludes one.
        let bytes = unsafe streams[index].receive.readableRegion
        return unsafe _overrideLifetime(RawSpan(_unsafeBytes: bytes), borrowing: self)
    }

    /// Reads a stream: `body` gets its next bytes where they are, and says how many it's done with, which are dropped as
    /// ``consume(_:from:now:)`` does. Call it until it returns 0: the bytes are in a ring, and come in two pieces where it wraps.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - body: Reads the bytes, never none, and returns how many it used.
    /// - Returns: What `body` did, or 0 without calling it if there's nothing to read.
    /// - Throws: What `body` throws: nothing is dropped then.
    @inline(__always)
    mutating func read<E: Error>(from id: QUICStreamID, _ body: (RawSpan) throws(E) -> Int) throws(E) -> Int {
        guard let index = streamIndex(id.rawValue), streams[index].receive.readableByteCount > 0 else { return 0 }
        // Unsafe: a span made from an address. Safe: the bytes are in the stream's ring, and nothing changes the connection
        // during `body`.
        let count = try body(unsafe RawSpan(_unsafeBytes: streams[index].receive.readableRegion))
        consume(count, from: id)
        return count
    }

    /// The bytes of a stream that can be read, wrapped or not.
    func readableByteCount(of id: QUICStreamID) -> Int {
        guard let index = streamIndex(id.rawValue) else { return 0 }
        return streams[index].receive.readableByteCount
    }

    /// Drops the first `count` of a stream's readable bytes, and lets the server send as many more.
    ///
    /// If the server has reset the stream since the bytes were looked at, those that are gone aren't counted, and it does nothing for one that's over.
    ///
    /// - Parameters:
    ///   - count: How many.
    ///   - id: The stream.
    ///   - now: The time, by which it's measured what the path holds (``QUICConfiguration/windowsFollowPath``). Without it, that of the last packet.
    /// - Precondition: ``readableByteCount(of:)`` was at least `count`.
    mutating func consume(_ count: Int, from id: QUICStreamID, now: UInt64? = nil) {
        guard count > 0 else { return }
        guard let index = streamIndex(id.rawValue) else {
            precondition(wasOpened(id.rawValue), "Bytes consumed from a stream that never was")
            return
        }
        var count = count
        if streams[index].receiveState != .open, streams[index].receiveState != .finished {
            count = min(count, streams[index].receive.readableByteCount)
            guard count > 0 else { return }
        }
        streams[index].receive.consume(count)
        credit(UInt64(count))
        // Tell the server once a part of the window is used up, not for every packet.
        if streams[index].receiveState == .open, streams[index].finalSize == nil {
            let window = configuration.streamReceiveWindow, withheld = Int(streams[index].receive.base &+ UInt64(window) &- streams[index].receiveLimit)
            if configuration.windowsFollowPath { receiveWindow.didConsume(count, withheld: withheld, of: window, on: id.rawValue, now: now ?? lastActivity, roundTrip: recovery.minimum) }
            let credit = receiveWindow.credit(withheld: withheld, of: window)
            if credit > 0 {
                streams[index].receiveLimit &+= UInt64(credit)
                streams[index].isLimitPending = true
                queueControl(index)
            }
        }
        finishReceivingIfDone(index)
    }
}

extension QUICClientConnection {
    // MARK: - The table

    /// The place of an open stream, which it keeps while it's open.
    @inline(__always)
    func streamIndex(_ id: UInt64) -> Int? {
        // (The last one's place is never a free one's.)
        if lastStreamIndex < streamIDs.count, streamIDs[lastStreamIndex] == id { return lastStreamIndex }
        return places.place(of: id)
    }

    /// Whether a stream was opened, by either side, over or not.
    func wasOpened(_ id: UInt64) -> Bool {
        let direction = Int(id >> 1 & 1)
        return id >> 2 < (id & 1 == 0 ? opened[direction] : peerOpened[direction])
    }

    /// Adds a stream, in the place of one that's over if there's any. It has no memory for bytes until some come.
    mutating func addStream(_ stream: consuming QUICStream) {
        let id = stream.id
        if !freePlaces.isEmpty {
            let index = freePlaces.removeLast(), queues = streams[index].queues.subtracting(.front)
            streams[index] = stream // (Not changed before: that would copy it once more.)
            streams[index].queues = queues
            streamIDs[index] = id
            lastStreamIndex = index
        } else {
            lastStreamIndex = streamIDs.count
            streamIDs.append(id)
            streams.append(stream)
        }
        places.insert(id, at: lastStreamIndex)
    }

    /// Has room for `count` more bytes, or as many as the limit allows, in a ring another stream left, if there's one.
    @inline(__always)
    private mutating func makeSendingRoom(_ index: Int, for count: Int) {
        let needed = streams[index].send.missingCapacity(for: count)
        if needed > 0 { rings.keep(streams[index].send.move(to: rings.take(needed))) }
    }

    /// The same for bytes received up to `end`.
    @inline(__always)
    private mutating func makeReceivingRoom(_ index: Int, upTo end: UInt64) {
        let needed = streams[index].receive.missingCapacity(upTo: end)
        if needed > 0 { rings.keep(streams[index].receive.move(to: rings.take(needed))) }
    }

    mutating func removeIfDone(_ index: Int) {
        guard streams[index].isDone else { return }
        rings.keep(streams[index].receive.takeRing())
        receiveWindow.didEnd(streams[index].id)
        let id = streams[index].id
        places.remove(id)
        streamIDs[index] = .max
        if lastStreamIndex == index { lastStreamIndex = .max }
        freePlaces.append(index)
        if id & 1 == 1 {
            // The server may open another in its place.
            let direction = Int(id >> 1 & 1)
            peerClosed[direction] &+= 1
            raiseStreamLimit(direction)
        }
    }

    /// Lets the server open as many streams as are over; it's told once half its streams are used up.
    private mutating func raiseStreamLimit(_ direction: Int) {
        let window = UInt64(direction == 0 ? configuration.serverBidirectionalStreams : configuration.serverUnidirectionalStreams)
        let limit = peerClosed[direction] &+ window
        guard limit >= peerOpenLimit[direction] &+ heldPlaces[direction] &+ max(1, window / 2) else { return }
        peerOpenLimit[direction] = limit &- heldPlaces[direction]
        isStreamsLimitPending[direction] = true
    }

    // MARK: - Who has something to send

    /// Whether some stream may have data to send now.
    var isStreamDataPending: Bool { @inline(__always) get { !dataQueue.isEmpty || !blockedQueue.isEmpty && sent < sendLimit } }

    /// Whether some stream may have a reset, STOP_SENDING, or MAX_STREAM_DATA to send.
    var isStreamControlPending: Bool { @inline(__always) get { !controlQueue.isEmpty } }

    /// Puts a stream behind those with something for STREAM frames.
    @inline(__always)
    mutating func queueData(_ index: Int) {
        let queues = streams[index].queues
        guard !queues.contains(.data) else { return }
        streams[index].queues = queues.union(.data)
        let place = UInt32(truncatingIfNeeded: index)
        if queues.contains(.front) { dataQueue.prepend(place) } else { dataQueue.append(place) }
    }

    /// Puts it behind those that have data the connection's limit is in the way of.
    mutating func queueBlocked(_ index: Int) {
        let queues = streams[index].queues
        guard !queues.contains(.blocked) else { return }
        streams[index].queues = queues.union(.blocked)
        let place = UInt32(truncatingIfNeeded: index)
        if queues.contains(.front) { blockedQueue.prepend(place) } else { blockedQueue.append(place) }
    }

    /// Puts it behind those that couldn't write for want of room in the connection's buffer.
    @inline(never)
    mutating func queueStarved(_ index: Int) {
        guard !streams[index].queues.contains(.starved) else { return }
        streams[index].queues.insert(.starved)
        starvedQueue.append(UInt32(truncatingIfNeeded: index))
    }

    /// How much the connection's buffer lets a stream write: until it keeps as much as is still free, or its least. So one stream may have half of it, and each of a hundred
    /// a hundredth, whoever writes first.
    @inline(__always)
    private func connectionRoom(_ index: Int) -> Int {
        let room = sendBufferLimit &- (written &- released), kept = streams[index].send.byteCount
        return max(0, (room &- kept) / 2, QUICConfiguration.leastStreamSendBuffer &- kept)
    }

    /// Gives a stream's sending memory away.
    private mutating func releaseSending(_ index: Int) {
        let count = streams[index].send.byteCount
        rings.keep(streams[index].send.release())
        didRelease(count)
    }

    /// The streams keep that many bytes fewer.
    @inline(__always)
    private mutating func didRelease(_ count: Int) {
        released &+= count
        if !starvedQueue.isEmpty, released >= nextWake || released == written { wakeStarved() }
    }

    /// Tells those that wait for the connection's buffer that they have room, once it's enough to be worth it.
    ///
    /// All of them are looked at, so it's only done each time an eighth of the buffer was let go of. (Or all of it: nothing would come after that.)
    @inline(never)
    private mutating func wakeStarved() {
        // (As a stream's own: it doubles with a round trip that ends with everything sent, on a way that isn't short. What the server has no room for isn't sent, and more of it
        // would only lie here.)
        if released >= sendBufferGrowth, sendBufferLimit < configuration.maximumConnectionSendBuffer, dataQueue.isEmpty, recovery.isApplicationLimited,
           written &- released &- recovery.bytesInFlight < sendBufferLimit / 8, recovery.minimum >= Pacer.shortestRoundTrip {
            sendBufferLimit = min(sendBufferLimit &* 2, configuration.maximumConnectionSendBuffer)
            sendBufferGrowth = written
        }
        nextWake = released &+ sendBufferLimit / 8
        for _ in 0..<starvedQueue.count {
            guard let place = starvedQueue.popFirst() else { return }
            let index = Int(place), isWaiting = streams[index].wantsRoom && streams[index].sendState == .open
            if isWaiting, let ring = streams[index].send.shrink() { rings.keep(ring) }
            if isWaiting, connectionRoom(index) < QUICConfiguration.leastStreamSendBuffer / 2 {
                starvedQueue.append(place)
                continue
            }
            streams[index].queues.remove(.starved)
            guard isWaiting else { continue }
            streams[index].wantsRoom = false
            events.append(.streamWritable(QUICStreamID(rawValue: streams[index].id)))
        }
    }

    /// Puts it behind those with another frame to send.
    mutating func queueControl(_ index: Int) {
        guard !streams[index].queues.contains(.control) else { return }
        streams[index].queues.insert(.control)
        controlQueue.append(UInt32(truncatingIfNeeded: index))
    }

    /// Has every stream looked at: when what held some of them back is gone.
    mutating func queueAll() {
        for index in 0..<streams.count where streamIDs[index] != .max {
            if streams[index].hasDataToSend { queueData(index) }
            if streams[index].isResetPending || streams[index].isStopPending || streams[index].isLimitPending { queueControl(index) }
        }
    }

    /// The stream a frame about receiving names, opened if it's a new one of the server's; nil if it's over.
    @inline(__always)
    mutating func receivingStream(_ id: UInt64) throws(QUICFrameFailure) -> Int? {
        if let index = streamIndex(id) {
            guard id & 3 != 2 else { throw .transport(.streamStateError) }
            lastStreamIndex = index
            return index
        }
        return try openPeerStream(id, isSending: false)
    }

    /// The same for a frame about sending.
    mutating func sendingStream(_ id: UInt64) throws(QUICFrameFailure) -> Int? {
        guard id & 3 != 3 else { throw .transport(.streamStateError) }
        if let index = streamIndex(id) { return index }
        return try openPeerStream(id, isSending: true)
    }

    @inline(never)
    private mutating func openPeerStream(_ id: UInt64, isSending: Bool) throws(QUICFrameFailure) -> Int? {
        let direction = Int(id >> 1 & 1), number = id >> 2
        guard id & 1 == 1 else {
            // This side's: over, or never opened; and the server never sends on a unidirectional one.
            guard number < opened[direction], isSending || direction == 0 else { throw .transport(.streamStateError) }
            return nil
        }
        guard number < peerOpenLimit[direction] else { throw .transport(.streamLimitError) }
        guard number >= peerOpened[direction] else { return nil }
        // Those with lower numbers are open too (RFC 9000, 3.2). (Each once, as many as the limit at a time, without memory for their bytes.)
        while peerOpened[direction] <= number {
            addStream(QUICStream(
                id: peerOpened[direction] &<< 2 | id & 3, sends: direction == 0, receives: true,
                sendLimit: direction == 0 ? peerParameters.initialMaximumStreamDataBidirectionalLocal : 0,
                receiveLimit: UInt64(configuration.streamReceiveWindow), bufferLimit: configuration.streamSendBuffer
            ))
            peerOpened[direction] &+= 1
        }
        return lastStreamIndex
    }

    // MARK: - Receiving

    /// Counts bytes as read, for the connection's flow control.
    private mutating func credit(_ count: UInt64) {
        consumed &+= count
        let window = UInt64(configuration.connectionReceiveWindow)
        if consumed &+ window &- receiveLimit >= window / 2 {
            receiveLimit = consumed &+ window
            isDataLimitPending = true
        }
    }

    /// A STREAM frame.
    @inline(__always)
    mutating func receiveStream(_ id: UInt64, offset: UInt64, _ data: RawSpan, isFinal: Bool) throws(QUICFrameFailure) {
        guard let index = try receivingStream(id) else { return }
        let count = UInt64(data.byteCount)
        guard offset <= QUICVarint.maxValue &- count else { throw .encoding }
        let end = offset &+ count
        try checkSize(index, end: end, isFinal: isFinal)
        guard streams[index].receiveState == .open else {
            try receiveLate(index, offset: offset, data)
            return
        }
        // (An empty frame may be far past a gap: it needs no room.)
        if count > 0 { makeReceivingRoom(index, upTo: end) }
        do throws(QUICTransportErrorCode) { try streams[index].receive.insert(data, at: offset) } catch { throw .transport(error) }
        let isWhole = streams[index].finalSize.map { streams[index].receive.end == $0 } ?? false
        queueReadable(index)
        if isWhole {
            streams[index].receiveState = .finished
            spaces[2].hasStreamEnded = true
            events.append(.streamFinished(QUICStreamID(rawValue: id)))
        }
    }

    @inline(__always)
    private mutating func queueReadable(_ index: Int) {
        guard streams[index].receive.readableByteCount > 0, !streams[index].isReadableQueued else { return }
        streams[index].isReadableQueued = true
        events.append(.streamReadable(QUICStreamID(rawValue: streams[index].id)))
    }

    /// STREAM data for a stream that isn't simply open.
    @inline(never)
    private mutating func receiveLate(_ index: Int, offset: UInt64, _ data: RawSpan) throws(QUICFrameFailure) {
        let end = offset &+ UInt64(data.byteCount)
        switch streams[index].receiveState {
        case .stopped:
            // Counted, not kept, and given back to the connection's window.
            discardReceived(index, upTo: end)
            if let size = streams[index].finalSize {
                streams[index].receiveState = .done
                events.append(.streamDiscarded(QUICStreamID(rawValue: streams[index].id), finalSize: size))
                removeIfDone(index)
            }
        case .resetting:
            // Only what comes before the reset is told.
            let bound = min(end, streams[index].peerReliableSize)
            guard offset < bound else { return }
            makeReceivingRoom(index, upTo: bound)
            do throws(QUICTransportErrorCode) {
                try streams[index].receive.insert(data.extracting(first: Int(bound &- offset)), at: offset)
            } catch { throw .transport(error) }
            queueReadable(index)
        case .finished:
            // Again: compared with what's there.
            do throws(QUICTransportErrorCode) { try streams[index].receive.insert(data, at: offset) } catch { throw .transport(error) }
        case .open, .reset, .done: break
        }
    }

    /// Checks the end of what a frame has against the final size and both flow-control limits, and counts what's new.
    @inline(__always)
    private mutating func checkSize(_ index: Int, end: UInt64, isFinal: Bool) throws(QUICFrameFailure) {
        let highest = streams[index].receive.highest
        if let size = streams[index].finalSize {
            guard end <= size, !isFinal || end == size else { throw .transport(.finalSizeError) }
        } else if isFinal {
            guard end >= highest else { throw .transport(.finalSizeError) }
            streams[index].finalSize = end
        }
        guard end > highest else { return }
        guard end <= streams[index].receiveLimit, end &- highest <= receiveLimit &- received else { throw .transport(.flowControlError) }
        received &+= end &- highest
    }

    /// Drops what a stream has, `end` being as far as it came, crediting the connection for it.
    private mutating func discardReceived(_ index: Int, upTo end: UInt64 = 0) {
        let before = streams[index].receive.base
        rings.keep(streams[index].receive.discard(finalSize: streams[index].finalSize ?? end))
        credit(streams[index].receive.base &- before)
    }

    /// RESET_STREAM, or RESET_STREAM_AT, whose first `reliableSize` bytes still come and are read before the reset is told.
    mutating func receiveReset(_ id: UInt64, code: UInt64, finalSize: UInt64, reliableSize: UInt64 = 0) throws(QUICFrameFailure) {
        guard let index = try receivingStream(id) else { return }
        try checkSize(index, end: finalSize, isFinal: true)
        switch streams[index].receiveState {
        case .open:
            (streams[index].peerResetCode, streams[index].peerReliableSize) = (code, reliableSize)
            streams[index].receiveState = .resetting
            streams[index].receive.cut(at: reliableSize, finalSize: finalSize)
            tellResetIfRead(index)
        case .resetting:
            guard code == streams[index].peerResetCode else { throw .transport(.streamStateError) }
            // More than before is an older frame that came late.
            guard reliableSize < streams[index].peerReliableSize else { return }
            streams[index].peerReliableSize = reliableSize
            streams[index].receive.cut(at: reliableSize, finalSize: finalSize)
            tellResetIfRead(index)
        case .stopped:
            discardReceived(index)
            streams[index].receiveState = .done
            events.append(.streamDiscarded(QUICStreamID(rawValue: id), finalSize: finalSize))
            removeIfDone(index)
        case .reset:
            // (Without the extension nothing says that the code stays the same.)
            guard code == streams[index].peerResetCode || configuration.reliableResets.isEmpty else { throw .transport(.streamStateError) }
        case .finished, .done: break // All of it is here.
        }
    }

    /// Tells a stream's reset, once the bytes that come before it were read.
    private mutating func tellResetIfRead(_ index: Int) {
        guard streams[index].receive.base >= streams[index].peerReliableSize else { return }
        discardReceived(index)
        streams[index].receiveState = .reset
        // (After the connection's end nothing more is told.)
        if isLive { events.append(.streamReset(
            QUICStreamID(rawValue: streams[index].id), code: streams[index].peerResetCode, finalSize: streams[index].finalSize ?? 0
        )) }
    }

    /// A stream read to its end, and its end reported, is over.
    mutating func finishReceivingIfDone(_ index: Int) {
        let isRead: Bool
        switch streams[index].receiveState {
        case .open: return
        case .finished: isRead = streams[index].receive.readableByteCount == 0
        case .reset: isRead = true
        case .resetting:
            tellResetIfRead(index)
            return
        case .stopped, .done: return
        }
        guard isRead, streams[index].isEndReported else { return }
        rings.keep(streams[index].receive.takeRing()) // (The other direction may go on for long.)
        streams[index].receiveState = .done
        removeIfDone(index)
    }

    // MARK: - Sending

    /// STOP_SENDING: the answer is a reset, with the same code (RFC 9000, 3.5).
    mutating func receiveStop(_ id: UInt64, code: UInt64) throws(QUICFrameFailure) {
        guard let index = try sendingStream(id), streams[index].sendsData else { return }
        let isNew = streams[index].sendState != .reset, size = streams[index].resetSize
        resetSending(index, code: code)
        // (Reset here before, its caller knows; but not that it ends sooner.)
        if isNew || streams[index].resetSize < size {
            events.append(.streamStopped(QUICStreamID(rawValue: id), code: code, finalSize: streams[index].resetSize))
        }
    }

    /// Resets a stream, or lets go of more of one that was reset.
    mutating func resetSending(_ index: Int, code: UInt64, reliableSize: UInt64 = 0) {
        let reliableSize = supportsReliableReset ? max(reliableSize, streams[index].keptSize) : 0
        switch streams[index].sendState {
        case .open, .finished:
            streams[index].sendState = .reset
            streams[index].resetCode = code
            streams[index].isEndPending = false
            streams[index].wantsRoom = false
        case .reset: guard reliableSize < streams[index].reliableSize else { return }
        case .done: return
        }
        let size = min(reliableSize, streams[index].send.end)
        streams[index].reliableSize = size
        // Where the data ends that was sent, or will be. (If the server knows it, by a reset before this one or the stream's end, it's what it was: everything
        // up to there was sent.)
        streams[index].resetSize = max(streams[index].send.next, size)
        if size == 0 {
            releaseSending(index)
        } else {
            let count = streams[index].send.byteCount
            streams[index].send.cut(at: size)
            didRelease(count &- streams[index].send.byteCount)
            queueData(index)
        }
        streams[index].isResetPending = true
        streams[index].isResetAcknowledged = false
        queueControl(index)
    }

    /// Whether a stream's reset can be said now. One with bytes to deliver waits until they were sent once: its final size, which counts against the server's limits,
    /// is within them then. And it isn't said in early data.
    func isResetReady(_ index: Int) -> Bool {
        guard streams[index].sendState == .reset, streams[index].isResetPending, !streams[index].isResetAcknowledged else { return false }
        return streams[index].reliableSize == 0 || !isEarly && streams[index].send.next >= streams[index].resetSize
    }

    /// A RESET_STREAM or RESET_STREAM_AT arrived: the last one, unless less was to arrive since.
    mutating func resetArrived(_ frame: SentFrame) {
        guard let index = streamIndex(frame.stream), streams[index].sendState == .reset, frame.offset == streams[index].reliableSize else { return }
        streams[index].isResetAcknowledged = true
        finishResetIfDone(index)
    }

    private mutating func finishResetIfDone(_ index: Int) {
        guard streams[index].isResetAcknowledged, streams[index].reliableSize == 0 || streams[index].send.isAcknowledged else { return }
        releaseSending(index)
        streams[index].sendState = .done
        removeIfDone(index)
    }

    @inline(__always)
    private mutating func acknowledge(_ index: Int, _ range: Range<UInt64>) {
        let count = streams[index].send.byteCount
        streams[index].send.acknowledge(range)
        didRelease(count &- streams[index].send.byteCount)
    }

    /// A STREAM frame of this side's arrived.
    mutating func streamDataArrived(_ frame: SentFrame) {
        guard let index = streamIndex(frame.stream) else { return }
        guard streams[index].sendState == .open || streams[index].sendState == .finished else {
            if streams[index].sendsData { // Reset, but for its first bytes.
                acknowledge(index, frame.range)
                finishResetIfDone(index)
            }
            return
        }
        acknowledge(index, frame.range)
        if frame.isFinal {
            streams[index].isEndAcknowledged = true
            streams[index].isEndPending = false
        }
        if streams[index].isEndAcknowledged, streams[index].send.isAcknowledged {
            streams[index].sendState = .done
            releaseSending(index)
            removeIfDone(index)
        } else if streams[index].wantsRoom {
            // (A short way holds no more than the first buffer, however fast it is.)
            if recovery.isApplicationLimited, recovery.minimum >= Pacer.shortestRoundTrip { streams[index].send.growIfStarved(upTo: configuration.maximumStreamSendBuffer) }
            guard streams[index].send.freeByteCount >= max(1, streams[index].send.limit / 4) else { return }
            // (One that waits for the connection's buffer is told by `wakeStarved`, when there's room worth it; unless it keeps nothing, and others may keep all for long.)
            guard !streams[index].queues.contains(.starved) || streams[index].send.byteCount == 0 else { return }
            streams[index].wantsRoom = false
            events.append(.streamWritable(QUICStreamID(rawValue: frame.stream)))
        }
    }
}
