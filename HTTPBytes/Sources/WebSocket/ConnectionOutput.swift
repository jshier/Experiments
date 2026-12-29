import Bytes
import HTTPBytes

public extension WebSocketConnection {
    // MARK: - Messages

    /// Whether a whole message can be queued now: this end hasn't sent a Close, and isn't within a message in fragments.
    @inline(__always)
    var canSendMessage: Bool { sending == .ready }

    /// Queues a message in one frame: its payload is copied, and masked if this is a client.
    ///
    /// - Parameters:
    ///   - payload: The message. Text must be UTF-8 (RFC 6455 §8.1: the peer ends the connection otherwise), which isn't checked: ``send(_:)`` takes text that is.
    ///   - isCompressed: Whether it was compressed by the extension agreed (``WebSocketOptions/allowsCompressedMessages``).
    /// - Throws: ``WebSocketSendError``; then nothing was queued.
    mutating func send(_ payload: RawSpan, as kind: WebSocketMessageKind, isCompressed: Bool = false) throws(WebSocketSendError) {
        // What most messages are: one path without a call, and so without registers saved, or a stack. Its header is one word.
        // (The tests are the same that `append` makes, and so made once. As one sign bit they aren't, which costs more than the branches.)
        let count = payload.byteCount
        if sending == .ready, !isCompressed, idleFrames.count == 0, count < 126, output.freeCapacity &- 16 >= count {
            let start = UInt64(truncatingIfNeeded: count) &<< 8 | UInt64(0x80 | kind.rawValue)
            // (Only a client has keys.)
            if !keys.isEmpty {
                // Unsafe: a key taken without looking. Safe: there is one.
                let key = unsafe keys.takeFirst()
                return output.append(header: UInt128(UInt64(key) &<< 16 | 0x8000 | start), byteCount: 6, copying: payload, xoringRepeating: key)
            }
            if role == .server { return output.append(header: UInt128(start), byteCount: 2, copying: payload) }
        }
        try sendLonger(payload, as: kind, isCompressed: isCompressed)
    }

    /// Queues a message of text.
    mutating func send(_ text: UTF8Span) throws(WebSocketSendError) { try send(text.span.bytes, as: .text) }

    /// Queues a message of text.
    mutating func send(_ text: String) throws(WebSocketSendError) { try send(text.utf8Span) }

    /// Queues the next bytes of a message whose length isn't known, or that others shouldn't wait for, as a frame of its own (RFC 6455 §5.4). Pings and pongs go
    /// between, other messages don't.
    ///
    /// - Parameters:
    ///   - kind: The message's: the same for all its fragments, checked.
    ///   - isLast: Whether the message ends with them. (There may be none.)
    ///   - isCompressed: Whether the message was compressed; looked at with its first fragment.
    mutating func sendFragment(_ payload: RawSpan, as kind: WebSocketMessageKind, isLast: Bool, isCompressed: Bool = false) throws(WebSocketSendError) {
        try append(beginFragment(as: kind, isLast: isLast, isCompressed: isCompressed), payload)
        if idleFrames.count != 0 { forgiveIdleFrames(for: payload.byteCount) }
    }

    /// Queues a frame whose payload stays where the caller has it, to be sent from there where the queue's ``segment(at:)``s have room for it: for a server's large
    /// payloads (a client's are masked, and so copied). The bytes must stay until ``didSend(_:)`` has counted them.
    ///
    /// - Parameters:
    ///   - isLast: Whether the message ends with the frame. One that begins and ends with it is whole.
    /// - Returns: Whether there was room in the queue, which holds 16 such payloads: if not, nothing was queued, and some must be sent first.
    /// - Precondition: The connection is a server's.
    mutating func sendInPlace(byteCount: Int, as kind: WebSocketMessageKind, isLast: Bool = true, isCompressed: Bool = false) throws(WebSocketSendError) -> Bool {
        precondition(role == .server, "a client's payloads are masked, and so copied")
        precondition(byteCount >= 0, "sending a negative number of bytes")
        guard spliceCount < Self.maximumSpliceCount || sending == .closed else { return false }
        try appendHeader(beginFragment(as: kind, isLast: isLast, isCompressed: isCompressed), byteCount: byteCount)
        let own = output.unreadByteCount &- splicedOwnByteCount
        if splices.isEmpty { splices = UniqueArray(repeating: Splice(), count: Self.maximumSpliceCount) }
        splices[(firstSplice &+ spliceCount) & 15] = Splice(ownByteCount: own, callerByteCount: byteCount)
        spliceCount &+= 1
        splicedOwnByteCount &+= own
        splicedCallerByteCount &+= byteCount
        if idleFrames.count != 0 { forgiveIdleFrames(for: byteCount) }
        return true
    }

    // MARK: - Control frames

    /// Queues a ping, which the peer answers with a pong of the same bytes.
    ///
    /// - Parameter payload: At most 125 bytes: checked.
    mutating func sendPing(_ payload: RawSpan = RawSpan()) throws(WebSocketSendError) {
        try sendControl(0x89, payload)
        awaitedPongCount &+= 1
    }

    /// Answers the ping at hand, if ``WebSocketOptions/answersPings`` is off: with its bytes, and once an earlier answer has been sent, as those that need no call are.
    ///
    /// - Precondition: The last event was ``WebSocketEvent/ping``: the bytes are gone with the next call of `next(in:)`.
    mutating func answerPing() throws(WebSocketSendError) {
        precondition(controlOpcode == 9 && phase != .control, "no ping at hand")
        guard sending != .closed else { throw .closing }
        queuePong()
    }

    /// Queues a pong nobody asked for (RFC 6455 §5.5.3): ``answerPing()`` answers one.
    ///
    /// - Parameter payload: At most 125 bytes: checked.
    mutating func sendPong(_ payload: RawSpan) throws(WebSocketSendError) { try sendControl(0x8A, payload) }

    /// Queues a Close frame, after which nothing else can be sent. Messages may still come until the peer's does. Nothing happens if one was sent already.
    ///
    /// - Parameters:
    ///   - code: Why, or `nil` to say nothing. One that may be sent (``WebSocketCloseCode/isSendable``): checked.
    ///   - reason: Why, in UTF-8, for whoever reads the peer's logs: cut to 123 bytes, at a character. Left out without a code.
    mutating func close(_ code: WebSocketCloseCode? = .normal, reason: RawSpan = RawSpan()) {
        precondition(code?.isSendable ?? true, "a code that no Close frame may have")
        queueClose(code, reason: reason)
    }

    /// Whether a Close frame was queued, or sent.
    var hasSentClose: Bool { sending == .closed }

    // MARK: - Output

    /// Whether anything waits to be sent. Look again after ``didSend(_:)``, which may queue the answer to a ping.
    var hasOutput: Bool { !output.isEmpty || spliceCount > 0 }

    /// How many bytes wait to be sent, the caller's among them.
    var outputByteCount: Int { output.unreadByteCount &+ splicedCallerByteCount }

    /// The memory its queue holds, in bytes (`ByteBuffer.heldByteCount`): ``releaseMemory()`` gives it back when it's empty.
    var outputHeldByteCount: Int { output.heldByteCount }

    /// How many segments wait to be sent.
    var segmentCount: Int { spliceCount &+ (output.unreadByteCount > splicedOwnByteCount ? 1 : 0) }

    /// Segment `index` of those to send, in order: its bytes, then as many of the caller's.
    @_lifetime(borrow self)
    func segment(at index: Int) -> WebSocketOutputSegment {
        precondition(index >= 0 && index < segmentCount, "a segment that isn't there")
        var start = 0
        for earlier in 0..<Swift.min(index, spliceCount) { start &+= splices[(firstSplice &+ earlier) & 15].ownByteCount }
        guard index < spliceCount else { return WebSocketOutputSegment(bytes: output.unread.extracting(start...), callerByteCount: 0) }
        let splice = splices[(firstSplice &+ index) & 15]
        return WebSocketOutputSegment(bytes: output.unread.extracting(start..<start &+ splice.ownByteCount), callerByteCount: splice.callerByteCount)
    }

    /// Counts `byteCount` bytes, from the first segment on, as sent. If a pong was among them, and another ping has come since, that one's answer is queued now: there may be
    /// output again though all of it was sent.
    ///
    /// - Returns: How many of them were the caller's.
    @discardableResult
    mutating func didSend(_ byteCount: Int) -> Int {
        precondition(byteCount >= 0, "sent a negative number of bytes")
        var left = byteCount, callers = 0
        while spliceCount > 0 {
            var splice = splices[firstSplice]
            let own = Swift.min(left, splice.ownByteCount)
            output.consume(own)
            splicedOwnByteCount &-= own
            splice.ownByteCount &-= own
            left &-= own
            let payload = splice.ownByteCount == 0 ? Swift.min(left, splice.callerByteCount) : 0
            splice.callerByteCount &-= payload
            splicedCallerByteCount &-= payload
            callers &+= payload
            left &-= payload
            splices[firstSplice] = splice
            guard splice.ownByteCount == 0, splice.callerByteCount == 0 else { break }
            firstSplice = (firstSplice &+ 1) & 15
            spliceCount &-= 1
        }
        precondition(left == 0 || spliceCount == 0, "sent more than there was")
        output.consume(left)
        if pongEnd > 0 {
            pongEnd = Swift.max(0, pongEnd &- byteCount)
            if pongEnd == 0, waitingPongCount >= 0 { sendWaitingPong() }
        }
        return callers
    }

    /// Gives memory back, for a connection that will be idle: a client's keys, and what the queue has if nothing waits in it. What's needed is made again.
    mutating func releaseMemory() {
        if output.isEmpty { output = ByteBuffer(capacity: 0, compactingBelow: 0) }
        if spliceCount == 0 {
            splices = UniqueArray()
            firstSplice = 0
        }
        if waitingPongCount < 0 { waitingPong = UniqueArray() }
        keys.removeAll()
    }
}

extension WebSocketConnection {
    /// Opcode and RSV1.
    @inline(__always)
    private func firstByte(_ kind: WebSocketMessageKind, isCompressed: Bool) -> UInt8 {
        guard isCompressed else { return kind.rawValue }
        precondition(options.allowsCompressedMessages, "a compressed message, without an extension agreed that allows it")
        return kind.rawValue | 0x40
    }

    /// The first byte of a message's next frame.
    private mutating func beginFragment(as kind: WebSocketMessageKind, isLast: Bool, isCompressed: Bool) throws(WebSocketSendError) -> UInt8 {
        let final: UInt8 = isLast ? 0x80 : 0, inProgress: Sending = kind == .text ? .text : .binary
        switch sending {
        case .closed: throw .closing
        case .ready:
            if !isLast { sending = inProgress }
            return final | firstByte(kind, isCompressed: isCompressed)
        case .text, .binary:
            precondition(sending == inProgress, "a message's fragments are all of its kind")
            if isLast { sending = .ready }
            return final
        }
    }

    /// ``send(_:as:isCompressed:)`` for 126 to 65,535 bytes: the same path with a longer header, which is one word too.
    @inline(never)
    private mutating func sendLonger(_ payload: RawSpan, as kind: WebSocketMessageKind, isCompressed: Bool) throws(WebSocketSendError) {
        let count = payload.byteCount
        if sending == .ready, !isCompressed, idleFrames.count == 0, count >= 126, count <= 0xFFFF, output.freeCapacity &- 16 >= count {
            let start = UInt64(UInt16(truncatingIfNeeded: count).byteSwapped) &<< 16 | 126 &<< 8 | UInt64(0x80 | kind.rawValue)
            if !keys.isEmpty {
                // Unsafe: a key taken without looking. Safe: there is one.
                let key = unsafe keys.takeFirst()
                return output.append(header: UInt128(UInt64(key) &<< 32 | 0x8000 | start), byteCount: 8, copying: payload, xoringRepeating: key)
            }
            if role == .server { return output.append(header: UInt128(start), byteCount: 4, copying: payload) }
        }
        try sendAnyway(payload, as: kind, isCompressed: isCompressed)
    }

    /// The same for whatever is unusual: an error, a compressed message, pings to forgive, a very long one, no room, no key.
    @inline(never)
    private mutating func sendAnyway(_ payload: RawSpan, as kind: WebSocketMessageKind, isCompressed: Bool) throws(WebSocketSendError) {
        guard sending == .ready else { throw sending == .closed ? .closing : .unfinishedMessage }
        append(0x80 | firstByte(kind, isCompressed: isCompressed), payload)
        if idleFrames.count != 0 { forgiveIdleFrames(for: payload.byteCount) }
    }

    /// Queues a frame.
    @inline(never)
    private mutating func append(_ first: UInt8, _ payload: RawSpan) {
        if role == .client {
            let key = keys.next()
            let (header, headerByteCount) = Self.header(UInt16(first) | 0x8000, byteCount: payload.byteCount)
            output.append(header: header | UInt128(key) &<< UInt128(headerByteCount &* 8), byteCount: headerByteCount &+ 4, copying: payload, xoringRepeating: key)
        } else {
            let (header, headerByteCount) = Self.header(UInt16(first), byteCount: payload.byteCount)
            output.append(header: header, byteCount: headerByteCount, copying: payload)
        }
    }

    private mutating func appendHeader(_ first: UInt8, byteCount: Int) {
        let (header, headerByteCount) = Self.header(UInt16(first), byteCount: byteCount)
        output.append(header: header, byteCount: headerByteCount, copying: RawSpan())
    }

    /// A header without its mask (RFC 6455 §5.2), the first byte lowest, and how many bytes it has: 2, 4, or 10.
    ///
    /// - Parameter first: The first byte, and 0x8000 if there's a mask: the second's bit.
    @inline(__always)
    private static func header(_ first: UInt16, byteCount: Int) -> (UInt128, Int) {
        if byteCount < 126 { return (UInt128(first | UInt16(truncatingIfNeeded: byteCount) &<< 8), 2) }
        if byteCount <= 0xFFFF {
            return (UInt128(UInt32(first | 126 &<< 8) | UInt32(UInt16(truncatingIfNeeded: byteCount).byteSwapped) &<< 16), 4)
        }
        return (UInt128(first | 127 &<< 8) | UInt128(UInt64(byteCount).byteSwapped) &<< 16, 10)
    }

    private mutating func sendControl(_ first: UInt8, _ payload: RawSpan) throws(WebSocketSendError) {
        precondition(payload.byteCount <= 125, "a control frame has at most 125 bytes")
        guard sending != .closed else { throw .closing }
        append(first, payload)
    }

    /// A Close frame, unless there was one.
    mutating func queueClose(_ code: WebSocketCloseCode?, reason: RawSpan) {
        guard sending != .closed else { return }
        sending = .closed
        waitingPongCount = -1
        guard let code else { return append(0x88, RawSpan()) }
        var payload = InlineArray<125, UInt8>(repeating: 0)
        payload[0] = UInt8(truncatingIfNeeded: code.rawValue &>> 8)
        payload[1] = UInt8(truncatingIfNeeded: code.rawValue)
        let count = reason.extracting(..<Swift.min(reason.byteCount, 123)).utf8ValidPrefixByteCount
        for index in 0..<count { payload[index &+ 2] = reason.byte(at: index) }
        append(0x88, payload.span.bytes.extracting(..<(count &+ 2)))
    }

    /// Queues the answer to the ping at hand; or, while many answers are still to be sent, keeps its bytes: one that was kept is replaced (RFC 6455 §5.5.3), so that a peer that
    /// pings and doesn't read costs little memory.
    mutating func queuePong() {
        guard sending != .closed else { return }
        // (An unsent pong isn't overtaken: while one waits, the next waits in its place.)
        if pongEnd == 0 { unsentPongByteCount = 0 }
        guard unsentPongByteCount < Self.largestUnsentPongs, waitingPongCount < 0 else {
            if waitingPong.isEmpty { waitingPong = UniqueArray(repeating: 0, count: control.count) }
            for index in 0..<controlCount { waitingPong[index] = control[index] }
            waitingPongCount = controlCount
            return
        }
        let payload = control
        append(0x8A, payload.span.bytes.extracting(..<controlCount))
        unsentPongByteCount &+= controlCount &+ 2
        pongEnd = outputByteCount
    }

    private mutating func sendWaitingPong() {
        var payload = InlineArray<128, UInt8>(repeating: 0)
        for index in 0..<waitingPongCount { payload[index] = waitingPong[index] }
        append(0x8A, payload.span.bytes.extracting(..<waitingPongCount))
        unsentPongByteCount = waitingPongCount &+ 2
        waitingPongCount = -1
        pongEnd = outputByteCount
    }
}
