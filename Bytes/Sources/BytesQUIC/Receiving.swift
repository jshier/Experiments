import Bytes
import BytesCrypto
import BytesTLS

// Datagrams in: packets opened, frames handled.

extension QUICClientConnection {
    /// The most memory for packets whose keys aren't there yet, and the most packets.
    static var maximumDeferredByteCount: Int { 64 << 10 }
    static var maximumDeferredCount: Int { 48 }
    /// How far past a gap a CRYPTO stream is kept.
    static var maximumCryptoAhead: UInt64 { 1 << 16 }

    /// Takes a datagram from the server, decrypting it in place: its bytes are of no use afterwards.
    ///
    /// Anything that isn't the server's (it doesn't authenticate, or isn't QUIC) is dropped without a word, as QUIC
    /// requires.
    ///
    /// - Parameters:
    ///   - datagram: One whole datagram.
    ///   - now: The time.
    public mutating func receive(_ datagram: inout MutableRawSpan, now: UInt64) {
        switch state {
        case .ended: return
        case .closing:
            // RFC 9000, 10.2.1: say it again, ever less often.
            receivedWhileClosing &+= 1
            if receivedWhileClosing & (receivedWhileClosing &- 1) == 0 { isClosePending = true }
            return
        case .established where isConfirmed: break
        case .handshaking, .established:
            // (The server's last Handshake packets come once it's established, and opening them leaves copies of keys that are about to go. They have a long header,
            // and come first in a datagram. One without any is data, of which there may be much before the word that the handshake is confirmed.)
            let isHandshake = datagram.byteCount > 0 && datagram.bytes.byte(at: 0) & 0x80 != 0 || state == .handshaking
            receivePackets(&datagram, now: now)
            receiveDeferred(now: now)
            if isHandshake || isConfirmed || state != .established { eraseDeadStack(depth: handshakeStackDepth) }
            return
        }
        receivePackets(&datagram, now: now)
        receiveDeferred(now: now)
    }

    private mutating func receivePackets(_ datagram: inout MutableRawSpan, now: UInt64) {
        var offset = 0
        while offset < datagram.byteCount, isLive {
            var rest = datagram._mutatingExtracting(offset...)
            do throws(QUICConnectionError) {
                offset &+= try receivePacket(&rest, now: now)
            } catch {
                fail(error, now: now)
            }
        }
    }

    /// Handles the packets that waited for keys, once there are new ones.
    mutating func receiveDeferred(now: UInt64) {
        while hasNewKeys {
            hasNewKeys = false
            guard !deferredSizes.isEmpty else { return }
            var (bytes, sizes): ([UInt8], [Int]) = ([], [])
            swap(&bytes, &deferred)
            swap(&sizes, &deferredSizes)
            var raw = bytes.mutableBytes
            var offset = 0
            for size in sizes {
                var packet = raw._mutatingExtracting(offset..<(offset &+ size))
                receivePackets(&packet, now: now)
                offset &+= size
            }
        }
    }

    private mutating func deferPacket(_ packet: RawSpan) {
        guard deferredSizes.count < Self.maximumDeferredCount, deferred.count &+ packet.byteCount <= Self.maximumDeferredByteCount else { return }
        deferred.append(copying: packet)
        deferredSizes.append(packet.byteCount)
    }

    /// Handles the packet at the start of `bytes`, and returns its size.
    @inline(__always)
    private mutating func receivePacket(_ bytes: inout MutableRawSpan, now: UInt64) throws(QUICConnectionError) -> Int {
        let first = bytes.bytes.byte(at: 0)
        guard first & 0x80 == 0 else { return try receiveLongPacket(&bytes, now: now) }
        // A short header's packet is the datagram's last. The client's ID, if it has one, and the packet number are next.
        let count = bytes.byteCount
        guard first & 0x40 != 0 else { return count }
        var numberOffset = 1
        if let connectionID = configuration.connectionID {
            // (A server that has forgotten the connection doesn't know its ID either.)
            guard Self.connectionID(of: bytes.bytes) == connectionID else {
                if isStatelessReset(bytes.bytes) { end(.statelessReset) }
                return count
            }
            numberOffset = 9
        }
        guard spaces[2].hasReceiveKeys else {
            deferPacket(bytes.bytes)
            return count
        }
        if try openPacket(&bytes, numberOffset: numberOffset, level: 2, now: now) == .forged, isStatelessReset(bytes.bytes) {
            end(.statelessReset)
        }
        return count
    }

    @inline(never)
    private mutating func receiveLongPacket(_ bytes: inout MutableRawSpan, now: UInt64) throws(QUICConnectionError) -> Int {
        let all = bytes.byteCount
        let level: Int, numberOffset: Int, end: Int, source: QUICConnectionID
        do throws(BytesError) {
            let header = try QUICPacket.LongHeader(bytes.bytes)
            guard header.version == QUICPacket.version else {
                if header.version == 0 { receiveVersionNegotiation(bytes.bytes.extracting(droppingFirst: header.numberOffset), header.source, header.destination) }
                return all // Without a version, there's no telling where the packet ends.
            }
            (numberOffset, end, source) = (header.numberOffset, header.end, QUICConnectionID(header.source))
            guard header.firstByte & 0x40 != 0, isOwnID(header.destination) else { return end }
            switch header.type {
            case .initial:
                // RFC 9000, 17.2.2: a server's has no token.
                guard header.token.isEmpty else { return end }
                level = 0
            case .handshake: level = 1
            case .zeroRTT: return end // Only clients send them.
            case .retry:
                receiveRetry(bytes.bytes, tokenOffset: header.numberOffset, source: source)
                return all
            }
        } catch {
            return all
        }
        // RFC 9000, 7.2: the server's first ID is the one it keeps in long headers.
        if let peerSource, peerSource != source { return end }
        guard !spaces[level].isDiscarded else { return end }
        guard spaces[level].hasReceiveKeys else {
            deferPacket(bytes.bytes.extracting(first: end))
            return end
        }
        var packet = bytes._mutatingExtracting(0..<end)
        if peerSource == nil {
            // Believed only once the packet authenticates: anyone can send one that doesn't, or is too short to.
            let previous = destination
            peerSource = source
            destination = source
            let result = try openPacket(&packet, numberOffset: numberOffset, level: level, now: now)
            if result != .accepted { (peerSource, destination) = (nil, previous) }
        } else {
            _ = try openPacket(&packet, numberOffset: numberOffset, level: level, now: now)
        }
        return end
    }

    // MARK: - Before there's a server

    /// A Version Negotiation packet (RFC 9000, 6.2): believed only as the first answer, to this client's IDs.
    private mutating func receiveVersionNegotiation(_ list: RawSpan, _ source: RawSpan, _ destination: RawSpan) {
        guard peerSource == nil, retrySource == nil, isOwnID(destination), originalDestination.matches(source), !list.isEmpty, list.byteCount % 4 == 0 else { return }
        var versions: [UInt32] = []
        for offset in stride(from: 0, to: list.byteCount, by: 4) {
            let version = UInt32(bigEndian: list.load(fromByteOffset: offset, as: UInt32.self))
            guard version != QUICPacket.version else { return } // It speaks this one: not an answer to this client.
            if versions.count < 64 { versions.append(version) }
        }
        end(.versionNegotiation(versions))
    }

    /// A Retry packet (RFC 9000, 17.2.5): start again with its token, once.
    private mutating func receiveRetry(_ packet: RawSpan, tokenOffset: Int, source: QUICConnectionID) {
        let tokenEnd = packet.byteCount &- QUICPacket.tagByteCount
        guard peerSource == nil, retrySource == nil, tokenEnd > tokenOffset, tokenEnd &- tokenOffset <= Self.maximumTokenByteCount, source != originalDestination else { return }
        var pseudoPacket = [UInt8(originalDestination.count)]
        pseudoPacket.append(copying: originalDestination.bytes)
        pseudoPacket.append(copying: packet.extracting(first: tokenEnd))
        let tag = QUICInitialProtection.retryTag(pseudoPacket: pseudoPacket.span.bytes)
        guard constantTimeEquals(tag.span.bytes, packet.extracting(droppingFirst: tokenEnd)) else { return }
        token = [UInt8](copying: packet.extracting(tokenOffset..<tokenEnd))
        hasReceivedPacket = true
        retrySource = source
        destination = source
        setInitialKeys()
        // The packets so far are gone, for no fault of the network's; their numbers aren't used again.
        // (Early data goes with them; its keys stay, for the ClientHello does: RFC 9000, 17.2.3.)
        repeatEverything(0)
        if isEarly { repeatEverything(2) }
        recovery.timeoutCount = 0
    }

    /// What the packets on their way at a level carry goes out again, and they're forgotten.
    private mutating func repeatEverything(_ level: Int) {
        for position in 0..<spaces[level].packets.count where spaces[level].packets[position].isOutstanding {
            let sent = spaces[level].packets[position]
            spaces[level].settle(at: position)
            recovery.bytesInFlight &-= Int(sent.byteCount)
            for index in 0..<Int(sent.frameCount) {
                frameWasLost(spaces[level].frame(index, of: sent), level)
            }
        }
        spaces[level].removeSettled()
        spaces[level].probeCount = 0
    }

    /// Whether a packet that didn't authenticate says the server lost the connection (RFC 9000, 10.3.1).
    private func isStatelessReset(_ datagram: RawSpan) -> Bool {
        guard datagram.byteCount >= 21 else { return false }
        let end = datagram.extracting(droppingFirst: datagram.byteCount &- 16)
        for peer in peerIDs {
            guard let token = peer.resetToken else { continue }
            let expected = bitCast(token, to: InlineArray<16, UInt8>.self)
            if constantTimeEquals(expected.span.bytes, end) { return true }
        }
        return false
    }

    // MARK: - Packets

    enum Opened {
        case accepted, forged, ignored
    }

    /// Removes a packet's protection, checks it, and handles its frames.
    @inline(__always)
    private mutating func openPacket(
        _ packet: inout MutableRawSpan, numberOffset: Int, level: Int, now: UInt64
    ) throws(QUICConnectionError) -> Opened {
        // Header protection's sample is where it'd be if the packet number took 4 bytes. (That there are keys, both callers have seen.)
        guard packet.byteCount >= numberOffset &+ 4 &+ 16 else { return .ignored }
        let mask = spaces[level].contents.value.receiveHeader.value!.mask(sample: packet.bytes.extracting((numberOffset &+ 4)..<(numberOffset &+ 20)))
        let first = packet.bytes.byte(at: 0) ^ (UInt8(truncatingIfNeeded: mask) & (level == 2 ? 0x1F : 0x0F))
        let numberByteCount = Int(first & 3) &+ 1
        // The four bytes there, those of the number unmasked: read as one word, written back as one.
        let unmasked = UInt32(littleEndian: packet.bytes.load(fromByteOffset: numberOffset, as: UInt32.self))
            ^ (UInt32(truncatingIfNeeded: mask &>> 8) & (UInt32.max &>> UInt32(32 &- 8 &* numberByteCount)))
        packet.storeBytes(of: unmasked.littleEndian, toByteOffset: numberOffset, as: UInt32.self)
        packet.storeBytes(of: first, toByteOffset: 0, as: UInt8.self)
        let truncated = UInt64(unmasked.byteSwapped &>> UInt32(32 &- 8 &* numberByteCount))
        let number = QUICPacket.decodeNumber(truncated, byteCount: numberByteCount, expected: spaces[level].expectedNumber)
        let header = numberOffset &+ numberByteCount, end = packet.byteCount &- QUICPacket.tagByteCount

        if likely(level != 2 || (first & 4 != 0) == receivePhase) {
            let isGenuine = withPacketParts(&packet, header: header, end: end) { header, payload, tag in
                spaces[level].contents.value.receiveKeys.value!.open(&payload, number: number, header: header, tag: tag)
            }
            guard isGenuine else { return try countForgery(level) }
            if level == 2, number < receivePhaseStart { receivePhaseStart = number }
        } else {
            guard try openWithOtherKeys(&packet, header: header, end: end, number: number, now: now) else { return try countForgery(level) }
        }
        hasReceivedPacket = true
        // Authenticated: from here on, what's wrong is the server's doing. The reserved bits first (RFC 9000, 17.2 and 17.3.1).
        guard first & (level == 2 ? 0x18 : 0x0C) == 0 else { throw .protocolError(.protocolViolation) }
        guard !spaces[level].isDuplicate(number) else { return .ignored }
        let isAckEliciting: Bool
        do throws(QUICFrameFailure) {
            isAckEliciting = try receiveFrames(packet.bytes.extracting(header..<end), level: level, now: now)
        } catch {
            throw error.connectionError
        }
        // A frame may have ended the connection, or the space.
        guard isLive else { return .accepted }
        extendIdleDeadline(now: now)
        guard !spaces[level].isDiscarded else { return .accepted }
        spaces[level].didReceive(number, isAckEliciting: isAckEliciting, byteCount: packet.byteCount, now: now, delay: level == 2 ? 25_000_000 : 0, roundTrip: level == 2 ? recovery.smoothed : 0)
        return .accepted
    }

    private mutating func countForgery(_ level: Int) throws(QUICConnectionError) -> Opened {
        forgedCount &+= 1
        guard forgedCount < (cipherSuite ?? .aes128GCMSHA256).quicIntegrityLimit else { throw .protocolError(.aeadLimitReached) }
        return .forged
    }

    /// Opens a 1-RTT packet of the other key phase: late, from before the last key update, or the first of the next one
    /// (RFC 9001, 6).
    @inline(never)
    private mutating func openWithOtherKeys(
        _ packet: inout MutableRawSpan, header: Int, end: Int, number: UInt64, now: UInt64
    ) throws(QUICConnectionError) -> Bool {
        if number < receivePhaseStart {
            guard previousReceiveKeys.value != nil else { return false }
            guard now < previousKeysDeadline else {
                dropPreviousKeys()
                return false
            }
            return withPacketParts(&packet, header: header, end: end) { header, payload, tag in
                previousReceiveKeys.value!.open(&payload, number: number, header: header, tag: tag)
            }
        }
        guard nextReceiveKeys.value != nil, withPacketParts(&packet, header: header, end: end, { header, payload, tag in
            nextReceiveKeys.value!.open(&payload, number: number, header: header, tag: tag)
        }) else { return false }
        // The server's keys are updated.
        if sendPhase == receivePhase {
            // At its own wish: this side follows. (Not again before it can have seen the last one answered: RFC 9001, 6.2.)
            guard hasFirstSendKeys || spaces[2].nextNumber > sendPhaseStart else { throw .protocolError(.keyUpdateError) }
            updateSendKeys()
        }
        previousKeysDeadline = now &+ 3 &* (recovery.probeTimeout &+ peerAcknowledgementDelay)
        erasingDeadStack { moveReceiveKeys() }
        receivePhase.toggle()
        receivePhaseStart = number
        return true
    }

    private mutating func moveReceiveKeys() {
        guard let secret = serverSecret.value?.quicUpdated else { return }
        previousReceiveKeys.value = spaces[2].contents.value.receiveKeys.value
        spaces[2].contents.value.receiveKeys.value = nextReceiveKeys.value
        serverSecret.value = secret
        nextReceiveKeys.value = QUICPacketKeys(secret: secret.quicUpdated)
    }

    /// Moves this side to its next keys.
    mutating func updateSendKeys() {
        guard clientSecret.value != nil else { return }
        erasingDeadStack {
            guard let secret = clientSecret.value?.quicUpdated else { return }
            clientSecret.value = secret
            spaces[2].contents.value.sendKeys.value = QUICPacketKeys(secret: secret)
        }
        sendPhase.toggle()
        hasFirstSendKeys = false
        // Acknowledgements alone are never acknowledged: something is needed that is, for the next update to be allowed.
        isPingPending = true
        sendPhaseStart = spaces[2].nextNumber
    }

    /// Updates both sides' 1-RTT keys, unless the last update isn't over (RFC 9001, 6.1). The connection does it itself
    /// before a key has encrypted as much as it may.
    ///
    /// - Returns: Whether it did.
    @discardableResult
    package mutating func updateKeys() -> Bool {
        guard isConfirmed, sendPhase == receivePhase, let acknowledged = spaces[2].largestAcknowledged, acknowledged >= sendPhaseStart else {
            return false
        }
        updateSendKeys()
        return true
    }

    // MARK: - Frames

    /// Handles a packet's frames; returns whether any wants an acknowledgement.
    @inline(__always)
    private mutating func receiveFrames(_ payload: RawSpan, level: Int, now: UInt64) throws(QUICFrameFailure) -> Bool {
        guard !payload.isEmpty else { throw .transport(.protocolViolation) }
        var reader = AlignedBytesReader(payload)
        var isAckEliciting = false
        while !reader.isAtEnd {
            let type = payload.byte(at: reader.byteOffset)
            if likely(type & 0xF8 == 0x08), level == 2 {
                // STREAM: offset, length, and end are bits of the type.
                isAckEliciting = true
                _ = try reader.load(UInt8.self)
                let id = try reader.integer()
                let offset = type & 4 != 0 ? try reader.integer() : 0
                let data = try reader.section(type & 2 != 0 ? reader.integer() : UInt64(reader.remainingByteCount))
                try receiveStream(id, offset: offset, data, isFinal: type & 1 != 0)
                continue
            }
            if type == 0 { // PADDING
                _ = try reader.load(UInt8.self)
                continue
            }
            if try receiveFrame(&reader, level: level, now: now) { isAckEliciting = true }
            guard isLive else { break }
        }
        return isAckEliciting
    }

    /// Handles any frame but STREAM and PADDING; returns whether it wants an acknowledgement.
    @inline(never)
    private mutating func receiveFrame(_ reader: inout AlignedBytesReader, level: Int, now: UInt64) throws(QUICFrameFailure) -> Bool {
        let typeStart = reader.byteOffset
        let type = try reader.integer()
        // RFC 9000, 12.4: a type in more bytes than it needs may be refused.
        guard QUICVarint.quic.byteCount(of: type) == reader.byteOffset &- typeStart else { throw .transport(.protocolViolation) }
        if level < 2 {
            // RFC 9000, 12.5: what Initial and Handshake packets may carry.
            switch type {
            case 0x01, 0x02, 0x03, 0x06, 0x1C: break
            case 0x04...0x1E, 0x30, 0x31: throw .transport(.protocolViolation)
            case 0x24 where !configuration.reliableResets.isEmpty: throw .transport(.protocolViolation)
            default: throw .encoding
            }
        }
        switch type {
        case 0x01: return true // PING
        case 0x02, 0x03:
            try receiveAcknowledgement(&reader, hasMarks: type == 0x03, level: level, now: now)
            return false
        case 0x04: // RESET_STREAM
            let (id, code, size) = try (reader.integer(), reader.integer(), reader.integer())
            try receiveReset(id, code: code, finalSize: size)
        case 0x05: // STOP_SENDING
            let (id, code) = try (reader.integer(), reader.integer())
            try receiveStop(id, code: code)
        case 0x06: // CRYPTO
            let offset = try reader.integer()
            let data = try reader.section(reader.integer())
            try receiveCrypto(data, offset: offset, level: level, now: now)
        case 0x07: // NEW_TOKEN: of use to later connections only.
            let token = try reader.section(reader.integer())
            guard !token.isEmpty else { throw .encoding }
            if token.byteCount <= Self.maximumTokenByteCount { newToken = [UInt8](copying: token) }
        case 0x10: // MAX_DATA
            let limit = try reader.integer()
            // (The streams that waited for it are in a queue of their own.)
            if limit > sendLimit { sendLimit = limit }
        case 0x11: // MAX_STREAM_DATA
            let (id, limit) = try (reader.integer(), reader.integer())
            guard let index = try sendingStream(id) else { break }
            if limit > streams[index].sendLimit {
                streams[index].sendLimit = limit
                if streams[index].hasDataToSend { queueData(index) }
            }
        case 0x12, 0x13: // MAX_STREAMS
            let limit = try reader.integer(), direction = Int(type & 1)
            guard limit <= QUICTransportParameters.maximumStreamCount else { throw .encoding }
            guard limit > openLimit[direction] else { break }
            openLimit[direction] = limit
            if hasHeldStreams {
                holdStreams()
                queueAll()
            }
            if wantsStreams {
                wantsStreams = false
                events.append(.streamsAvailable)
            }
        case 0x14: _ = try reader.integer() // DATA_BLOCKED
        case 0x15: // STREAM_DATA_BLOCKED
            let id = try reader.integer()
            _ = try reader.integer()
            _ = try receivingStream(id)
        case 0x16, 0x17: // STREAMS_BLOCKED
            guard try reader.integer() <= QUICTransportParameters.maximumStreamCount else { throw .encoding }
        case 0x18: try receiveNewConnectionID(&reader)
        case 0x19: // RETIRE_CONNECTION_ID: the client gave none.
            _ = try reader.integer()
            throw .transport(.protocolViolation)
        case 0x1A: // PATH_CHALLENGE
            pathResponse = try reader.load(UInt64.self)
        case 0x1B: // PATH_RESPONSE: nothing was asked.
            _ = try reader.load(UInt64.self)
            throw .transport(.protocolViolation)
        case 0x1C, 0x1D: // CONNECTION_CLOSE
            let code = try reader.integer()
            if type == 0x1C { _ = try reader.integer() }
            let reason = try [UInt8](copying: reader.section(reader.integer()))
            end(type == 0x1C ? .peerClosed(QUICTransportErrorCode(rawValue: code), reason: reason) : .peerApplicationClosed(code, reason: reason))
            return false
        case 0x1E: // HANDSHAKE_DONE
            confirm()
        case 0x24: // RESET_STREAM_AT
            guard !configuration.reliableResets.isEmpty else { throw .encoding } // Not offered: a frame like any unknown one.
            let (id, code, size, reliableSize) = try (reader.integer(), reader.integer(), reader.integer(), reader.integer())
            guard reliableSize <= size else { throw .encoding }
            try receiveReset(id, code: code, finalSize: size, reliableSize: reliableSize)
        case 0x30, 0x31: // DATAGRAM
            let limit = configuration.maximumDatagramFrameByteCount
            guard limit > 0 else { throw .transport(.protocolViolation) }
            let payload = try reader.section(type == 0x31 ? reader.integer() : UInt64(reader.remainingByteCount))
            guard reader.byteOffset &- typeStart <= limit else { throw .transport(.protocolViolation) }
            _ = incomingDatagrams.append(payload)
        default: throw .encoding
        }
        return true
    }

    /// The server has the whole handshake: its keys are done (RFC 9001, 4.9.2).
    private mutating func confirm() {
        guard !isConfirmed else { return }
        isConfirmed = true
        discardKeys(level: 1)
        events.append(.confirmed)
    }

    /// Drops a space with its keys, and what was in flight in it. The probe timeouts so far say nothing about the other spaces, which start without
    /// their backoff (RFC 9002, 6.2.2 and A.11).
    mutating func discardKeys(level: Int) {
        recovery.bytesInFlight &-= spaces[level].discard()
        recovery.timeoutCount = 0
    }

    /// CRYPTO bytes: to TLS, in order.
    private mutating func receiveCrypto(_ data: RawSpan, offset: UInt64, level: Int, now: UInt64) throws(QUICFrameFailure) {
        guard offset <= QUICVarint.maxValue &- UInt64(data.byteCount) else { throw .encoding }
        guard offset &+ UInt64(data.byteCount) <= spaces[level].contents.value.cryptoIn.base &+ Self.maximumCryptoAhead else { throw .transport(.cryptoBufferExceeded) }
        let tlsLevel: TLSEncryptionLevel = switch level {
        case 0: .initial
        case 1: .handshake
        default: .application
        }
        let isNext = spaces[level].contents.value.cryptoIn.isNext(offset)
        if !isNext {
            do throws(QUICTransportErrorCode) { try spaces[level].contents.value.cryptoIn.insert(data, at: offset) } catch { throw .transport(error) }
        }
        do throws(TLSClientError) {
            if isNext {
                try tls.receive(data, at: tlsLevel)
                spaces[level].contents.value.cryptoIn.skip(data.byteCount)
            } else {
                while case let count = try feedTLS(level, at: tlsLevel), count > 0 {
                    spaces[level].contents.value.cryptoIn.consume(count)
                }
            }
        } catch {
            if tls.hasForbiddenEarlyDataLimit { throw .transport(.protocolViolation) } // RFC 9001, 4.6.1.
            throw .tls(error)
        }
        guard state == .handshaking else { return }
        let hadDecision = hasAskedForDecision
        do throws(QUICConnectionError) { try advanceHandshake(now: now) } catch {
            switch error {
            case let .protocolError(code): throw .transport(code)
            case let .tls(error): throw .tls(error)
            default: throw .transport(.internalError)
            }
        }
        if tls.status == .certificateDecision, !hadDecision {
            hasAskedForDecision = true
            events.append(.certificateDecision)
        }
    }

    /// Gives TLS the CRYPTO bytes in one piece at the front, and returns how many.
    private mutating func feedTLS(_ level: Int, at tlsLevel: TLSEncryptionLevel) throws(TLSClientError) -> Int {
        // Unsafe: a span made from an address. Safe: the bytes are in the space's ring, which TLS doesn't touch.
        let bytes = unsafe RawSpan(_unsafeBytes: spaces[level].contents.value.cryptoIn.readableRegion)
        try tls.receive(bytes, at: tlsLevel)
        return bytes.byteCount
    }

    private mutating func receiveNewConnectionID(_ reader: inout AlignedBytesReader) throws(QUICFrameFailure) {
        let (sequence, retire) = try (reader.integer(), reader.integer())
        let count = try reader.load(UInt8.self)
        guard retire <= sequence, (1...20).contains(count) else { throw .encoding }
        let id = try QUICConnectionID(reader.section(UInt64(count)))
        let token = try reader.section(16).load(fromByteOffset: 0, as: SIMD16<UInt8>.self)
        guard destination.count > 0 else { throw .transport(.protocolViolation) }
        for known in peerIDs where known.sequence == sequence || known.id == id {
            // The same again is a retransmission; anything else is a contradiction.
            guard known.sequence == sequence, known.id == id, known.resetToken == token else { throw .transport(.protocolViolation) }
            return
        }
        if sequence < retiredBelow {
            try retireConnectionID(sequence)
            return
        }
        peerIDs.append(PeerConnectionID(sequence: sequence, id: id, resetToken: token))
        hasNewResetTokens = true
        if retire > retiredBelow {
            retiredBelow = retire
            for known in peerIDs where known.sequence < retire {
                try retireConnectionID(known.sequence)
            }
            peerIDs.removeAll { $0.sequence < retire }
            if destinationSequence < retire, let next = peerIDs.min(by: { $0.sequence < $1.sequence }) {
                (destination, destinationSequence) = (next.id, next.sequence)
            }
        }
        // Two, the default of the limit this side didn't change.
        guard peerIDs.count <= 2 else { throw .transport(.connectionIDLimitError) }
    }

    private mutating func retireConnectionID(_ sequence: UInt64) throws(QUICFrameFailure) {
        guard !retirePending.contains(sequence) else { return }
        guard retirePending.count < 32 else { throw .transport(.connectionIDLimitError) }
        retirePending.append(sequence)
    }

    // MARK: - Acknowledgements

    private mutating func receiveAcknowledgement(
        _ reader: inout AlignedBytesReader, hasMarks: Bool, level: Int, now: UInt64
    ) throws(QUICFrameFailure) {
        let (largest, delay, rangeCount, firstCount) = try (reader.integer(), reader.integer(), reader.integer(), reader.integer())
        guard largest < spaces[level].nextNumber else { throw .transport(.protocolViolation) }
        guard firstCount <= largest else { throw .encoding }
        if level == 2, skips.skipped <= largest { try checkHonesty(&reader, largest: largest, firstCount: firstCount, rangeCount: rangeCount) }
        var outcome = AcknowledgementOutcome(largest: largest)
        var low = largest &- firstCount, high = largest
        acknowledge(low, high, level, &outcome, now: now)
        // (As many as it says: each takes two bytes or more of the packet, which bounds them.)
        for _ in 0..<rangeCount {
            let (gap, count) = try (reader.integer(), reader.integer())
            guard low >= gap &+ 2 else { throw .encoding }
            high = low &- gap &- 2
            guard count <= high else { throw .encoding }
            low = high &- count
            acknowledge(low, high, level, &outcome, now: now)
        }
        if hasMarks { _ = try (reader.integer(), reader.integer(), reader.integer()) }

        if level == 1 { hasHandshakeAcknowledgement = true }
        // A 1-RTT acknowledgement in a phase says the peer has its keys: nothing more to do, the numbers tell it.
        spaces[level].largestAcknowledged = max(spaces[level].largestAcknowledged ?? 0, largest)
        guard outcome.hasAny else { return }
        // RFC 9001, 4.1.2: a 1-RTT packet acknowledged says as much as HANDSHAKE_DONE. (A 0-RTT packet says nothing of this side's Finished.)
        if level == 2, largest >= firstFullNumber { confirm() }
        spaces[level].removeSettled()
        if let time = outcome.largestTime, outcome.hasAckEliciting, now >= time {
            var reported: UInt64 = 0
            if level == 2 {
                reported = (min(delay, 1 << 30) &<< peerParameters.acknowledgementDelayExponent) &* 1000
                if isConfirmed { reported = min(reported, peerAcknowledgementDelay) }
            }
            recovery.addSample(now &- time, acknowledgementDelay: reported, now: now)
        }
        detectLoss(level, now: now)
        if hasHandshakeAcknowledgement || isConfirmed { recovery.timeoutCount = 0 }
    }

    /// Makes sure that an ACK frame doesn't have the number that was left out, before any of it is believed: what the first range settles
    /// can end an upload.
    ///
    /// - Parameter reader: After the first range; it stays there.
    private func checkHonesty(
        _ reader: inout AlignedBytesReader, largest: UInt64, firstCount: UInt64, rangeCount: UInt64
    ) throws(QUICFrameFailure) {
        let start = reader.position
        var low = largest &- firstCount, high = largest, remaining = rangeCount
        // (Ranges go down: an honest server's end above it, or the next one starts below.)
        while low > skips.skipped, remaining > 0 {
            let (gap, count) = try (reader.integer(), reader.integer())
            guard low >= gap &+ 2 else { throw .encoding }
            high = low &- gap &- 2
            guard count <= high else { throw .encoding }
            low = high &- count
            remaining &-= 1
        }
        guard !(low...high).contains(skips.skipped) else { throw .transport(.protocolViolation) }
        reader.rewind(to: start)
    }

    struct AcknowledgementOutcome {
        var hasAny = false
        var hasAckEliciting = false
        /// The largest number the frame has.
        let largest: UInt64
        /// When the packet with it was sent, if this frame was the first to acknowledge it.
        var largestTime: UInt64?
    }

    /// Settles the packets numbered `low` to `high` that are outstanding.
    private mutating func acknowledge(_ low: UInt64, _ high: UInt64, _ level: Int, _ outcome: inout AcknowledgementOutcome, now: UInt64) {
        var position = spaces[level].position(atOrAfter: low)
        while position < spaces[level].packets.count {
            let packet = spaces[level].packets[position]
            guard packet.number <= high else { return }
            if packet.isOutstanding {
                spaces[level].settle(at: position)
                if packet.number == outcome.largest { outcome.largestTime = packet.time }
                outcome.hasAny = true
                if packet.isAckEliciting { outcome.hasAckEliciting = true }
                recovery.didAcknowledge(byteCount: Int(packet.byteCount), sentAt: packet.time, now: now)
                if packet.isSizeProbe {
                    pathSize.probeArrived(size: Int(packet.byteCount))
                    recovery.setDatagramByteCount(pathSize.current)
                } else if packet.byteCount > PathSize.base {
                    pathSize.largeDatagramArrived()
                }
                for index in 0..<Int(packet.frameCount) {
                    frameArrived(spaces[level].frame(index, of: packet), level)
                }
            }
            position &+= 1
        }
    }

    private mutating func frameArrived(_ frame: SentFrame, _ level: Int) {
        switch frame.kind {
        case .acknowledgement: spaces[level].acknowledgementArrived(upTo: frame.offset)
        case .crypto: spaces[level].cryptoOut.acknowledge(frame.range)
        case .stream: streamDataArrived(frame)
        case .resetStream: resetArrived(frame)
        case .stopSending, .maximumData, .maximumStreamData, .maximumStreamsBidirectional, .maximumStreamsUnidirectional, .retireConnectionID,
             .blocked, .handshakeDone:
            break
        }
    }

    /// What a lost packet had is sent again, if it still matters.
    mutating func frameWasLost(_ frame: SentFrame, _ level: Int) {
        switch frame.kind {
        case .acknowledgement, .blocked, .handshakeDone: break
        case .crypto: spaces[level].cryptoOut.lose(frame.range)
        case .stream:
            guard let index = streamIndex(frame.stream), streams[index].sendsData else { return }
            streams[index].send.lose(frame.range)
            if frame.isFinal, !streams[index].isEndAcknowledged, streams[index].sendState == .finished { streams[index].isEndPending = true }
            if streams[index].hasDataToSend { queueData(index) }
        case .resetStream:
            // (Not one that said more was to arrive than now: another went out, or will.)
            guard let index = streamIndex(frame.stream), streams[index].sendState == .reset, frame.offset == streams[index].reliableSize else { return }
            streams[index].isResetPending = true
            queueControl(index)
        case .stopSending:
            guard let index = streamIndex(frame.stream), streams[index].receiveState == .stopped else { return }
            streams[index].isStopPending = true
            queueControl(index)
        case .maximumData: if frame.offset == receiveLimit { isDataLimitPending = true }
        case .maximumStreamData:
            guard let index = streamIndex(frame.stream), streams[index].receiveState == .open, streams[index].receiveLimit == frame.offset else { return }
            streams[index].isLimitPending = true
            queueControl(index)
        case .maximumStreamsBidirectional: if frame.offset == peerOpenLimit[0] { isStreamsLimitPending[0] = true }
        case .maximumStreamsUnidirectional: if frame.offset == peerOpenLimit[1] { isStreamsLimitPending[1] = true }
        case .retireConnectionID: if !retirePending.contains(frame.offset) { retirePending.append(frame.offset) }
        }
    }

    /// Finds the packets lost by now (RFC 9002, 6.1): three later ones, or a later one an eighth of a round trip past
    /// theirs, were acknowledged.
    mutating func detectLoss(_ level: Int, now: UInt64) {
        spaces[level].lossTime = .max
        guard let largest = spaces[level].largestAcknowledged, !spaces[level].packets.isEmpty else { return }
        let delay = recovery.lossDelay
        var position = 0, lastLost: UInt64?, hasLostLarge = false
        // Persistent congestion (RFC 9002, 7.6.2): the longest time from one lost packet to another with none between them
        // acknowledged.
        var runStart: UInt64?, longestRun: UInt64 = 0
        while position < spaces[level].packets.count {
            let packet = spaces[level].packets[position]
            guard packet.number <= largest else { break }
            guard packet.isOutstanding else {
                runStart = nil
                position &+= 1
                continue
            }
            guard largest &- packet.number >= Recovery.packetThreshold || packet.time &+ delay <= now else {
                spaces[level].lossTime = packet.time &+ delay
                break // Those after it were sent later.
            }
            spaces[level].settle(at: position)
            if packet.isSizeProbe {
                recovery.didLoseProbe(byteCount: Int(packet.byteCount))
                pathSize.probeWasLost(size: Int(packet.byteCount))
                position &+= 1
                continue
            }
            recovery.didLose(byteCount: Int(packet.byteCount))
            // (One larger than those sent now, from before the size went back, says nothing of them.)
            if packet.byteCount > PathSize.base, Int(packet.byteCount) <= pathSize.current { hasLostLarge = true }
            lastLost = packet.time
            if packet.isAckEliciting, let sampled = recovery.firstSampleTime, packet.time > sampled {
                let start = runStart ?? packet.time
                runStart = start
                longestRun = max(longestRun, packet.time &- start)
            }
            for index in 0..<Int(packet.frameCount) {
                frameWasLost(spaces[level].frame(index, of: packet), level)
            }
            position &+= 1
        }
        spaces[level].removeSettled()
        guard let lastLost else { return }
        if hasLostLarge, pathSize.largeDatagramsWereLost() { recovery.setDatagramByteCount(pathSize.current) }
        recovery.reduceWindow(lossSentAt: lastLost, now: now)
        if longestRun > 3 &* (recovery.probeTimeout &+ peerAcknowledgementDelay) { recovery.collapseWindow() }
    }
}

/// Why a frame couldn't be handled.
enum QUICFrameFailure: Error {
    /// It ends early, or a field is out of its range.
    case encoding
    case transport(QUICTransportErrorCode)
    case tls(TLSClientError)

    var connectionError: QUICConnectionError {
        switch self {
        case .encoding: .protocolError(.frameEncodingError)
        case let .transport(code): .protocolError(code)
        case let .tls(error): .tls(error)
        }
    }
}

extension AlignedBytesReader {
    @inline(__always)
    mutating func integer() throws(QUICFrameFailure) -> UInt64 {
        do throws(BytesError) { return try read(.quic) } catch { throw .encoding }
    }

    @inline(__always)
    mutating func load(_: UInt8.Type) throws(QUICFrameFailure) -> UInt8 {
        do throws(BytesError) { return try read(UInt8.self) } catch { throw .encoding }
    }

    @inline(__always)
    mutating func load(_: UInt64.Type) throws(QUICFrameFailure) -> UInt64 {
        do throws(BytesError) { return try read(Byte8.self, .bigEndian) } catch { throw .encoding }
    }

    @inline(__always) @_lifetime(copy self)
    mutating func section(_ count: UInt64) throws(QUICFrameFailure) -> RawSpan {
        do throws(BytesError) { return try readSection(byteCount: Int(clamping: count)).span } catch { throw .encoding }
    }
}
