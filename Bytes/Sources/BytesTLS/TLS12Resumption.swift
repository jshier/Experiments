import Bytes
import BytesCrypto

// TLS 1.2's sessions: by a ticket (RFC 5077), or by an ID that the server remembers them by (RFC 5246, 7.3). A handshake that goes on with one has neither
// certificate nor key exchange: the master secret is the session's, the keys are new, by both randoms. The server is done first:
//
//     ClientHello (the ticket, or the ID)  →
//                                          ←  ServerHello (the client's ID), NewSessionTicket if there's another, ChangeCipherSpec, Finished
//     ChangeCipherSpec, Finished           →
//
// Whoever learns the master secret, from the server's ticket key too, reads all the connections of a session: TLS 1.2 has nothing against that but not keeping one for long.
// Only sessions with the extended master secret are kept (RFC 7627, 5.3: without it a server in the middle can have two connections agree on one).

/// What there's more to a TLS 1.2 session than a ticket and a key.
struct TLS12Session: Sendable {
    let suite: TLS12CipherSuite
    /// What the server knows it by, without a ticket.
    let id: [UInt8]

    /// How long one is used at most, in seconds (RFC 5246, F.1.4).
    static var maximumLifetime: UInt32 { 86400 }
    /// How long if the server doesn't say.
    static var usualLifetime: UInt32 { 7200 }
}

extension TLSClientConfiguration {
    /// The session of TLS 1.2 that the ClientHello offers.
    var usableSession12: TLSSessionTicket? {
        guard let ticket = ticketOffer?.ticket, ticket.tls12 != nil, offersTLS12 else { return nil }
        return ticket
    }

    /// Whether there's a use for a session of TLS 1.2.
    func canResume(_ session: TLS12Session) -> Bool { offersTLS12 && tls12CipherSuites.contains(session.suite) }
}

extension TLSClientHandshake {
    /// ServerHello repeated the ID that came with the session offered: the server goes on with it.
    mutating func resume12(_ session: TLSSessionTicket) throws(TLSAlert) {
        // RFC 5246, 7.4.1.3, and RFC 7627, 5.3: the suite is the session's, and so is the extended master secret.
        guard var tls12, tls12.suite == session.tls12?.suite else { throw .illegalParameter }
        guard tls12.hasExtendedMasterSecret else { throw .handshakeFailure }
        var secret = session.key.withBytes { TLS12MasterSecret($0, suite: tls12.suite) }
        tls12.keys = secret.keys(clientRandom: clientRandom, serverRandom: tls12.serverRandom)
        tls12.secret = secret
        secureZero(&secret)
        tls12.messages = nil
        self.tls12 = tls12
        resumedFrom = session.authenticatedAt
        certificateChain = session.certificateChain
        shares.clear()
        state = tls12.givesTicket ? .ticket12 : .finished12
    }

    /// A NewSessionTicket's body, which comes before the server's ChangeCipherSpec (RFC 5077, 3.3): an empty one if the server has changed its mind.
    mutating func handleTicket12(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        let lifetime = try reader.uint32(), ticket = try reader.vector(Byte2.self)
        try reader.expectEnd()
        guard ticket.byteCount <= TLSSessionTicket.maximumByteCount else { return }
        tls12?.ticket = (lifetime, [UInt8](copying: ticket))
    }

    /// The server's Finished; and this side's, if the server's is the first.
    mutating func handleFinished12(_ message: RawSpan, _ body: RawSpan) throws(TLSAlert) {
        guard var secret = tls12?.secret, var transcript else { throw .internalError }
        defer { secureZero(&secret) }
        guard body.byteCount == 12 else { throw .decodeError }
        let hash = transcript.hash
        let expected = secret.verifyData(isClient: false, transcriptHash: hash.bytes)
        guard constantTimeEquals(body, expected.span.bytes) else { throw .decryptError }
        if isResumed {
            transcript.add(message)
            let hash = transcript.hash
            let verifyData = secret.verifyData(isClient: true, transcriptHash: hash.bytes)
            handshakeOutput.appendMessage(.finished) { $0.append(copying: verifyData.span.bytes) }
        }
        keepSession12(secret)
        if tls12 != nil { forget(&tls12!.secret) }
        tls12?.ticket = nil
        session12 = nil
        self.transcript = nil
        state = .complete
    }

    /// Has the session where ``takeTickets(at:)`` finds it, if it may be gone on with.
    private mutating func keepSession12(_ secret: TLS12MasterSecret) {
        guard configuration.requestsTickets, let tls12, tls12.hasExtendedMasterSecret else { return }
        let ticket = tls12.ticket?.ticket ?? []
        if ticket.isEmpty, isResumed, let session12 {
            // Servers renew few of them: it's the same one, as old as it was.
            return tickets.append(TLSTicketFields(same: session12))
        }
        guard !ticket.isEmpty || !tls12.serverSessionID.isEmpty else { return }
        var fields = TLSTicketFields(TLS12Session(suite: tls12.suite, id: ticket.isEmpty ? tls12.serverSessionID : []), SecretBytes(copying: secret.storage.span.bytes))
        fields.ticket = ticket
        if let lifetime = tls12.ticket?.lifetime, lifetime > 0 { fields.lifetime = min(lifetime, TLS12Session.maximumLifetime) }
        tickets.append(fields)
    }
}

extension TLSTicketFields {
    init(_ session: TLS12Session, _ key: SecretBytes) {
        tls12 = session
        self.key = key
        lifetime = TLS12Session.usualLifetime
    }

    init(same session: TLSSessionTicket) { same = session }
}
