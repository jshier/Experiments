import Bytes
package import BytesCrypto

// Early data (0-RTT; RFC 8446, 2.3, 4.2.10, and 8): what goes out with a ClientHello that offers a ticket, by the ticket's key alone. Over records here; QUIC has
// packets of its own for it, and takes only the key (RFC 9001, 4.6).
//
// Nothing about it is as safe as the rest. Whoever recorded it can send it again, to this server or another one with its keys, and whoever learns the ticket's
// key reads it. So it's for requests that do no harm when they're made twice, and only when the caller says so.

/// The early data one ClientHello offers.
struct TLSEarlyData {
    /// What the server must go on with to take it: the ticket's.
    let suite: TLSCipherSuite, applicationProtocol: [UInt8]?
    let maximumByteCount: Int
    /// The ticket's, over QUIC.
    let quicTransportParameters: [UInt8]?
    /// Whether the server's EncryptedExtensions said that it takes it.
    var isAccepted = false

    /// The message that ends it.
    static var end: InlineArray<4, UInt8> { [TLSHandshakeType.endOfEarlyData.rawValue, 0, 0, 0] }

    init?(_ configuration: TLSClientConfiguration) {
        guard configuration.earlyDataByteCount > 0, let ticket = configuration.usableTicketOffer?.ticket else { return nil }
        suite = ticket.cipherSuite
        applicationProtocol = ticket.applicationProtocol
        maximumByteCount = configuration.earlyDataByteCount
        quicTransportParameters = ticket.quicTransportParameters
    }

    /// What protects it.
    ///
    /// - Parameter clientHello: The first one, its binder in place.
    static func secret(_ ticket: TLSSessionTicket, _ clientHello: [UInt8]) -> TLSSecret {
        let suite = ticket.cipherSuite
        var transcript = TLSTranscript(suite: suite)
        transcript.add(clientHello.span.bytes)
        let hash = transcript.hash
        var schedule = ticket.key.withBytes { TLSKeySchedule(suite: suite, preSharedKey: $0) }
        defer { schedule.clear() }
        return schedule.secret("c e traffic", transcriptHash: hash.bytes)
    }
}

extension TLSClientConfiguration {
    /// The early data that may go with the ticket offered; 0 for none. The server must choose the same suite and application protocol again
    /// (RFC 8446, 4.2.10): both have to be offered. Over QUIC a limit only says that there may be some: its own flow control counts it (RFC 9001, 4.6.1).
    var earlyDataByteCount: Int {
        guard offersEarlyData, let ticket = usableTicketOffer?.ticket, cipherSuites.contains(ticket.cipherSuite),
              ticket.applicationProtocol.map(applicationProtocols.contains) ?? applicationProtocols.isEmpty else { return 0 }
        return Int(min(ticket.maximumEarlyDataByteCount, 1 << 30))
    }
}

package extension TLSClientHandshake {
    /// What protects QUIC's 0-RTT packets, until they're refused or the handshake is over; nil if none are offered.
    var earlySecret: TLSSecret? { isEarlyDataRefused ? nil : secrets.value.earlySecret }
    /// The server's transport parameters on the connection the ticket is from: what 0-RTT packets have to go by.
    var rememberedTransportParameters: [UInt8]? { earlyData?.quicTransportParameters }
    /// Whether the server took the early data. To be believed only once the handshake is complete.
    var isEarlyDataAccepted: Bool { earlyData?.isAccepted ?? false }

    /// EncryptedExtensions' early_data: nothing in it, and only as an answer to a ClientHello that offered some with the ticket the server took.
    internal mutating func acceptEarlyData(_ contents: RawSpan) throws(TLSAlert) {
        guard contents.isEmpty else { throw .decodeError }
        guard isResumed, let suite = earlyData?.suite, suite == cipherSuite else { throw .illegalParameter }
        earlyData!.isAccepted = true
    }
}

public extension TLSClientConnection {
    /// How much ``sendEarlyData(_:)`` takes: 0 unless ``TLSClientConfiguration/offersEarlyData`` is set, the ticket offered allows some, and neither early
    /// data nor an answer from the server has been there yet.
    var earlyDataCapacity: Int {
        guard failure == nil, !isWriteClosed, handshake.version == nil, sentEarlyDataByteCount == 0, let earlyData = handshake.earlyData else { return 0 }
        return earlyData.maximumByteCount
    }

    /// Sends `data` along with the ClientHello, before the server has said anything: ``write(_:into:)`` writes both. Only for what may happen twice: anyone can
    /// send it to the server again.
    ///
    /// The server may leave it aside. Once ``status`` is `.connected`, ``isEarlyDataAccepted`` says whether it did: then the same is to be sent again, as any
    /// other data, if ``applicationProtocol`` is still the one it's written for (``earlyApplicationProtocol``).
    ///
    /// - Parameter data: All of it: there's one call.
    /// - Returns: `false`, and nothing is sent, if it's empty or more than ``earlyDataCapacity``.
    mutating func sendEarlyData(_ data: RawSpan) -> Bool {
        guard !data.isEmpty, data.byteCount <= earlyDataCapacity, handshake.secrets.value.earlySecret != nil else { return false }
        // RFC 8446, D.4: before the first record that's protected.
        queueChangeCipherSpec()
        erasingDeadStack { sealEarlyData(data) }
        sentEarlyDataByteCount = data.byteCount
        return true
    }

    private mutating func sealEarlyData(_ data: RawSpan) {
        guard let secret = handshake.secrets.value.earlySecret else { return }
        var offset = 0
        earlyProtection.value = TLSRecordProtection(secret: secret)
        while offset < data.byteCount {
            let end = min(offset &+ TLSRecord.maximumPlaintext, data.byteCount)
            Self.seal(data.extracting(offset..<end), .applicationData, &earlyProtection.value!, into: &pending)
            offset = end
        }
    }

    /// Whether the server took the early data. To be believed only once ``status`` is `.connected`.
    var isEarlyDataAccepted: Bool { handshake.earlyData?.isAccepted ?? false }

    /// The application protocol that early data is written for: the ticket's.
    var earlyApplicationProtocol: [UInt8]? { handshake.earlyData?.applicationProtocol }
}

extension TLSClientConnection {
    /// Queues EndOfEarlyData, the last under the early data's key, if the server took it.
    mutating func endEarlyData() {
        if isEarlyDataAccepted, let secret = handshake.secrets.value.earlySecret {
            if earlyProtection.value == nil { earlyProtection.value = TLSRecordProtection(secret: secret) }
            let end = TLSEarlyData.end
            Self.seal(end.span.bytes, .handshake, &earlyProtection.value!, into: &pending)
        }
        earlyProtection.clear()
        forget(&handshake.secrets.value.earlySecret)
    }
}
