import Bytes
public import BytesCrypto

// (TLS 1.2's sessions are in TLS12Resumption.swift, kept as the same type.)
//
// Resumption (RFC 8446, 2.2 and 4.6.1): what a server's NewSessionTicket leaves behind, and what a later ClientHello offers from it. Always with
// a key exchange of its own (`psk_dhe_ke`), so that a ticket's key, once it's known to somebody, opens nothing of what follows.

/// What a server gave for a later connection to it: a TLS 1.3 session ticket, and the key it stands for; or a TLS 1.2 session.
///
/// A connection resumed with it shows no certificate: the server proves instead that it's the one that gave the ticket. So a ticket is as good as
/// the judgement ``certificateChain`` was given then: offer it only where that judgement would be the same (the same roots, names, pins,
/// and client identity), and only once (RFC 8446, C.4: twice lets anyone who listens connect the two).
///
/// ```swift
/// configuration.requestsTickets = true
/// // … connect, exchange; after receiving:
/// tickets += connection.takeTickets(at: now)
/// // Later, in another connection's configuration:
/// if let ticket = tickets.popLast() { configuration.resume(ticket, now: now) }
/// ```
public struct TLSSessionTicket: Sendable {
    /// Bytes that are written over when the last ticket that has them goes.
    final class Key: @unchecked Sendable {
        // (`@unchecked`: only `deinit` changes it, when nobody else is left.)
        private var storage: [UInt8]

        init(_ secret: TLSSecret) { storage = [UInt8](copying: secret.bytes) }
        init(_ secret: RawSpan) { storage = [UInt8](copying: secret) }
        deinit { secureZero(&storage) }

        func withBytes<R>(_ body: (RawSpan) -> R) -> R {
            let bytes = storage // The array itself, held for the call.
            return body(bytes.span.bytes)
        }
    }

    /// The longest a ticket may be used, whatever the server says: seven days, in seconds (RFC 8446, 4.6.1).
    public static var maximumLifetime: UInt32 { 604_800 }
    /// The longest one kept: longer ones would make a ClientHello of many packets.
    static var maximumByteCount: Int { 8 << 10 }
    /// The most that wait in a connection to be taken.
    static var maximumPendingCount: Int { 4 }

    /// What the server recognizes it by; empty for a TLS 1.2 session that it knows by an ID.
    public let ticket: [UInt8]
    let key: Key
    /// The cipher suite of the connection it came on: a later one's needs the same hash. (With TLS 1.2, the one with the same protection.)
    public let cipherSuite: TLSCipherSuite
    /// How long the server takes it, in seconds: at most ``maximumLifetime``.
    public let lifetime: UInt32
    let ageAdd: UInt32
    /// When the first of the line of tickets it's from was taken, whose connection had certificates: seven days after that, there's to be a full
    /// handshake again, however often the server has renewed it.
    let authenticatedAt: UInt64
    /// When it was taken from the connection, in nanoseconds of the caller's clock.
    public let receivedAt: UInt64
    /// The server's name, as the configuration had it.
    public let serverName: String
    /// The application protocol of the connection it came on.
    public let applicationProtocol: [UInt8]?
    /// The early data the server takes with it, in bytes; 0 for none.
    public let maximumEarlyDataByteCount: UInt32
    /// The certificates the server proved itself with, on the connection the first of a line of tickets came on.
    public let certificateChain: [[UInt8]]
    /// The server's QUIC transport parameters then, encoded; nil for a ticket that came over TCP, which is of no use over QUIC, and the other way around.
    public let quicTransportParameters: [UInt8]?
    /// What else there is to a TLS 1.2 session; nil for TLS 1.3's tickets.
    let tls12: TLS12Session?
    /// The version of TLS it's good for, and no other.
    public var version: TLSVersion { tls12 == nil ? .tls1_3 : .tls1_2 }

    /// Whether it's past its lifetime.
    ///
    /// - Parameter now: The time, by the clock it was taken with.
    public func isExpired(now: UInt64) -> Bool {
        guard now >= receivedAt, now >= authenticatedAt else { return true }
        let longest = tls12 == nil ? Self.maximumLifetime : TLS12Session.maximumLifetime
        return (now &- receivedAt) / 1_000_000_000 >= UInt64(lifetime) || (now &- authenticatedAt) / 1_000_000_000 >= UInt64(longest)
    }
}

/// A ticket as a ClientHello offers it.
struct TLSTicketOffer {
    let ticket: TLSSessionTicket
    /// `obfuscated_ticket_age`: the milliseconds since it came, plus a number only the server knows it by.
    let obfuscatedAge: UInt32

    var suite: TLSCipherSuite { ticket.cipherSuite }

    /// pre_shared_key's contents, the binder zeros (RFC 8446, 4.2.11).
    func append(to contents: inout [UInt8]) {
        contents.appendVector(Byte2.self) { identities in
            identities.appendVector(Byte2.self) { $0.append(contentsOf: ticket.ticket) }
            identities.append(bigEndian: UInt16(obfuscatedAge >> 16))
            identities.append(bigEndian: UInt16(truncatingIfNeeded: obfuscatedAge))
        }
        contents.appendVector(Byte2.self) { binders in
            binders.appendVector(Byte.self) { $0.append(contentsOf: repeatElement(0, count: suite.hashByteCount)) }
        }
    }

    /// Fills in the binder at the end of `hello` (RFC 8446, 4.2.11.2): a MAC, by the ticket's key, of everything before the binders.
    ///
    /// - Parameter transcript: What came before `hello`: nothing, or a first ClientHello's hash and the HelloRetryRequest.
    func bind(_ hello: inout [UInt8], after transcript: TLSTranscript?) {
        let hashByteCount = suite.hashByteCount
        var transcript = transcript ?? TLSTranscript(suite: suite)
        let nothing = TLSTranscript(suite: suite).hash
        transcript.add(hello.span.bytes.extracting(first: hello.count &- hashByteCount &- 3)) // The binders' two lengths go too.
        let binderKey = ticket.key.withBytes { TLSKeySchedule(suite: suite, preSharedKey: $0) }.secret("res binder", transcriptHash: nothing.bytes)
        let hash = transcript.hash
        let binder = binderKey.finishedKey.verifyData(transcriptHash: hash.bytes)
        var span = hello.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        raw.copyBytes(from: binder.bytes, toByteOffset: raw.byteCount &- hashByteCount)
    }
}

/// A NewSessionTicket's fields, until there's a time to go with them.
struct TLSTicketFields {
    var lifetime: UInt32 = 0
    var ageAdd: UInt32 = 0
    var nonce: [UInt8] = []
    var ticket: [UInt8] = []
    var maximumEarlyDataByteCount: UInt32 = 0
    var key: TLSSessionTicket.Key?
    /// A TLS 1.2 session; and one that's just been resumed, and stays what it was.
    var tls12: TLS12Session?
    var same: TLSSessionTicket?

    /// - Parameter body: The message's, without its header.
    /// - Throws: `.decodeError`, or `.illegalParameter` for an extension that's there twice.
    init(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        lifetime = try reader.uint32()
        ageAdd = try reader.uint32()
        nonce = try [UInt8](copying: reader.vector(Byte.self))
        let identity = try reader.vector(Byte2.self)
        guard !identity.isEmpty else { throw .decodeError }
        var extensions = try TLSExtensionReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            guard type == TLSExtensionType.earlyData else { continue } // RFC 8446, 4.6.1: unknown ones are ignored.
            var limit = TLSMessageReader(contents)
            maximumEarlyDataByteCount = try limit.uint32()
            try limit.expectEnd()
        }
        // (Not copied when it won't be kept.)
        if identity.byteCount <= TLSSessionTicket.maximumByteCount { ticket = [UInt8](copying: identity) }
    }
}

public extension TLSClientConfiguration {
    /// Offers to resume the session `ticket` is of, in place of any offered before; the server may still want a full handshake.
    ///
    /// - Parameters:
    ///   - ticket: A ticket nobody has used yet, from a connection whose server was judged as this one's would be.
    ///   - now: The time, by the clock ``TLSClientConnection/takeTickets(at:)`` was given.
    /// - Returns: `false`, and nothing is offered, if it has expired, is another server's or the other transport's, or has a hash that no cipher suite offered has.
    ///   Set the name, the suites, the versions, and QUIC's parameters first. (QUIC's connection sets its own: there the transport is checked when it starts.)
    @discardableResult
    mutating func resume(_ ticket: TLSSessionTicket, now: UInt64) -> Bool {
        ticketOffer = nil
        guard !ticket.isExpired(now: now), ticket.serverName == serverName else { return false }
        if let session = ticket.tls12 {
            guard canResume(session) else { return false }
        } else {
            guard offersTLS13, cipherSuites.contains(where: { $0.hashByteCount == ticket.cipherSuite.hashByteCount }) else { return false }
        }
        let age = UInt32(truncatingIfNeeded: (now &- ticket.receivedAt) / 1_000_000)
        ticketOffer = TLSTicketOffer(ticket: ticket, obfuscatedAge: age &+ ticket.ageAdd)
        return true
    }
}

extension TLSClientConfiguration {
    /// The ticket that goes into the ClientHello: one for the other transport doesn't.
    var usableTicketOffer: TLSTicketOffer? {
        guard let ticketOffer, ticketOffer.ticket.tls12 == nil, (ticketOffer.ticket.quicTransportParameters != nil) == (quicTransportParameters != nil) else { return nil }
        return ticketOffer
    }
}

extension TLSClientHandshake {
    /// Keeps the resumption secret, for the tickets that may come: `transcript` is the whole handshake's, this side's Finished included.
    mutating func prepareForTickets(_ schedule: TLSKeySchedule, _ transcript: TLSTranscript) {
        let hash = transcript.hash
        resumptionSecret = TLSSessionTicket.Key(schedule.secret("res master", transcriptHash: hash.bytes))
    }

    /// Handles a NewSessionTicket's body: skipped if none was asked for, else checked whether or not it's kept.
    mutating func receiveTicket(_ body: RawSpan) throws(TLSAlert) {
        guard configuration.requestsTickets else { return }
        var fields = try TLSTicketFields(body)
        // RFC 9001, 4.6.1: over QUIC it can't be anything else.
        if configuration.quicTransportParameters != nil, fields.maximumEarlyDataByteCount != 0, fields.maximumEarlyDataByteCount != .max {
            hasForbiddenEarlyDataLimit = true
            throw .illegalParameter
        }
        guard let resumptionSecret, let suite = cipherSuite, fields.lifetime > 0, !fields.ticket.isEmpty, tickets.count < TLSSessionTicket.maximumPendingCount else { return }
        let nonce = fields.nonce
        fields.key = resumptionSecret.withBytes { secret in
            TLSSessionTicket.Key(TLSSecret(secret, suite: suite).derive("resumption", transcriptHash: nonce.span.bytes))
        }
        tickets.append(fields)
    }

    /// Whether the server has given tickets that nobody has taken yet.
    public var hasTickets: Bool { !tickets.isEmpty }

    /// The tickets the server has given since the last time, the newest last: right after what brought them, since their age counts from here.
    ///
    /// - Parameter time: Now, in nanoseconds, by any clock that doesn't go back.
    /// - Returns: The tickets; none unless ``TLSClientConfiguration/requestsTickets`` was set.
    public mutating func takeTickets(at time: UInt64) -> [TLSSessionTicket] {
        var taken: [TLSTicketFields] = []
        swap(&taken, &tickets)
        let serverName = configuration.serverName
        let authenticatedAt = resumedFrom ?? time
        return taken.compactMap { fields in
            if let same = fields.same { return same }
            guard let key = fields.key, let cipherSuite = cipherSuite ?? fields.tls12?.suite.protection else { return nil }
            return TLSSessionTicket(
                ticket: fields.ticket, key: key, cipherSuite: cipherSuite, lifetime: min(fields.lifetime, TLSSessionTicket.maximumLifetime), ageAdd: fields.ageAdd,
                authenticatedAt: authenticatedAt, receivedAt: time, serverName: serverName, applicationProtocol: applicationProtocol, maximumEarlyDataByteCount: fields.maximumEarlyDataByteCount,
                certificateChain: certificateChain, quicTransportParameters: peerTransportParameters, tls12: fields.tls12
            )
        }
    }
}

public extension TLSClientConnection {
    /// Whether the handshake resumed a session: then ``certificateChain`` is the one the ticket's first connection was judged by, and nothing was asked about it.
    var isResumed: Bool { handshake.isResumed }

    /// Whether the server has given tickets that nobody has taken yet.
    var hasTickets: Bool { handshake.hasTickets }

    /// The tickets the server has given since the last time: as ``TLSClientHandshake/takeTickets(at:)``. Servers send them right after the handshake, or
    /// any time later: ask after each ``receive(_:into:)``.
    mutating func takeTickets(at time: UInt64) -> [TLSSessionTicket] { handshake.takeTickets(at: time) }
}

extension TLSClientConnection {
    /// Hands the record layer's tickets to the handshake, which knows what they're made from.
    mutating func receiveTickets() throws(TLSClientError) {
        for body in opener!.takeTickets() {
            do throws(TLSAlert) { try handshake.receiveTicket(body.span.bytes) } catch { throw fail(.failed(error)) }
        }
    }
}

extension TLSMessageReader {
    @_lifetime(self: copy self)
    mutating func uint32() throws(TLSAlert) -> UInt32 {
        do throws(BytesError) { return try reader.read(UInt32.self) } catch { throw .decodeError }
    }
}
