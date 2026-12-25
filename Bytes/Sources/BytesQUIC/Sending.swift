import Bytes
import BytesCrypto

// Datagrams out: which packets, what's in them, their protection.

public extension QUICClientConnection {
    /// Writes the next datagram to send, if there's one now. Call it until there's none after every other call.
    ///
    /// - Parameters:
    ///   - buffer: Room for the datagram: ``QUICConfiguration/maximumDatagramByteCount`` bytes. Less, down to 1200, works,
    ///     and keeps datagrams that small.
    ///   - now: The time.
    /// - Returns: The datagram's size, or 0.
    /// - Precondition: `buffer` has at least 1200 bytes.
    mutating func nextDatagram(into buffer: inout MutableRawSpan, now: UInt64) -> Int {
        precondition(buffer.byteCount >= QUICPacket.minimumInitialDatagram, "A QUIC datagram needs 1200 bytes")
        switch state {
        case .ended: return 0
        case .closing: return isClosePending ? writeClose(into: &buffer) : 0
        case .handshaking, .established: break
        }
        // (The handshake, which is a few datagrams, isn't paced; nor is what the pace isn't for: acknowledgements and probes.)
        if isConfirmed { recovery.pacer.update(recovery.congestion, roundTrip: recovery.firstSampleTime == nil ? nil : recovery.smoothed, now: now) }
        if let count = writeSizeProbe(into: &buffer, now: now) { return count }
        // A probe for lost acknowledgements has to arrive: it isn't larger than any path carries.
        let isProbing = spaces[2].probeCount > 0
        let limit = min(buffer.byteCount, isProbing ? PathSize.base : pathSize.current)
        var written = 0, hasInitial = false
        for level in 0..<3 where wantsToSend(level, now: now) {
            // An Initial packet's datagram is padded to 1200 bytes, in its last packet.
            hasInitial = hasInitial || level == 0
            var isLast = true
            for later in (level &+ 1)..<3 where wantsToSend(later, now: now) {
                isLast = false
            }
            var rest = buffer._mutatingExtracting(written..<limit)
            // So is one that answers a path's check (RFC 9000, 8.2.2).
            let isFull = hasInitial || level == 2 && pathResponse != nil
            written &+= writePacket(
                level, into: &rest, minimum: isFull ? QUICPacket.minimumInitialDatagram &- written : 0, isLast: isLast, now: now
            )
        }
        // Writing may have found that it can't go on (keys used up).
        if state == .closing { return writeClose(into: &buffer) }
        // With nothing more to say, the window isn't what holds this side back (RFC 9002, 7.8), whether or not the pacer would let more go: after a
        // burst's last datagram it nearly never would, and nothing asks again before the acknowledgement that would then grow the window.
        recovery.isApplicationLimited = written == 0 && recovery.hasRoom && !isStreamDataPending && !hasControlFrames
        return written
    }
}

extension QUICClientConnection {
    private func wantsToSend(_ level: Int, now: UInt64) -> Bool {
        guard spaces[level].sendKeys.value != nil else { return false }
        if spaces[level].acknowledgementDeadline <= now || spaces[level].probeCount > 0 { return true }
        guard recovery.maySend else { return false }
        if spaces[level].cryptoOut.next < spaces[level].cryptoOut.end || spaces[level].cryptoOut.hasLost { return true }
        return level == 2 && hasControlFrames || level == 2 && isStreamDataPending
    }

    var hasControlFrames: Bool {
        isDataLimitPending || isStreamControlPending || isPingPending || pathResponse != nil || !retirePending.isEmpty
            || isStreamsLimitPending[0] || isStreamsLimitPending[1]
    }

    // MARK: - Packets

    /// A packet being written: what its header needs once its payload is known.
    struct Draft {
        var number: UInt64
        var numberOffset: Int
        /// Where a long header's length goes, in two bytes.
        var lengthOffset: Int?
        /// Where the payload starts.
        var payload: Int
    }

    /// Writes a packet's header, or nil if the buffer hasn't room for a packet worth sending.
    private func startPacket(_ level: Int, in output: inout MutableRawSpan) -> Draft? {
        let number = spaces[level].nextNumber
        let numberByteCount = QUICPacket.numberByteCount(number, unacknowledged: spaces[level].largestAcknowledged.map { $0 &+ 1 } ?? 0)
        // At its longest: a long header of 1 + 4 + 21 + 1 bytes, a token's length and the token, 2 and 4.
        guard output.byteCount >= 40 &+ (level == 0 ? token.count &+ 2 : 0) &+ 48 else { return nil }
        var position = 1, lengthOffset: Int?
        var first = UInt8(truncatingIfNeeded: numberByteCount &- 1)
        if level == 2, !isEarly {
            first |= 0x40 | (sendPhase ? 4 : 0)
            output.copyBytes(from: destination.bytes, toByteOffset: position)
            position &+= destination.count
        } else {
            first |= 0xC0 | (level == 0 ? QUICPacket.LongType.initial : level == 1 ? .handshake : .zeroRTT).rawValue << 4
            output.storeBytes(of: QUICPacket.version.bigEndian, toByteOffset: 1, as: UInt32.self)
            output.storeBytes(of: UInt8(destination.count), toByteOffset: 5, as: UInt8.self)
            output.copyBytes(from: destination.bytes, toByteOffset: 6)
            position = 6 &+ destination.count
            output.storeBytes(of: 0 as UInt8, toByteOffset: position, as: UInt8.self) // The client's ID: empty.
            position &+= 1
            if level == 0 {
                output.put(UInt64(token.count), &position)
                output.copyBytes(from: token.span.bytes, toByteOffset: position)
                position &+= token.count
            }
            lengthOffset = position
            position &+= 2
        }
        output.storeBytes(of: first, toByteOffset: 0, as: UInt8.self)
        // The number's low bytes, big-endian.
        output.storeBytes(of: (UInt32(truncatingIfNeeded: number) &<< UInt32(32 &- 8 &* numberByteCount)).bigEndian, toByteOffset: position, as: UInt32.self)
        return Draft(number: number, numberOffset: position, lengthOffset: lengthOffset, payload: position &+ numberByteCount)
    }

    /// Protects a packet whose payload ends at `end`, and returns its size.
    private mutating func finishPacket(_ draft: Draft, _ level: Int, in output: inout MutableRawSpan, end: Int) -> Int {
        let size = end &+ QUICPacket.tagByteCount
        if let offset = draft.lengthOffset {
            QUICVarint.quic.encode(UInt64(size &- draft.numberOffset), byteCount: 2, to: &output, at: offset)
        }
        var packet = output._mutatingExtracting(0..<size)
        let tag = withPacketParts(&packet, header: draft.payload, end: end) { header, payload, _ in
            // Whoever starts a packet has the keys.
            spaces[level].sendKeys.value!.seal(&payload, number: draft.number, header: header)
        }
        packet.storeBytes(of: tag, toByteOffset: end, as: InlineArray<16, UInt8>.self)
        let sample = draft.numberOffset &+ 4
        let mask = spaces[level].sendHeader.value!.mask(sample: packet.bytes.extracting(sample..<(sample &+ 16)))
        let first = packet.bytes.byte(at: 0) ^ (UInt8(truncatingIfNeeded: mask) & (draft.lengthOffset == nil ? 0x1F : 0x0F))
        packet.storeBytes(of: first, toByteOffset: 0, as: UInt8.self)
        let numberByteCount = draft.payload &- draft.numberOffset
        let number = UInt32(littleEndian: packet.bytes.load(fromByteOffset: draft.numberOffset, as: UInt32.self))
            ^ (UInt32(truncatingIfNeeded: mask &>> 8) & (UInt32.max &>> UInt32(32 &- 8 &* numberByteCount)))
        packet.storeBytes(of: number.littleEndian, toByteOffset: draft.numberOffset, as: UInt32.self)
        spaces[level].nextNumber &+= 1
        if level == 2, skips.isDue(spaces[2].nextNumber) {
            spaces[2].nextNumber = skips.skip(spaces[2].nextNumber, acknowledged: spaces[2].largestAcknowledged)
        }
        return size
    }

    /// Writes one packet, and returns its size: 0 if there was nothing to put in it. `minimum` bytes are left to fill the
    /// datagram: this packet does if it's the last one, or leaves no room for another.
    private mutating func writePacket(_ level: Int, into output: inout MutableRawSpan, minimum: Int, isLast: Bool, now: UInt64) -> Int {
        if level == 2, !prepareKeys(now: now) { return 0 }
        guard let draft = startPacket(level, in: &output) else { return 0 }
        let end = output.byteCount &- QUICPacket.tagByteCount
        let framesBefore = spaces[level].frames.count
        var position = draft.payload
        if spaces[level].unacknowledgedCount > 0 {
            position = spaces[level].writeAcknowledgement(into: &output, at: position, end: end, now: now, delayExponent: 3)
        }
        let isProbe = spaces[level].probeCount > 0
        let afterAcknowledgement = position
        if isProbe || recovery.maySend {
            position = writeCrypto(level, into: &output, at: position, end: end)
            if level == 2 {
                if hasControlFrames { position = writeControlFrames(into: &output, at: position, end: end) }
                if isStreamDataPending { position = writeStreams(into: &output, at: position, end: end) }
            }
        }
        // A probe wants an answer whatever it carries. So does, now and then, a long list of gaps: with only
        // acknowledgements sent, nothing says the server knows of them, and the list never gets shorter.
        let hasLongList = spaces[level].received.count >= 8 && spaces[level].ackElicitingInFlight == 0 && position > draft.payload
        if position == afterAcknowledgement, isProbe || hasLongList, position < end {
            output.storeBytes(of: 0x01 as UInt8, toByteOffset: position, as: UInt8.self)
            position &+= 1
        }
        let isAckEliciting = position > afterAcknowledgement
        let leavesNoRoom = position &+ QUICPacket.tagByteCount &+ 128 > minimum
        let minimum = isLast || leavesNoRoom ? minimum : 0
        guard position > draft.payload || minimum > 0 else { return 0 }
        if isProbe { spaces[level].probeCount &-= 1 }

        // Header protection samples 16 bytes from 4 after the number's start.
        let padded = min(end, max(position, draft.numberOffset &+ 4, minimum &- QUICPacket.tagByteCount))
        let isPadded = padded > position
        output.fillWithZeros(position..<padded)
        position = padded
        let size = finishPacket(draft, level, in: &output, end: position)
        let frameCount = spaces[level].frames.count &- framesBefore
        if isAckEliciting || isPadded {
            spaces[level].didSend(draft.number, byteCount: size, frameCount: frameCount, isAckEliciting: isAckEliciting, now: now)
            recovery.didSend(size)
        } else {
            // Only an acknowledgement: it's not in flight, nothing is owed for it.
            spaces[level].frames.removeLast(frameCount)
        }
        if isAckEliciting {
            lastActivity = now
            if !hasSentSinceReceiving {
                // RFC 9000, 10.1: the first one after something arrived restarts the idle timeout.
                extendIdleDeadline(now: now)
                hasSentSinceReceiving = true
            }
        }
        // RFC 9001, 4.9.1: with the first Handshake packet, the Initial keys are done.
        if level == 1, !spaces[0].isDiscarded { discardKeys(level: 0) }
        return size
    }

    /// A datagram of a larger size that carries nothing, if it's time to try one: once the handshake is confirmed, and only
    /// with much to send, which is when it pays. (A request and its answer never see one.)
    private mutating func writeSizeProbe(into buffer: inout MutableRawSpan, now: UInt64) -> Int? {
        guard hasMuchToSend, isConfirmed, !pathSize.isProbing, let size = pathSize.target, size <= buffer.byteCount else { return nil }
        // (Not of a size that would take most of the window.)
        guard recovery.maySend, spaces[2].probeCount == 0, size <= recovery.window / 2, prepareKeys(now: now) else { return nil }
        var output = buffer._mutatingExtracting(0..<size)
        guard let draft = startPacket(2, in: &output) else { return nil }
        let end = size &- QUICPacket.tagByteCount
        output.storeBytes(of: 0x01 as UInt8, toByteOffset: draft.payload, as: UInt8.self) // PING
        output.fillWithZeros((draft.payload &+ 1)..<end)
        let count = finishPacket(draft, 2, in: &output, end: end)
        spaces[2].didSend(draft.number, byteCount: count, frameCount: 0, isAckEliciting: true, isSizeProbe: true, now: now)
        recovery.didSend(count)
        lastActivity = now
        pathSize.didSendProbe()
        return count
    }

    /// Updates keys that have nearly encrypted as much as they may; false when none can be used any more.
    private mutating func prepareKeys(now: UInt64) -> Bool {
        let used = spaces[2].nextNumber &- sendPhaseStart
        guard used >= keyUpdateInterval else { return true }
        if updateKeys() { return true }
        // The server hasn't acknowledged the last update: the margin is left.
        guard used >= (cipherSuite ?? .aes128GCMSHA256).quicConfidentialityLimit &- 16 else { return true }
        fail(.protocolError(.aeadLimitReached), now: now)
        return false
    }

    /// Whether the end is said at a level: by early data's keys a server may not have read anything.
    private func closes(_ level: Int) -> Bool { spaces[level].sendKeys.value != nil && (level < 2 || !isEarly) }

    /// CONNECTION_CLOSE, at every level the server may have keys for (RFC 9000, 10.2.3).
    private mutating func writeClose(into buffer: inout MutableRawSpan) -> Int {
        isClosePending = false
        let limit = min(buffer.byteCount, pathSize.current)
        var written = 0
        let hasInitial = spaces[0].sendKeys.value != nil
        for level in 0..<3 where closes(level) {
            if isConfirmed, level < 2 { continue }
            var isLast = true
            for later in (level &+ 1)..<3 where closes(later) {
                isLast = false
            }
            var output = buffer._mutatingExtracting(written..<limit)
            guard let draft = startPacket(level, in: &output) else { continue }
            var position = draft.payload
            // Before 1-RTT keys, an application's code and reason would be anyone's to read: they stay out.
            let isApplication = isApplicationClose && level == 2
            let code = isApplicationClose && !isApplication ? QUICTransportErrorCode.applicationError.rawValue : closeCode
            let reason = level == 2 ? closeReason : []
            output.put(isApplication ? 0x1D : 0x1C, &position)
            output.put(code, &position)
            if !isApplication { output.put(0, &position) } // The frame type at fault: unknown.
            let count = max(0, min(reason.count, output.byteCount &- QUICPacket.tagByteCount &- position &- 2))
            output.put(UInt64(count), &position)
            output.copyBytes(from: reason.span.bytes.extracting(first: count), toByteOffset: position)
            position &+= count
            let minimum = hasInitial && isLast ? QUICPacket.minimumInitialDatagram &- written : 0
            let padded = max(position, draft.numberOffset &+ 4, minimum &- QUICPacket.tagByteCount)
            output.fillWithZeros(position..<padded)
            position = padded
            written &+= finishPacket(draft, level, in: &output, end: position)
        }
        return written
    }

    // MARK: - Frames

    private mutating func writeCrypto(_ level: Int, into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        var position = start
        // Type, offset, and length at their longest: 1 + 8 + 2.
        while let range = spaces[level].cryptoOut.nextRange(upTo: min(end &- position &- 11, 16_000), newLimit: .max) {
            let count = Int(range.upperBound &- range.lowerBound)
            output.storeBytes(of: 0x06 as UInt8, toByteOffset: position, as: UInt8.self)
            position &+= 1
            output.put(range.lowerBound, &position)
            QUICVarint.quic.encode(UInt64(count), byteCount: 2, to: &output, at: position)
            position &+= 2
            spaces[level].cryptoOut.send(range, into: &output, at: position)
            position &+= count
            spaces[level].frames.append(SentFrame(.crypto, offset: range.lowerBound, count: count))
        }
        return position
    }

    private mutating func writeControlFrames(into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        var position = start
        /// The most any of these takes: a type and three integers.
        let longest = 25
        while let sequence = retirePending.last, end &- position >= longest {
            retirePending.removeLast()
            output.put(0x19, &position)
            output.put(sequence, &position)
            spaces[2].frames.append(SentFrame(.retireConnectionID, offset: sequence))
        }
        guard end &- position >= 5 &* longest else { return position }
        if isPingPending {
            isPingPending = false
            output.put(0x01, &position)
        }
        if let value = pathResponse {
            pathResponse = nil
            output.put(0x1B, &position)
            output.storeBytes(of: value.bigEndian, toByteOffset: position, as: UInt64.self)
            position &+= 8
        }
        if isDataLimitPending {
            isDataLimitPending = false
            output.put(0x10, &position)
            output.put(receiveLimit, &position)
            spaces[2].frames.append(SentFrame(.maximumData, offset: receiveLimit))
        }
        for direction in 0..<2 where isStreamsLimitPending[direction] {
            isStreamsLimitPending[direction] = false
            output.put(0x12 | UInt64(direction), &position)
            output.put(peerOpenLimit[direction], &position)
            spaces[2].frames.append(SentFrame(direction == 0 ? .maximumStreamsBidirectional : .maximumStreamsUnidirectional, offset: peerOpenLimit[direction]))
        }
        guard isStreamControlPending else { return position }
        for index in 0..<streams.count {
            guard end &- position >= 3 &* longest else { return position } // The rest in the next packet.
            let id = streams[index].id
            guard !isHeld(id) else { continue }
            if streams[index].isResetPending {
                streams[index].isResetPending = false
                output.put(0x04, &position)
                output.put(id, &position)
                output.put(streams[index].resetCode, &position)
                output.put(streams[index].resetSize, &position)
                spaces[2].frames.append(SentFrame(.resetStream, stream: id))
            }
            if streams[index].isStopPending {
                streams[index].isStopPending = false
                if streams[index].receiveState == .stopped {
                    output.put(0x05, &position)
                    output.put(id, &position)
                    output.put(streams[index].stopCode, &position)
                    spaces[2].frames.append(SentFrame(.stopSending, stream: id))
                }
            }
            if streams[index].isLimitPending {
                streams[index].isLimitPending = false
                if streams[index].receiveState == .open {
                    output.put(0x11, &position)
                    output.put(id, &position)
                    output.put(streams[index].receiveLimit, &position)
                    spaces[2].frames.append(SentFrame(.maximumStreamData, stream: id, offset: streams[index].receiveLimit))
                }
            }
        }
        isStreamControlPending = false
        return position
    }

    /// How much has to be left in a stream for a larger datagram to be worth looking for.
    private static var muchToSend: UInt64 { 32 << 10 }
    /// The least room worth starting a STREAM frame in: its header at its longest is 19 bytes.
    private static var minimumStreamRoom: Int { 32 }

    private mutating func writeStreams(into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        var position = start, visited = 0
        let count = streams.count
        while visited < count {
            if sendCursor >= count { sendCursor = 0 }
            position = writeStream(sendCursor, into: &output, at: position, end: end)
            // The next stream's turn comes next, in this packet or the next one.
            sendCursor &+= 1
            guard end &- position >= Self.minimumStreamRoom else { return position }
            visited &+= 1
        }
        isStreamDataPending = false
        return position
    }

    private mutating func writeStream(_ index: Int, into output: inout MutableRawSpan, at start: Int, end: Int) -> Int {
        var position = start
        guard streams[index].sendState == .open || streams[index].sendState == .finished else { return position }
        let id = streams[index].id
        guard !isHeld(id) else { return position }
        while end &- position >= Self.minimumStreamRoom {
            let next = streams[index].send.next, written = streams[index].send.end
            let limit = min(streams[index].sendLimit, next &+ (sendLimit &- sent))
            let range = streams[index].send.nextRange(upTo: min(end &- position &- 19, 16_000), newLimit: limit)
            let isFinal = streams[index].isEndPending && (range.map { $0.upperBound == written } ?? (next == written))
            guard range != nil || isFinal else {
                if next < written { position = writeBlocked(index, into: &output, at: position) }
                break
            }
            let bytes = range ?? written..<written
            let count = Int(bytes.upperBound &- bytes.lowerBound)
            output.storeBytes(of: 0x0A | (bytes.lowerBound > 0 ? 4 : 0) | (isFinal ? 1 : 0), toByteOffset: position, as: UInt8.self)
            position &+= 1
            output.put(id, &position)
            if bytes.lowerBound > 0 { output.put(bytes.lowerBound, &position) }
            QUICVarint.quic.encode(UInt64(count), byteCount: 2, to: &output, at: position)
            position &+= 2
            if count > 0 {
                streams[index].send.send(bytes, into: &output, at: position)
                position &+= count
                sent &+= streams[index].send.next &- next
                hasMuchToSend = streams[index].send.end &- streams[index].send.next >= Self.muchToSend
            }
            if isFinal { streams[index].isEndPending = false }
            spaces[2].frames.append(SentFrame(.stream, stream: id, offset: bytes.lowerBound, count: count, isFinal: isFinal))
        }
        return position
    }

    /// Says once per limit that a flow-control limit is in the way.
    private mutating func writeBlocked(_ index: Int, into output: inout MutableRawSpan, at start: Int) -> Int {
        var position = start
        if streams[index].send.next >= streams[index].sendLimit {
            guard streams[index].blockedLimit != streams[index].sendLimit else { return position }
            streams[index].blockedLimit = streams[index].sendLimit
            output.put(0x15, &position)
            output.put(streams[index].id, &position)
            output.put(streams[index].sendLimit, &position)
        } else {
            guard blockedLimit != sendLimit else { return position }
            blockedLimit = sendLimit
            output.put(0x14, &position)
            output.put(sendLimit, &position)
        }
        return position
    }
}
