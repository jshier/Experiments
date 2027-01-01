import Bytes
import BytesCrypto
import BytesTLS

// Early data (0-RTT; RFC 9001, 4.6; RFC 9000, 7.4.1): streams opened and written before the server has said anything, by a ticket's key and the limits its server
// had when it gave the ticket. Whoever recorded such packets can send them again, so it's for what does no harm when it's done twice.
//
// 0-RTT packets share their number space with 1-RTT packets, and are acknowledged there: a server that takes them goes on from them. One that doesn't never read
// them. Then the streams go back to their beginnings, and what was written on them is sent as any other data, by the limits the server has now.

public extension QUICClientConnection {
    /// Whether streams can be opened and written now though the handshake isn't complete: ``TLSClientConfiguration/offersEarlyData`` was set, the ticket offered allows it, and
    /// the server hasn't refused it. ``openStream(bidirectional:)`` still says how many.
    ///
    /// What's written before the first ``nextDatagram(into:now:)`` goes along with the ClientHello. Once `.established` has come, ``isEarlyDataAccepted`` says what became of it.
    var takesEarlyData: Bool { isEarly }
}

extension QUICClientConnection {
    /// Takes the ticket's key and its server's limits, if there may be early data.
    mutating func startEarlyData() {
        guard let secret = tls.earlySecret, let encoded = tls.rememberedTransportParameters, let parameters = try? QUICTransportParameters(encoded.span.bytes) else { return }
        // (The others aren't for a later connection: identifiers, delays, the reset token.)
        var limits = QUICTransportParameters()
        limits.copyLimits(of: parameters)
        // What this connection doesn't use isn't remembered, and a server that stopped offering it breaks no promise. (Remembering datagrams' limit is a client's choice:
        // RFC 9221, 3.)
        if configuration.maximumDatagramFrameByteCount == 0 { limits.maximumDatagramFrameSize = 0 }
        if configuration.reliableResets.isEmpty { limits.reliableResets = [] }
        remembered = HeapBlock(limits)
        peerParameters = limits
        openLimit = [limits.initialMaximumStreamsBidirectional, limits.initialMaximumStreamsUnidirectional]
        sendLimit = limits.initialMaximumData
        spaces[2].setSendKeys(secret)
        isEarly = true
    }

    /// The server doesn't take it, and hasn't read any: nothing more goes out until there are 1-RTT keys, and then all of it from the start.
    mutating func refuseEarlyData() {
        isEarly = false
        finalEarlyByteCount = UInt32(clamping: sent)
        spaces[2].dropSendKeys()
        recovery.bytesInFlight &-= spaces[2].forgetSent()
        (sent, sendLimit, blockedLimit) = (0, 0, .max)
        openLimit = [0, 0]
        for index in 0..<streams.count {
            let count = streams[index].send.byteCount
            streams[index].rewind(givingBackTo: &rings.blocks)
            released &+= count &- streams[index].send.byteCount
        }
        // (`settleEarlyData()` queues them all.)
    }

    /// The handshake is complete, `peerParameters` the server's: those a server that took early data had promised must still hold (RFC 9000, 7.4.1).
    mutating func settleEarlyData() throws(QUICConnectionError) {
        guard !remembered.isEmpty else { return }
        if tls.isEarlyDataAccepted {
            guard peerParameters.keepsLimits(of: remembered.value) else { throw .protocolError(.protocolViolation) }
            finalEarlyByteCount = UInt32(clamping: sent)
            isEarlyDataAccepted = true
        }
        remembered.release()
        isEarly = false
        firstFullNumber = spaces[2].nextNumber
        for index in 0..<streams.count {
            let isBidirectional = streams[index].id & 2 == 0
            streams[index].sendLimit = isBidirectional ? peerParameters.initialMaximumStreamDataBidirectionalRemote : peerParameters.initialMaximumStreamDataUnidirectional
            // Bytes were to arrive by an extension the server that didn't take the early data may no longer have.
            if !supportsReliableReset, streams[index].reliableSize > 0, streams[index].sendState == .reset { resetSending(index, code: streams[index].resetCode) }
        }
        holdStreams()
        queueAll()
        if wantsStreams, opened[0] < openLimit[0] || opened[1] < openLimit[1] {
            wantsStreams = false
            events.append(.streamsAvailable)
        }
    }

    /// Notes whether streams opened for early data are more than the server allows now: they wait until it allows them.
    mutating func holdStreams() { hasHeldStreams = opened[0] > openLimit[0] || opened[1] > openLimit[1] }

    /// Whether a stream, one of this side's, is one of those.
    func isHeld(_ id: UInt64) -> Bool { hasHeldStreams && id & 1 == 0 && id &>> 2 >= openLimit[Int(id &>> 1 & 1)] }
}

extension QUICStream {
    /// None of what was sent arrived, and it's all to be sent as if it were new.
    mutating func rewind(givingBackTo pool: inout BlockPool) {
        blockedLimit = .max
        switch sendState {
        case .open, .finished:
            send.rewind()
            isEndPending = sendState == .finished
        case .reset:
            if reliableSize > 0 {
                send.rewind()
                send.cut(at: reliableSize, givingBackTo: &pool)
            }
            resetSize = reliableSize
            isResetPending = true
        case .done: break
        }
        if receiveState == .stopped { isStopPending = true }
    }
}

extension QUICTransportParameters {
    /// Takes over what a client goes by before it has the server's new ones (RFC 9000, 7.4.1).
    mutating func copyLimits(of other: Self) {
        initialMaximumData = other.initialMaximumData
        initialMaximumStreamDataBidirectionalLocal = other.initialMaximumStreamDataBidirectionalLocal
        initialMaximumStreamDataBidirectionalRemote = other.initialMaximumStreamDataBidirectionalRemote
        initialMaximumStreamDataUnidirectional = other.initialMaximumStreamDataUnidirectional
        initialMaximumStreamsBidirectional = other.initialMaximumStreamsBidirectional
        initialMaximumStreamsUnidirectional = other.initialMaximumStreamsUnidirectional
        activeConnectionIDLimit = other.activeConnectionIDLimit
        maximumDatagramFrameSize = other.maximumDatagramFrameSize
        reliableResets = other.reliableResets
    }

    /// Whether none of those is less than in `other`.
    func keepsLimits(of other: Self) -> Bool {
        initialMaximumData >= other.initialMaximumData
            && initialMaximumStreamDataBidirectionalLocal >= other.initialMaximumStreamDataBidirectionalLocal
            && initialMaximumStreamDataBidirectionalRemote >= other.initialMaximumStreamDataBidirectionalRemote
            && initialMaximumStreamDataUnidirectional >= other.initialMaximumStreamDataUnidirectional
            && initialMaximumStreamsBidirectional >= other.initialMaximumStreamsBidirectional
            && initialMaximumStreamsUnidirectional >= other.initialMaximumStreamsUnidirectional
            && activeConnectionIDLimit >= other.activeConnectionIDLimit
            && maximumDatagramFrameSize >= other.maximumDatagramFrameSize
            && (allowsResetStreamAt || !other.allowsResetStreamAt)
    }
}
