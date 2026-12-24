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
    /// - Returns: The bytes taken: fewer than given when the buffer is full, and a `.streamWritable` event follows once
    ///   a quarter of it is free. 0 on a stream that can't be written any more.
    mutating func write(_ bytes: RawSpan, to id: QUICStreamID) -> Int {
        guard isLive, let index = streamIndex(id.rawValue), streams[index].sendState == .open else { return 0 }
        let count = streams[index].send.append(bytes)
        if count > 0 { isStreamDataPending = true }
        if count < bytes.byteCount { streams[index].wantsRoom = true }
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
        guard streams[index].send.freeByteCount > 0 else {
            streams[index].wantsRoom = true
            return 0
        }
        let count = try streams[index].send.append(upTo: byteCount, body)
        if count > 0 { isStreamDataPending = true }
        return count
    }

    /// Ends a stream's sending side: the server sees the end after what was written.
    mutating func finish(_ id: QUICStreamID) {
        guard let index = streamIndex(id.rawValue), streams[index].sendState == .open else { return }
        streams[index].sendState = .finished
        streams[index].isEndPending = true
        isStreamDataPending = true
    }

    /// Whether everything written to the stream, and its end, was acknowledged (or the stream is gone).
    func isDelivered(_ id: QUICStreamID) -> Bool {
        guard let index = streamIndex(id.rawValue) else { return true }
        return streams[index].sendState == .done
    }

    /// Gives up sending on a stream: what wasn't sent, or got lost, never will be.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - code: The application protocol's code.
    mutating func reset(_ id: QUICStreamID, code: UInt64) {
        guard let index = streamIndex(id.rawValue) else { return }
        resetSending(index, code: min(code, QUICVarint.maxValue))
    }

    /// Asks the server to stop sending on a stream, and drops what it sent: no more events come for reading it.
    ///
    /// - Parameters:
    ///   - id: The stream.
    ///   - code: The application protocol's code.
    mutating func stopReceiving(_ id: QUICStreamID, code: UInt64) {
        guard let index = streamIndex(id.rawValue) else { return }
        switch streams[index].receiveState {
        case .open:
            discardReceived(index)
            if streams[index].finalSize != nil {
                // Its end is known: there's nothing to wait for.
                streams[index].receiveState = .done
                removeIfDone(index)
                return
            }
            streams[index].receiveState = .stopped
            streams[index].stopCode = min(code, QUICVarint.maxValue)
            streams[index].isStopPending = true
            isStreamControlPending = true
        case .finished, .reset:
            discardReceived(index)
            streams[index].receiveState = .done
            removeIfDone(index)
        case .stopped, .done: break
        }
    }

    /// Gives up on a stream, both ways.
    mutating func cancel(_ id: QUICStreamID, code: UInt64) {
        reset(id, code: code)
        stopReceiving(id, code: code)
    }

    /// The next bytes of a stream, to be read where they are; then ``consume(_:from:)`` them. Empty when there are none.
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
    /// ``consume(_:from:)`` does. Call it until it returns 0: the bytes are in a ring, and come in two pieces where it wraps.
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
    /// - Precondition: ``readableByteCount(of:)`` is at least `count`.
    mutating func consume(_ count: Int, from id: QUICStreamID) {
        guard count > 0 else { return }
        guard let index = streamIndex(id.rawValue) else { preconditionFailure("Bytes consumed from a stream that has none") }
        streams[index].receive.consume(count)
        credit(UInt64(count))
        // Tell the server once half the window is used up, not for every packet.
        let window = UInt64(configuration.streamReceiveWindow)
        if streams[index].receiveState == .open, streams[index].finalSize == nil,
           streams[index].receive.base &+ window &- streams[index].receiveLimit >= window / 2 {
            streams[index].receiveLimit = streams[index].receive.base &+ window
            streams[index].isLimitPending = true
            isStreamControlPending = true
        }
        finishReceivingIfDone(index)
    }
}

extension QUICClientConnection {
    // MARK: - The table

    /// The place of an open stream.
    @inline(__always)
    func streamIndex(_ id: UInt64) -> Int? {
        if lastStreamIndex < streamIDs.count, streamIDs[lastStreamIndex] == id { return lastStreamIndex }
        return streamIDs.firstIndex(of: id)
    }

    mutating func addStream(_ stream: consuming QUICStream) {
        if stream.receiveState == .open, let ring = takeSpareRing() { stream.receive.use(ring) }
        if stream.sendState == .open, let ring = takeSpareRing() { stream.send.use(ring) }
        lastStreamIndex = streamIDs.count
        streamIDs.append(stream.id)
        streams.append(stream)
    }

    /// Keeps a stream's memory for the next one's, unless it's much, or there's enough.
    private mutating func keep(_ ring: StreamRing) {
        guard ring.capacity > 0, ring.capacity <= 1 << 18, spareByteCount &+ ring.capacity <= Self.maximumSpareByteCount else { return }
        spareByteCount &+= ring.capacity
        spareRings.append(ring)
    }

    /// Enough for a hundred small requests at a time and their responses.
    private static var maximumSpareByteCount: Int { 4 << 20 }

    private mutating func takeSpareRing() -> StreamRing? {
        guard let ring = spareRings.popLast() else { return nil }
        spareByteCount &-= ring.capacity
        return ring
    }

    mutating func removeIfDone(_ index: Int) {
        guard streams[index].isDone else { return }
        keep(streams[index].receive.takeRing())
        let id = streams[index].id
        // (The last one goes in its place: moving a hundred down for each that ends was most of a small request's work here.)
        let last = streamIDs.count &- 1
        if index < last {
            streams.swapAt(index, last)
            streamIDs.swapAt(index, last)
        }
        _ = streams.removeLast()
        streamIDs.removeLast()
        if id & 1 == 1 {
            // The server may open another in its place; it's told once half its streams are used up.
            let direction = Int(id >> 1 & 1)
            let window = UInt64(direction == 0 ? configuration.serverBidirectionalStreams : configuration.serverUnidirectionalStreams)
            peerClosed[direction] &+= 1
            if peerClosed[direction] &+ window &- peerOpenLimit[direction] >= max(1, window / 2) {
                peerOpenLimit[direction] = peerClosed[direction] &+ window
                isStreamsLimitPending[direction] = true
            }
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
        // Those with lower numbers are open too (RFC 9000, 3.2).
        while peerOpened[direction] <= number {
            addStream(QUICStream(
                id: peerOpened[direction] &<< 2 | id & 3, sends: direction == 0, receives: true,
                sendLimit: direction == 0 ? peerParameters.initialMaximumStreamDataBidirectionalLocal : 0,
                receiveLimit: UInt64(configuration.streamReceiveWindow), bufferLimit: configuration.streamSendBuffer
            ))
            peerOpened[direction] &+= 1
        }
        return streamIDs.count &- 1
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
        if streams[index].receiveState == .stopped {
            // Counted, not kept, and given back to the connection's window.
            discardReceived(index, upTo: end)
            if streams[index].finalSize != nil {
                streams[index].receiveState = .done
                removeIfDone(index)
            }
            return
        }
        do throws(QUICTransportErrorCode) { try streams[index].receive.insert(data, at: offset) } catch { throw .transport(error) }
        if streams[index].receiveState == .open {
            let isWhole = streams[index].finalSize.map { streams[index].receive.end == $0 } ?? false
            if streams[index].receive.readableByteCount > 0, !streams[index].isReadableQueued {
                streams[index].isReadableQueued = true
                events.append(.streamReadable(QUICStreamID(rawValue: id)))
            }
            if isWhole {
                streams[index].receiveState = .finished
                spaces[2].hasStreamEnded = true
                events.append(.streamFinished(QUICStreamID(rawValue: id)))
            }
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
        streams[index].receive.discard(finalSize: streams[index].finalSize ?? end)
        credit(streams[index].receive.base &- before)
    }

    /// RESET_STREAM.
    mutating func receiveReset(_ id: UInt64, code: UInt64, finalSize: UInt64) throws(QUICFrameFailure) {
        guard let index = try receivingStream(id) else { return }
        try checkSize(index, end: finalSize, isFinal: true)
        switch streams[index].receiveState {
        case .open:
            discardReceived(index)
            streams[index].receiveState = .reset
            events.append(.streamReset(QUICStreamID(rawValue: id), code))
        case .stopped:
            discardReceived(index)
            streams[index].receiveState = .done
            removeIfDone(index)
        case .finished, .reset, .done: break // All of it is here, or it was reset already.
        }
    }

    /// A stream read to its end, and its end reported, is over.
    mutating func finishReceivingIfDone(_ index: Int) {
        let isRead = switch streams[index].receiveState {
        case .finished: streams[index].receive.readableByteCount == 0
        case .reset: true
        case .open, .stopped, .done: false
        }
        guard isRead, streams[index].isEndReported else { return }
        streams[index].receiveState = .done
        removeIfDone(index)
    }

    // MARK: - Sending

    /// STOP_SENDING: the answer is a reset, with the same code (RFC 9000, 3.5).
    mutating func receiveStop(_ id: UInt64, code: UInt64) throws(QUICFrameFailure) {
        guard let index = try sendingStream(id), streams[index].sendState == .open || streams[index].sendState == .finished else { return }
        events.append(.streamStopped(QUICStreamID(rawValue: id), code))
        resetSending(index, code: code)
    }

    private mutating func resetSending(_ index: Int, code: UInt64) {
        guard streams[index].sendState == .open || streams[index].sendState == .finished else { return }
        streams[index].resetCode = code
        streams[index].resetSize = streams[index].send.next
        keep(streams[index].send.release())
        streams[index].sendState = .reset
        streams[index].isEndPending = false
        streams[index].isResetPending = true
        isStreamControlPending = true
    }

    /// A STREAM frame of this side's arrived.
    mutating func streamDataArrived(_ frame: SentFrame) {
        guard let index = streamIndex(frame.stream), streams[index].sendState == .open || streams[index].sendState == .finished else { return }
        streams[index].send.acknowledge(frame.range)
        if frame.isFinal {
            streams[index].isEndAcknowledged = true
            streams[index].isEndPending = false
        }
        if streams[index].isEndAcknowledged, streams[index].send.isAcknowledged {
            streams[index].sendState = .done
            keep(streams[index].send.release())
            removeIfDone(index)
        } else if streams[index].wantsRoom {
            // (A short way holds no more than the first buffer, however fast it is.)
            if recovery.isApplicationLimited, recovery.minimum >= Pacer.shortestRoundTrip { streams[index].send.growIfStarved(upTo: configuration.maximumStreamSendBuffer) }
            guard streams[index].send.freeByteCount >= max(1, streams[index].send.limit / 4) else { return }
            streams[index].wantsRoom = false
            events.append(.streamWritable(QUICStreamID(rawValue: frame.stream)))
        }
    }
}
