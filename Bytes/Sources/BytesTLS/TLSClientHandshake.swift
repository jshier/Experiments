import Bytes
public import BytesCrypto

// TLS 1.3's client handshake (RFC 8446, 2 and 4) as messages in and out at each encryption level: no records and no I/O,
// so TCP (`TLSClientConnection`) and QUIC (RFC 9001's CRYPTO frames) drive the same state machine. What resumption adds is in
// `TLSSessionTicket.swift`.
//
// Unless told not to, it offers TLS 1.2 as well; a server that chooses it is `TLS12ClientHandshake.swift`'s.
//
// Strict where RFC 8446 lets a client be: a message out of order, at another level than its own, or sharing a flight's
// bytes with a key change fails with the alert the RFC names, and a failure is final.

/// Which keys protect a handshake message (RFC 9001, 4; RFC 8446's epochs).
public enum TLSEncryptionLevel: UInt8, Sendable, CaseIterable {
    /// ClientHello, ServerHello, HelloRetryRequest: unprotected over TCP, QUIC's Initial packets.
    case initial
    /// The rest of the handshake: the handshake traffic secrets.
    case handshake
    /// What follows it: the application traffic secrets (QUIC's 1-RTT).
    case application
}

/// Who sends what a secret protects.
public enum TLSSender: Sendable, CaseIterable {
    case client, server
}

/// A version of the protocol this client has.
public enum TLSVersion: UInt16, Sendable, CaseIterable, Comparable {
    case tls1_2 = 0x0303
    case tls1_3 = 0x0304

    public static func <(a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What a key usage in a server's certificate has to allow. (Without one it allows everything.)
public enum ServerKeyUsage: Sendable {
    /// Signatures (`digitalSignature`), since that's what the key is for: RFC 8446, 4.4.2.2, and RFC 5246, 7.4.3.
    case strict
    /// Anything, in the handshake, but for a key for elliptic curves in TLS 1.2, which has to be for signatures; for ``CertificateVerifier`` signatures, encrypting keys, or agreeing on one (`digitalSignature`, `keyEncipherment`,
    /// `keyAgreement`): as OpenSSL has it, and with it curl. Old RSA certificates are for `keyEncipherment` alone, for the key exchange that TLS 1.3 dropped.
    ///
    /// What it costs: such a key may be one that some old server still decrypts with, and a server that says too much about what it makes of a ciphertext (Bleichenbacher's
    /// attack, ROBOT) gives signatures by it too. Whoever can have one made in time, by any server with that key, can then be this one. A key that's for
    /// signatures alone is never used to decrypt, which is what the rule is for.
    case asOpenSSL
}

/// What a client asks for.
public struct TLSClientConfiguration: Sendable {
    /// The server's name, for the server_name extension: ASCII (A-labels). An IP address, or anything else that isn't a
    /// DNS name, isn't sent (RFC 6066, 3). Checking the certificate against it is the caller's.
    public var serverName: String
    /// The application protocols offered (ALPN, RFC 7301), most wanted first: `h2`, `http/1.1`. Each 1 to 255 bytes.
    /// None offered when empty.
    public var applicationProtocols: [[UInt8]]
    /// QUIC's transport parameters, encoded (RFC 9001, 8.2). Setting them makes this a QUIC handshake: no compatibility
    /// mode, a server without transport parameters or an application protocol in common refused, and KeyUpdate forbidden.
    public var quicTransportParameters: [UInt8]?
    /// The oldest version accepted. QUIC has TLS 1.3 only, whatever this says.
    public var minimumVersion: TLSVersion
    /// The newest version offered: TLS 1.3 unless the server is to be kept from it.
    public var maximumVersion: TLSVersion

    /// The key exchange groups offered, most wanted first. The first one's key goes with the ClientHello, and X25519's with the hybrid's; a
    /// server that wants another asks for it, which costs a round trip.
    ///
    /// The default, all of them, starts with X25519MLKEM768: a key exchange that a quantum computer can't undo later, from what was recorded
    /// today, unless ML-KEM-768 and X25519 both fall. It makes the ClientHello 1,220 bytes longer. TLS 1.3 only.
    public var keyExchangeGroups = TLSNamedGroup.allCases
    /// TLS 1.3's cipher suites offered, most wanted first: by default the fastest here.
    public var cipherSuites = TLSClientHandshake.cipherSuites
    /// TLS 1.2's.
    public var tls12CipherSuites = TLSClientHandshake.cipherSuites12

    /// The signature schemes offered, most wanted first: what a server may prove its key with, and this side a client certificate's.
    public var signatureSchemes = TLSSignatureScheme.allCases

    /// Who the client is, for a server that asks; without one it's told that there's none.
    public var identity: TLSClientIdentity?

    /// Whether the server is asked for its certificate's status, an OCSP response that its issuer signed (RFC 6066, 8): it's in
    /// ``TLSClientConnection/certificateStatus`` if the server has one. ``CertificateVerifier/verifyStatus(_:chain:unixTime:)`` checks it.
    public var requestsCertificateStatus = false

    /// Whether the server is told that tickets are wanted, for later connections to resume this one's session: it gives none otherwise.
    /// ``TLSClientConnection/takeTickets(at:)`` has them.
    public var requestsTickets = false
    /// Whether ``TLSClientConnection/sendEarlyData(_:)`` may be used, if the ticket offered allows it; over QUIC, whether 0-RTT packets may carry streams.
    public var offersEarlyData = false
    /// Whether ``TLSClientConnection/secret(_:_:)`` goes on having the traffic secrets once the connection has its keys: otherwise they're
    /// cleared then. (A ``keyLog`` needs none of that.)
    public var keepsTrafficSecrets = false
    /// Takes the lines of a key log in NSS's format, which programs such as Wireshark read to decrypt what they've recorded (`SSLKEYLOGFILE`): each as soon as its
    /// secret is there, so that a handshake that fails has its own too, and with the line's end. Nil, the default, for none.
    ///
    /// Whoever has the lines can read all of the connection. A line is there only during the call, and cleared then.
    ///
    /// TLS 1.3 and QUIC have `CLIENT_HANDSHAKE_TRAFFIC_SECRET`, `SERVER_HANDSHAKE_TRAFFIC_SECRET`, `CLIENT_TRAFFIC_SECRET_0`, `SERVER_TRAFFIC_SECRET_0`, and
    /// `EXPORTER_SECRET`, and with early data offered `CLIENT_EARLY_TRAFFIC_SECRET`; TLS 1.2 has `CLIENT_RANDOM`.
    public var keyLog: (@Sendable (_ line: RawSpan) -> Void)?
    /// Whether a server's certificate must be one for signatures. Whoever checks it by a ``CertificateVerifier`` gives that the same.
    public var serverKeyUsage = ServerKeyUsage.strict
    /// What ``resume(_:now:)`` was given.
    var ticketOffer: TLSTicketOffer?

    var offersTLS13: Bool { maximumVersion == .tls1_3 || quicTransportParameters != nil }
    var offersTLS12: Bool { minimumVersion == .tls1_2 && quicTransportParameters == nil }

    /// Whether the key usage of the server's certificate lets it sign its handshake.
    func allowsSignatures(by certificate: borrowing X509Certificate) -> Bool {
        serverKeyUsage == .asOpenSSL || certificate.keyUsage?.contains(.digitalSignature) ?? true
    }

    /// Whether the ClientHello lists `group`.
    func offers(_ group: TLSNamedGroup) -> Bool { keyExchangeGroups.contains(group) && (group != .x25519MLKEM768 || offersTLS13) }

    /// A configuration.
    ///
    /// - Parameters:
    ///   - serverName: The server's name.
    ///   - applicationProtocols: The protocols to offer, such as `[Array("http/1.1".utf8)]`.
    ///   - quicTransportParameters: The encoded transport parameters, for QUIC.
    ///   - minimumVersion: The oldest version accepted.
    ///   - maximumVersion: The newest version offered.
    ///   - offersPostQuantumKeyExchange: Whether X25519MLKEM768 is offered.
    public init(
        serverName: String, applicationProtocols: [[UInt8]] = [], quicTransportParameters: [UInt8]? = nil,
        minimumVersion: TLSVersion = .tls1_2, maximumVersion: TLSVersion = .tls1_3, offersPostQuantumKeyExchange: Bool = true
    ) {
        if !offersPostQuantumKeyExchange { keyExchangeGroups.removeAll { $0 == .x25519MLKEM768 } }
        self.minimumVersion = minimumVersion
        self.maximumVersion = maximumVersion
        self.serverName = serverName
        self.applicationProtocols = applicationProtocols
        self.quicTransportParameters = quicTransportParameters
    }

    /// The name as the server_name extension takes it, or nil if it isn't a DNS name: letters, digits, `-`, `_`, and
    /// dots, without a final one; not an address (a `:`, or a last label of digits or `0x…`, as URLs tell IPv4 apart).
    package var serverNameIndication: [UInt8]? {
        var name = Array(serverName.utf8)
        if name.last == UInt8(ascii: ".") { name.removeLast() }
        guard !name.isEmpty, name.count <= 253 else { return nil }
        for byte in name {
            guard byte.isASCIILetter || byte.isASCIIDigit || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".") else {
                return nil
            }
        }
        let last = name[((name.lastIndex(of: UInt8(ascii: ".")) ?? -1) + 1)...]
        if last.allSatisfy(\.isASCIIDigit) { return nil } // Also an empty label.
        if last.count > 1, last[last.startIndex] == UInt8(ascii: "0"), last[last.startIndex + 1] | 0x20 == UInt8(ascii: "x") { return nil }
        return name
    }
}

/// A TLS client handshake, as messages per encryption level: TLS 1.3's, or TLS 1.2's with a server that has nothing newer.
///
/// ```swift
/// var handshake = TLSClientHandshake(configuration)
/// send(handshake.takeOutput(at: .initial), at: .initial)                  // ClientHello
/// while handshake.status != .complete {
///     let (bytes, level) = receive()
///     try handshake.receive(bytes.span.bytes, at: level)
///     if handshake.status == .certificateDecision {
///         guard isTrusted(handshake.certificateChain) else { handshake.rejectCertificate(.unknownCA); … }
///         try handshake.acceptCertificate()
///     }
///     for level in [TLSEncryptionLevel.initial, .handshake] {             // A second ClientHello; Finished
///         send(handshake.takeOutput(at: level), at: level)
///     }
///     // handshake.secret(.handshake, .server) and the others, as they become available
/// }
/// ```
///
/// Any error is final: send its ``TLSClientError/alertToSend`` and close.
public struct TLSClientHandshake: ~Copyable, Sendable {
    /// What the handshake waits for.
    public enum Status: Sendable {
        /// The server's next message.
        case negotiating
        /// The caller's answer about ``TLSClientHandshake/certificateChain``: the server has proved it holds the first
        /// certificate's key. Later messages are kept until then.
        case certificateDecision
        /// Nothing: both sides are finished. (What the server sends after it, ``TLSClientHandshake/receive(_:at:)`` still
        /// takes.)
        case complete
        /// Nothing: it failed.
        case failed
    }

    enum State {
        case serverHello, encryptedExtensions, certificateOrRequest, certificate, certificateVerify, certificateDecision, finished, complete, failed
        // TLS 1.2's, between ServerHello and `complete`.
        case certificate12, certificateStatus12, serverKeyExchange12, certificateRequestOrDone12, serverHelloDone12, certificateDecision12, ticket12, finished12
    }

    var state = State.serverHello
    /// The error it failed with.
    var failure: TLSClientError?
    /// What it needs until it's over: nothing once ``forgetSecrets()`` was called then.
    var work: HeapBlock<TLSHandshakeWork>
    /// The ClientHello's random.
    public let clientRandom: InlineArray<32, UInt8>
    // What tickets that come later are judged by, of the configuration.
    let serverName: String
    let requestsTickets: Bool
    let isQUIC: Bool
    /// Whether the server took it: the handshake has no certificates.
    public var isResumed: Bool { resumedFrom != nil }
    /// When the session it resumed began.
    var resumedFrom: UInt64?
    /// Whether it's settled that the server hasn't taken any early data, offered or not.
    package internal(set) var isEarlyDataRefused = false
    /// Whether the server took the early data. To be believed only once the handshake is complete.
    package internal(set) var isEarlyDataAccepted = false
    /// Whether it failed because a ticket's early data limit isn't one QUIC allows: an error of QUIC's.
    package internal(set) var hasForbiddenEarlyDataLimit = false
    /// The application protocol the early data is written for, if any is offered.
    var earlyApplicationProtocol: [UInt8]?
    /// What the keys of the server's tickets are made from, if any are wanted, and the tickets nobody has taken yet.
    var resumptionSecret: SecretBytes?
    var tickets: [TLSTicketFields] = []

    /// The start of a message whose rest hasn't arrived, or what came after the messages a decision waits on.
    var carry: [UInt8] = []
    var initialOutput: [UInt8]
    var handshakeOutput: [UInt8] = []

    /// The server's certificates, DER, its own first, as it sent them: from ``Status/certificateDecision`` on, whatever becomes of the handshake, a refusal
    /// too, and whether anyone has checked them or not. In a resumed handshake, those it sent when the session began.
    public internal(set) var certificateChain: [[UInt8]] = []
    /// The OCSP response the server sent with its certificate, DER, or nil: only one that ``TLSClientConfiguration/requestsCertificateStatus``
    /// asked for, and never in a resumed handshake. Nothing has been checked.
    public internal(set) var certificateStatus: [UInt8]?
    /// The application protocol the server chose, or nil if it chose none.
    public internal(set) var applicationProtocol: [UInt8]?
    /// The server's QUIC transport parameters, encoded. To be believed only once the handshake is complete.
    public private(set) var peerTransportParameters: [UInt8]?
    /// The version, once the server has chosen it.
    public internal(set) var version: TLSVersion?
    /// TLS 1.3's cipher suite, once the server has chosen it.
    public private(set) var cipherSuite: TLSCipherSuite?
    /// TLS 1.2's, if the server chose that version.
    public internal(set) var tls12CipherSuite: TLS12CipherSuite?

    /// Starts a handshake: its ClientHello is ready to be taken.
    ///
    /// - Parameter configuration: What to ask for.
    /// - Precondition: Each application protocol is 1 to 255 bytes, the minimum version isn't past the maximum, and there's a group and a
    ///   cipher suite for each version offered.
    public init(_ configuration: TLSClientConfiguration) {
        var generator = SystemGenerator()
        self.init(configuration, using: &generator)
    }

    /// Starts a handshake whose random values and keys come from `generator`: for tests.
    package init(_ configuration: TLSClientConfiguration, using generator: inout some RandomNumberGenerator) {
        precondition(configuration.minimumVersion <= configuration.maximumVersion, "No version to offer")
        precondition(!configuration.offersTLS13 || !configuration.cipherSuites.isEmpty, "No cipher suite of TLS 1.3 to offer")
        precondition(!configuration.offersTLS12 || !configuration.tls12CipherSuites.isEmpty, "No cipher suite of TLS 1.2 to offer")
        guard let first = configuration.keyExchangeGroups.first(where: configuration.offers) else { preconditionFailure("No group to offer") }
        var random = InlineArray<32, UInt8>(repeating: 0)
        randomFill(&random, count: 32, using: &generator)
        var session = TLSSessionID()
        var seed = InlineArray<32, UInt8>(repeating: 0)
        if configuration.quicTransportParameters == nil, configuration.offersTLS13 {
            randomFill(&seed, count: 32, using: &generator)
            session = TLSSessionID(seed.span.bytes)
        }
        let session12 = configuration.usableSession12
        if let id = session12?.tls12?.id, !id.isEmpty {
            session = TLSSessionID(id.span.bytes)
        } else if session12 != nil, session.isEmpty {
            // RFC 5077, 3.4: it's by this that the server says whether it takes the ticket.
            randomFill(&seed, count: 32, using: &generator)
            session = TLSSessionID(seed.span.bytes)
        }
        // The first group's, and X25519's beside the hybrid's, one of a kind that every server has: the hybrid alone would cost a round trip
        // with those that don't have it. (TLS 1.2 has no shares, but X25519's key can wait for the server's.)
        var shares = TLSKeyShares()
        if configuration.offersTLS13 { shares.add(first, using: &generator) }
        if first == .x25519MLKEM768, configuration.offers(.x25519) { shares.add(.x25519, using: &generator) }
        let offer = configuration.usableTicketOffer
        var hello = Self.clientHello(configuration, random: random, sessionID: session, shares, cookie: nil, offer, session12, offersEarlyData: configuration.earlyDataByteCount > 0)
        offer?.bind(&hello, after: nil)
        self.init(configuration, clientHello: hello, random: random, shares)
        eraseDeadStack(depth: handshakeStackDepth)
    }

    /// Continues from a ClientHello made elsewhere, with its keys: RFC 8448's traces.
    ///
    /// - Parameters:
    ///   - clientHello: The message, header included.
    ///   - x25519: The key of its X25519 share.
    ///   - retryClientHello: The second ClientHello, sent if the server asks for one.
    ///   - retryP256: The key of the second one's P-256 share.
    package init(
        clientHello: [UInt8], x25519: X25519.PrivateKey, retryClientHello: [UInt8]? = nil, retryP256: P256.PrivateKey? = nil,
        keyLog: (@Sendable (_ line: RawSpan) -> Void)? = nil
    ) {
        var configuration = TLSClientConfiguration(serverName: "", minimumVersion: .tls1_3, offersPostQuantumKeyExchange: false)
        configuration.keyLog = keyLog
        configuration.keepsTrafficSecrets = true // To compare with the published ones.
        var shares = TLSKeyShares()
        shares.add(x25519)
        self.init(configuration, clientHello: clientHello, random: InlineArray(repeating: 0), shares)
        fixedRetryHello = retryClientHello
        fixedRetryKey = retryP256
    }

    private init(
        _ configuration: TLSClientConfiguration, clientHello: [UInt8], random: InlineArray<32, UInt8>, _ shares: consuming TLSKeyShares
    ) {
        let ticketOffer = configuration.usableTicketOffer, earlyData = TLSEarlyData(configuration)
        guard let offer = try? Self.offer(clientHello) else { preconditionFailure("The client's own message") }
        // (Its key is let go of once the handshake is over.)
        var kept = configuration
        kept.ticketOffer = nil
        work = HeapBlock(TLSHandshakeWork(
            kept, sessionID: offer.sessionID, clientHello: clientHello, offer.extensions, ticketOffer, configuration.usableSession12, earlyData, shares
        ))
        serverName = configuration.serverName
        requestsTickets = configuration.requestsTickets
        isQUIC = configuration.quicTransportParameters != nil
        earlyApplicationProtocol = earlyData?.applicationProtocol
        clientRandom = random
        initialOutput = clientHello
        if earlyData != nil, let ticket = ticketOffer?.ticket {
            secrets.value.earlySecret = TLSEarlyData.secret(ticket, clientHello)
            logSecret("CLIENT_EARLY_TRAFFIC_SECRET", secrets.value.earlySecret)
        }
    }

    /// What a ClientHello offered, read back from the message itself: its session ID and its extensions' types.
    private static func offer(_ clientHello: [UInt8]) throws(TLSFailure) -> (sessionID: TLSSessionID, extensions: TLSExtensionTypes) {
        var reader = TLSMessageReader(clientHello.span.bytes)
        _ = try reader.bytes(4 + 2 + 32)
        let session = try TLSSessionID(reader.vector(Byte.self))
        _ = try reader.vector(Byte2.self)
        _ = try reader.vector(Byte.self)
        var extensions = try TLSMessageReader(reader.vector(Byte2.self))
        var types = TLSExtensionTypes()
        while !extensions.isAtEnd {
            try types.append(extensions.uint16())
            _ = try extensions.vector(Byte2.self)
        }
        return (session, types)
    }

    // MARK: - What a driver sees

    /// What the handshake waits for.
    public var status: Status {
        switch state {
        case .certificateDecision, .certificateDecision12: .certificateDecision
        case .complete: .complete
        case .failed: .failed
        default: .negotiating
        }
    }

    /// The messages to send at `level`, removed: call after making the handshake and after each ``receive(_:at:)`` and
    /// ``acceptCertificate()``. Empty when there are none; there never are at `.application`.
    ///
    /// - Parameter level: The encryption level.
    /// - Returns: The messages' bytes, for one or more records or CRYPTO frames.
    public mutating func takeOutput(at level: TLSEncryptionLevel) -> [UInt8] {
        var output: [UInt8] = []
        switch level {
        case .initial: swap(&output, &initialOutput)
        case .handshake: swap(&output, &handshakeOutput)
        case .application: break
        }
        return output
    }

    /// The traffic secret protecting what `sender` sends at `level`, once there is one: the handshake level's from
    /// ServerHello on, the application level's once the server's Finished is checked. (`.initial` has none: QUIC derives
    /// its Initial keys from the connection ID.) TLS 1.2 has none of these.
    ///
    /// - Parameters:
    ///   - level: The encryption level.
    ///   - sender: Whose data it protects.
    /// - Returns: The secret: the suite's keys come from it.
    public func secret(_ level: TLSEncryptionLevel, _ sender: TLSSender) -> TLSSecret? {
        // (None are left once it's over.)
        guard !work.isEmpty else { return nil }
        return switch (level, sender) {
        case (.initial, _): nil
        case (.handshake, .client): secrets.value.clientHandshakeSecret
        case (.handshake, .server): secrets.value.serverHandshakeSecret
        case (.application, .client): secrets.value.clientApplicationSecret
        case (.application, .server): secrets.value.serverApplicationSecret
        }
    }

    /// Whether part of a message has arrived without its rest: nothing but handshake data may come before it does.
    public var hasPartialMessage: Bool { !carry.isEmpty }

    /// Takes the next handshake bytes from the server, in order: whole messages, parts of them, or several.
    ///
    /// - Parameters:
    ///   - bytes: A record's content, or a CRYPTO stream's next bytes.
    ///   - level: The level they were protected at.
    /// - Throws: `TLSClientError`, for good: calling again throws it again.
    public mutating func receive(_ bytes: RawSpan, at level: TLSEncryptionLevel) throws(TLSClientError) {
        if let failure { throw failure }
        guard !bytes.isEmpty else { return }
        do throws(TLSFailure) {
            guard level == expectedLevel else { throw .unexpectedMessage }
            try process(bytes)
        } catch {
            throw fail(error)
        }
    }

    /// Trusts ``certificateChain``, and goes on with what has arrived since.
    ///
    /// - Throws: `TLSClientError`, as ``receive(_:at:)``.
    /// - Precondition: ``status`` is `.certificateDecision`.
    public mutating func acceptCertificate() throws(TLSClientError) {
        guard state != .certificateDecision12 else {
            do throws(TLSFailure) { try exchangeKeys12() } catch { throw fail(error) }
            return
        }
        precondition(state == .certificateDecision, "No certificate to accept")
        state = .finished
        do throws(TLSFailure) { try process(RawSpan()) } catch { throw fail(error) }
    }

    /// Refuses ``certificateChain``: the handshake fails.
    ///
    /// - Parameter alert: Why, for the server: `.unknownCA`, `.certificateExpired`, `.badCertificate`, ….
    /// - Precondition: ``status`` is `.certificateDecision`.
    public mutating func rejectCertificate(_ alert: TLSAlert) {
        precondition(status == .certificateDecision, "No certificate to refuse")
        _ = fail(TLSFailure(alert, .certificateRefused))
    }

    /// Ends the handshake: the error for `reason`, thrown by every call from now on. The secrets stay, for sending the alert.
    private mutating func fail(_ reason: TLSFailure) -> TLSClientError {
        // `protocol_version` is thrown for a server without any version offered only.
        let error: TLSClientError = reason.alert == .protocolVersion ? .unsupportedServerVersion : .failed(reason)
        state = .failed
        failure = error
        carry = []
        guard !work.isEmpty else { return error }
        shares.clear()
        ticketOffer = nil
        session12 = nil
        forget(&secrets.value.schedule)
        forgetSecrets12()
        forget(&secrets.value.earlySecret)
        return error
    }

    /// Clears the secrets the handshake has: once its driver has the keys made from them, or, after a failure, once the alert is sealed. Only what late tickets
    /// are made from stays, and the traffic secrets if ``TLSClientConfiguration/keepsTrafficSecrets`` says so.
    ///
    /// These are the ones kept here. Whoever drives it clears the copies the compiler made: `erasingDeadStack` around each step.
    ///
    /// Once the handshake is over, one way or the other, everything goes that only it needed, its memory too (unless the traffic secrets stay).
    package mutating func forgetSecrets() {
        guard !work.isEmpty else { return }
        if state == .complete || state == .failed, !configuration.keepsTrafficSecrets { return work.release() }
        shares.clear()
        forget(&secrets.value.schedule)
        forgetSecrets12()
        forget(&secrets.value.earlySecret)
        guard !configuration.keepsTrafficSecrets else { return }
        forget(&secrets.value.clientHandshakeSecret)
        forget(&secrets.value.serverHandshakeSecret)
        forget(&secrets.value.clientApplicationSecret)
        forget(&secrets.value.serverApplicationSecret)
    }

    /// Whether it has anything still that only an unfinished one needs: for tests.
    package var hasMemory: Bool { !work.isEmpty }

    /// Its driver has ended before it was over: nothing more comes of it.
    package mutating func abandon() {
        if state != .complete { state = .failed }
        forgetSecrets()
    }

    private mutating func forgetSecrets12() {
        guard tls12 != nil else { return }
        work.value.tls12!.publicKey = nil
        forget(&secrets.value.sharedSecret12)
        forget(&secrets.value.masterSecret12)
        forget(&secrets.value.clientKeys12)
        forget(&secrets.value.serverKeys12)
    }

    // MARK: - Messages in

    /// The level the next message must come at.
    var expectedLevel: TLSEncryptionLevel {
        switch state {
        // TLS 1.2's flights are unprotected, but for each side's Finished.
        case .serverHello, .certificate12, .certificateStatus12, .serverKeyExchange12, .certificateRequestOrDone12, .serverHelloDone12, .certificateDecision12, .ticket12: .initial
        case .complete: .application
        default: .handshake
        }
    }

    /// Handles the whole messages in what was kept and `bytes`, and keeps the rest.
    private mutating func process(_ bytes: RawSpan) throws(TLSFailure) {
        guard !carry.isEmpty else {
            let used = try processMessages(bytes)
            if used < bytes.byteCount { carry.append(copying: bytes.extracting(droppingFirst: used)) }
            return
        }
        var messages: [UInt8] = []
        swap(&messages, &carry)
        messages.append(copying: bytes)
        let used = try processMessages(messages.span.bytes)
        if used < messages.count {
            messages.removeSubrange(0..<used)
            carry = messages
        }
    }

    /// Handles the whole messages at the start of `messages` and returns their length.
    private mutating func processMessages(_ messages: RawSpan) throws(TLSFailure) -> Int {
        var offset = 0
        while offset < messages.byteCount {
            let rest = messages.extracting(droppingFirst: offset)
            guard state != .certificateDecision else {
                // Only Finished can follow: whatever is longer isn't it.
                guard rest.byteCount <= 4 &+ (cipherSuite?.hashByteCount ?? 0) else { throw .unexpectedMessage }
                break
            }
            // The type first: one that can't come now is refused before its length or body arrive.
            guard let type = TLSHandshakeType(rawValue: rest.byte(at: 0)), isExpected(type) else { throw .unexpectedMessage }
            guard rest.byteCount >= 4 else { break }
            let length = Int(rest.byte(at: 1)) << 16 | Int(rest.byte(at: 2)) << 8 | Int(rest.byte(at: 3))
            guard length <= maximumByteCount(of: type) else { throw .decodeError }
            guard rest.byteCount &- 4 >= length else { break }
            let level = expectedLevel, isHello = state == .serverHello
            try handle(type, message: rest.extracting(first: 4 &+ length))
            offset &+= 4 &+ length
            // RFC 8446, 5.1: the messages before a key change (and before this side's second ClientHello) end their
            // record: nothing may follow under the old keys. (TLS 1.2's ServerHello changes none.)
            guard offset == messages.byteCount || (expectedLevel == level && (!isHello || state == .certificate12 || state == .ticket12)) else { throw .unexpectedMessage }
        }
        return offset
    }

    /// (A HelloRequest, which RFC 5246 §7.4.1.1 has a client ignore in the middle of a handshake, is refused like anything else out of
    /// place: messages that are skipped are what state machines get wrong.)
    private func isExpected(_ type: TLSHandshakeType) -> Bool {
        switch state {
        case .serverHello: type == .serverHello
        case .encryptedExtensions: type == .encryptedExtensions
        case .certificateOrRequest: type == .certificateRequest || type == .certificate
        case .certificate: type == .certificate
        case .certificateVerify: type == .certificateVerify
        case .finished: type == .finished
        // KeyUpdate isn't here: QUIC forbids it (RFC 9001, 6), and over records it's the record layer's
        // (`TLSRecordOpener`), whose keys it changes.
        case .complete: type == .newSessionTicket && version == .tls1_3
        case .certificate12: type == .certificate
        case .certificateStatus12: type == .certificateStatus || type == .serverKeyExchange
        case .serverKeyExchange12: type == .serverKeyExchange
        case .certificateRequestOrDone12: type == .certificateRequest || type == .serverHelloDone
        case .serverHelloDone12: type == .serverHelloDone
        case .ticket12: type == .newSessionTicket
        case .finished12: type == .finished
        case .certificateDecision, .certificateDecision12, .failed: false
        }
    }

    /// The longest message of a type taken: a local limit, except for Finished's exact size. Certificates get 128 KiB
    /// (OpenSSL's own limit is 100,000 bytes), a ticket all its fields allow.
    private func maximumByteCount(of type: TLSHandshakeType) -> Int {
        switch type {
        case .certificate, .certificateStatus: 1 << 17
        case .newSessionTicket: 1 << 18
        case .finished: version == .tls1_2 ? 12 : cipherSuite?.hashByteCount ?? 0
        case .certificateRequest: 1 << 17 // TLS 1.2's has two lists of 64 KiB.
        case .serverHelloDone: 0
        default: 1 << 16
        }
    }

    private mutating func handle(_ type: TLSHandshakeType, message: RawSpan) throws(TLSFailure) {
        let body = message.extracting(droppingFirst: 4)
        guard version != .tls1_2 else { return try handle12(type, message: message, body) }
        switch type {
        case .serverHello:
            try handleServerHello(message, body)
            return
        case .encryptedExtensions:
            try handleEncryptedExtensions(body)
            // RFC 8446, 4.3.2 and 4.4.2: a server that proves itself with a ticket's key sends no certificate, and asks for none.
            state = isResumed ? .finished : .certificateOrRequest
        case .certificateRequest:
            try handleCertificateRequest(body)
            certificateRequested = true
            state = .certificate
        case .certificate:
            try handleCertificate(body)
            state = .certificateVerify
        case .certificateVerify:
            try handleCertificateVerify(body)
            state = .certificateDecision
        case .finished:
            try handleFinished(message, body)
            return
        case .newSessionTicket:
            try receiveTicket(body)
            return
        default:
            throw .unexpectedMessage
        }
        work.value.transcript?.add(message)
    }

    // MARK: ServerHello

    /// SHA-256 of "HelloRetryRequest": the random of a ServerHello that is one (RFC 8446, 4.1.3).
    package static var helloRetryRequestRandom: InlineArray<32, UInt8> {
        [0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91,
         0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C]
    }

    private mutating func handleServerHello(_ message: RawSpan, _ body: RawSpan) throws(TLSFailure) {
        var reader = TLSMessageReader(body)
        let legacyVersion = try reader.uint16()
        let random = try reader.bytes(32)
        let session = try reader.vector(Byte.self)
        guard session.byteCount <= 32 else { throw .decodeError }
        let suiteValue = try reader.uint16()
        let compression = try reader.uint8()
        let retryRandom = Self.helloRetryRequestRandom
        let isRetry = constantTimeEquals(random, retryRandom.span.bytes)
        // A server of TLS 1.2 or older may leave the extensions out altogether.
        let block = reader.isAtEnd ? RawSpan() : try reader.vector(Byte2.self)
        try reader.expectEnd()
        // The version first, wherever it is: an older server's other extensions aren't TLS 1.3's errors.
        guard let version = try Self.selectedVersion(block) else {
            // RFC 8446, 4.1.3: a server marks an older ServerHello's random, with 1 if it knows TLS 1.3 and chose 1.2, with 0 for
            // anything before 1.2: someone cut the offer. (1 is right when TLS 1.3 wasn't offered.)
            let sentinel: InlineArray<7, UInt8> = [0x44, 0x4F, 0x57, 0x4E, 0x47, 0x52, 0x44] // "DOWNGRD", then 0 or 1.
            let isMarked = constantTimeEquals(random.extracting(24..<31), sentinel.span.bytes)
            guard !isMarked || random.byte(at: 31) > (configuration.offersTLS13 ? 1 : 0) else { throw .downgrade }
            guard configuration.offersTLS12, legacyVersion == 0x0303 else { throw .protocolVersion }
            // RFC 8446, 4.1.4: after a HelloRetryRequest the version is settled.
            guard retrySuite == nil, !isRetry, compression == 0, let suite = TLS12CipherSuite(rawValue: suiteValue),
                  configuration.tls12CipherSuites.contains(suite) else { throw .illegalParameter }
            try handleServerHello12(message, random: random, session: session, suite: suite, extensions: block)
            return
        }
        guard configuration.offersTLS13 else { throw .unsupportedExtension } // Nor was the extension.
        var share: RawSpan?
        var cookie: RawSpan?
        var selectedTicket: RawSpan?
        var extensions = TLSExtensionReader(block)
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            switch type {
            case TLSExtensionType.supportedVersions: break
            case TLSExtensionType.keyShare: share = contents
            case TLSExtensionType.cookie where isRetry: cookie = contents
            case TLSExtensionType.preSharedKey where !isRetry && ticketOffer != nil: selectedTicket = contents
            default: throw offeredExtensions.contains(type) ? .illegalParameter : .unsupportedExtension
            }
        }
        guard version == 0x0304, legacyVersion == 0x0303, compression == 0,
              constantTimeEquals(session, sessionID.bytes),
              let suite = TLSCipherSuite(rawValue: suiteValue), configuration.cipherSuites.contains(suite) else { throw .illegalParameter }
        if let retrySuite {
            guard !isRetry else { throw .unexpectedMessage } // RFC 8446, 4.1.4: no second one.
            guard suite == retrySuite else { throw .illegalParameter }
        }
        guard !isRetry else {
            try handleHelloRetryRequest(message, suite: suite, share: share, cookie: cookie)
            return
        }
        guard let share else { throw .missingExtension }
        if let selectedTicket {
            // RFC 8446, 4.2.11: the one identity there was, and a suite with its hash.
            var reader = TLSMessageReader(selectedTicket)
            let identity = try reader.uint16()
            try reader.expectEnd()
            guard identity == 0, let ticketOffer, ticketOffer.suite.hashByteCount == suite.hashByteCount else { throw .illegalParameter }
            resumedFrom = ticketOffer.ticket.authenticatedAt
            certificateChain = ticketOffer.ticket.certificateChain
        }
        var secret = try sharedSecret(share)
        defer { secret.clear() }
        var transcript: TLSTranscript
        if let running = self.transcript {
            transcript = running
        } else {
            transcript = TLSTranscript(suite: suite)
            transcript.add(clientHello.span.bytes)
            clientHello = []
        }
        transcript.add(message)
        let hash = transcript.hash
        work.value.transcript = transcript
        self.version = .tls1_3
        cipherSuite = suite
        var schedule = isResumed ? ticketOffer!.ticket.key.withBytes { TLSKeySchedule(suite: suite, preSharedKey: $0) } : TLSKeySchedule(suite: suite)
        schedule.addSharedSecret(secret.bytes)
        secrets.value.clientHandshakeSecret = schedule.secret("c hs traffic", transcriptHash: hash.bytes)
        secrets.value.serverHandshakeSecret = schedule.secret("s hs traffic", transcriptHash: hash.bytes)
        logSecret("CLIENT_HANDSHAKE_TRAFFIC_SECRET", secrets.value.clientHandshakeSecret)
        logSecret("SERVER_HANDSHAKE_TRAFFIC_SECRET", secrets.value.serverHandshakeSecret)
        secrets.value.schedule = schedule
        schedule.clear()
        shares.clear()
        state = .encryptedExtensions
    }

    /// supported_versions' selected_version among a ServerHello's extensions, or nil without one.
    private static func selectedVersion(_ extensions: RawSpan) throws(TLSFailure) -> UInt16? {
        var reader = TLSMessageReader(extensions)
        while !reader.isAtEnd {
            let type = try reader.uint16()
            var contents = try TLSMessageReader(reader.vector(Byte2.self))
            if type == TLSExtensionType.supportedVersions {
                let version = try contents.uint16()
                try contents.expectEnd()
                return version
            }
        }
        return nil
    }

    /// Far more than any server's (a hash of the first ClientHello and some state).
    package static let maximumCookieByteCount = 1 << 14

    private mutating func handleHelloRetryRequest(_ message: RawSpan, suite: TLSCipherSuite, share: RawSpan?, cookie: RawSpan?) throws(TLSFailure) {
        var group: TLSNamedGroup?
        if let share {
            var reader = TLSMessageReader(share)
            let value = try reader.uint16()
            try reader.expectEnd()
            // RFC 8446, 4.2.8: a group that was offered, and without a share for it already.
            guard let named = TLSNamedGroup(rawValue: value), configuration.offers(named), !shares.groups.contains(named) else { throw .keyExchange }
            group = named
        }
        var cookieBytes: [UInt8]?
        if let cookie {
            var reader = TLSMessageReader(cookie)
            let value = try reader.vector(Byte2.self)
            try reader.expectEnd()
            guard !value.isEmpty else { throw .decodeError }
            // It goes back beside the other extensions, which have 64 KB together: one that wouldn't fit isn't taken.
            guard value.byteCount <= Self.maximumCookieByteCount else { throw .illegalParameter }
            cookieBytes = [UInt8](copying: value)
        }
        // RFC 8446, 4.1.4: one that changes nothing is refused.
        guard group != nil || cookieBytes != nil else { throw .illegalParameter }

        // RFC 8446, 4.4.1: the first ClientHello becomes a message_hash message in the transcript.
        var first = TLSTranscript(suite: suite)
        first.add(clientHello.span.bytes)
        let hash = first.hash
        var transcript = TLSTranscript(suite: suite)
        let header: InlineArray<4, UInt8> = [TLSHandshakeType.messageHash.rawValue, 0, 0, UInt8(suite.hashByteCount)]
        transcript.add(header.span.bytes)
        transcript.add(hash.bytes)
        transcript.add(message)

        if let group {
            // RFC 8446, 4.1.2: only the share asked for.
            shares.clear()
            if group == .secp256r1, let fixedRetryKey {
                shares.add(fixedRetryKey)
            } else {
                var generator = SystemGenerator()
                shares.add(group, using: &generator)
            }
        }
        // RFC 8446, 4.1.4: a ticket whose hash isn't the suite's is of no use any more. (Its age stays the first hello's: there's no clock here, and only
        // early data, which there's none of after this, has a server look at it closely.)
        if ticketOffer?.suite.hashByteCount != suite.hashByteCount { ticketOffer = nil }
        forget(&secrets.value.earlySecret)
        (earlyData, earlyApplicationProtocol) = (nil, nil) // RFC 8446, 4.2.10: none with the second one, and what went with the first is skipped.
        isEarlyDataRefused = true
        var second = fixedRetryHello ?? Self.clientHello(configuration, random: clientRandom, sessionID: sessionID, shares, cookie: cookieBytes, ticketOffer, session12)
        ticketOffer?.bind(&second, after: transcript)
        transcript.add(second.span.bytes)
        work.value.transcript = transcript
        clientHello = []
        initialOutput.append(contentsOf: second)
        retrySuite = suite
    }

    /// The (EC)DHE secret with the server's share, a KeyShareEntry.
    private func sharedSecret(_ share: RawSpan) throws(TLSFailure) -> SharedSecret {
        var reader = TLSMessageReader(share)
        let group = try TLSNamedGroup(rawValue: reader.uint16())
        let key = try reader.vector(Byte2.self)
        try reader.expectEnd()
        guard let group, shares.groups.contains(group) else { throw .keyExchange }
        return try sharedSecret(group, key)
    }

    /// The (EC)DHE secret with the server's public key.
    func sharedSecret(_ group: TLSNamedGroup?, _ key: RawSpan) throws(TLSFailure) -> SharedSecret {
        // A share for a group this side sent none for, a point that isn't one, and X25519's all-zero secret (RFC 8446,
        // 7.4.2) are all the server's illegal parameters.
        do throws(BytesError) {
            switch group {
            case .x25519MLKEM768:
                // The ciphertext, then X25519's key. ML-KEM never says that a ciphertext was wrong: the secret is another one then,
                // and the server's Finished doesn't fit.
                let ciphertextByteCount = MLKEM768.ciphertextByteCount
                guard let mlkem = shares.mlkem, let x25519 = shares.keys.value.x25519, key.byteCount == ciphertextByteCount &+ 32 else { throw .invalidValue }
                let secret = try x25519.sharedSecret(with: X25519.PublicKey(rawRepresentation: key.extracting(droppingFirst: ciphertextByteCount)))
                let encapsulated = try mlkem.decapsulate(key.extracting(first: ciphertextByteCount))
                return SharedSecret(encapsulated.span.bytes, secret.span.bytes)
            case .x25519:
                guard let x25519 = shares.keys.value.x25519 else { throw .invalidValue }
                let secret = try x25519.sharedSecret(with: X25519.PublicKey(rawRepresentation: key))
                return SharedSecret(secret.span.bytes)
            case .secp256r1:
                guard let p256 = shares.keys.value.p256 else { throw .invalidValue }
                let secret = try p256.sharedSecret(with: P256.PublicKey(x963Representation: key))
                return SharedSecret(secret.span.bytes)
            case .secp384r1:
                guard let p384 = shares.keys.value.p384 else { throw .invalidValue }
                let secret = try p384.sharedSecret(with: P384.PublicKey(x963Representation: key))
                return SharedSecret(secret.span.bytes)
            case .secp521r1:
                guard let p521 = shares.keys.value.p521 else { throw .invalidValue }
                let secret = try p521.sharedSecret(with: P521.PublicKey(x963Representation: key))
                return SharedSecret(secret.span.bytes)
            case nil:
                throw .invalidValue
            }
        } catch {
            throw .keyExchange
        }
    }

    /// 32, 48, 64, or 66 bytes, whichever the group gives.
    struct SharedSecret: BitwiseCopyable {
        var storage = InlineArray<66, UInt8>(repeating: 0)
        let byteCount: Int

        /// A secret, or a hybrid's two, one after the other.
        init(_ secret: RawSpan, _ second: RawSpan = RawSpan()) {
            byteCount = secret.byteCount &+ second.byteCount
            var span = storage.mutableSpan
            span.copyBytes(from: secret, toByteOffset: 0)
            span.copyBytes(from: second, toByteOffset: secret.byteCount)
        }

        var bytes: RawSpan {
            @_lifetime(borrow self) get { storage.span.bytes.extracting(first: byteCount) }
        }

        mutating func clear() { secureZero(&storage) }
    }

    // MARK: The server's flight

    private mutating func handleEncryptedExtensions(_ body: RawSpan) throws(TLSFailure) {
        var reader = TLSMessageReader(body)
        var extensions = try TLSExtensionReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            // RFC 8446, 4.2: an answer to what wasn't asked, then one that belongs in another message.
            guard offeredExtensions.contains(type) else { throw .unsupportedExtension }
            guard TLSExtensionType.isAllowedInEncryptedExtensions(type) else { throw .illegalParameter }
            switch type {
            case TLSExtensionType.serverName:
                guard contents.isEmpty else { throw .decodeError }
            case TLSExtensionType.applicationLayerProtocolNegotiation:
                try handleApplicationProtocol(contents)
            case TLSExtensionType.quicTransportParameters:
                peerTransportParameters = [UInt8](copying: contents)
            case TLSExtensionType.earlyData:
                try acceptEarlyData(contents)
            default:
                break // supported_groups: what the server would rather have; nothing to do with it.
            }
        }
        if isEarlyDataAccepted, applicationProtocol != earlyApplicationProtocol { throw .illegalParameter }
        if !isEarlyDataAccepted { isEarlyDataRefused = true }
        if isQUIC {
            // RFC 9001, 8.1 and 8.2.
            guard peerTransportParameters != nil else { throw .missingExtension }
            guard applicationProtocol != nil else { throw .noApplicationProtocol }
        }
    }

    /// RFC 7301, 3.1: a list of exactly one, and one that was offered.
    mutating func handleApplicationProtocol(_ contents: RawSpan) throws(TLSFailure) {
        var list = TLSMessageReader(contents)
        var names = try TLSMessageReader(list.vector(Byte2.self))
        try list.expectEnd()
        let name = try [UInt8](copying: names.vector(Byte.self))
        try names.expectEnd()
        guard configuration.applicationProtocols.contains(name) else { throw .illegalParameter }
        applicationProtocol = name
    }

    private mutating func handleCertificateRequest(_ body: RawSpan) throws(TLSFailure) {
        var reader = TLSMessageReader(body)
        let context = try reader.vector(Byte.self)
        var extensions = try TLSExtensionReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        guard context.isEmpty else { throw .illegalParameter } // RFC 8446, 4.3.2: empty in the handshake.
        var type: UInt16 = 0, hasAlgorithms = false
        while let contents = try extensions.next(type: &type) {
            // The others (the authorities it knows, mostly) are hints for choosing among certificates, and there's one at most.
            guard type == TLSExtensionType.signatureAlgorithms else { continue }
            hasAlgorithms = true
            var list = TLSMessageReader(contents)
            acceptedSchemes = try Self.schemes(list.vector(Byte2.self))
            try list.expectEnd()
        }
        guard hasAlgorithms else { throw .missingExtension }
    }

    private mutating func handleCertificate(_ body: RawSpan) throws(TLSFailure) {
        var reader = TLSMessageReader(body)
        let context = try reader.vector(Byte.self)
        var list = try TLSMessageReader(reader.vector(Byte3.self))
        try reader.expectEnd()
        guard context.isEmpty else { throw .illegalParameter }
        var chain: [[UInt8]] = []
        while !list.isAtEnd {
            let certificate = try list.vector(Byte3.self)
            guard !certificate.isEmpty else { throw .decodeError }
            var extensions = try TLSExtensionReader(list.vector(Byte2.self))
            var type: UInt16 = 0
            // (SCTs aren't asked for.)
            while let contents = try extensions.next(type: &type) {
                guard offeredExtensions.contains(type) else { throw .unsupportedExtension }
                guard type == TLSExtensionType.statusRequest else { throw .illegalParameter }
                var reader = TLSMessageReader(contents)
                let status = try reader.certificateStatus()
                // The other certificates' are of no use: OpenSSL, for one, doesn't look at them.
                if chain.isEmpty { certificateStatus = [UInt8](copying: status) }
            }
            // Far past any real chain.
            guard chain.count < 32 else { throw .badCertificate }
            chain.append([UInt8](copying: certificate))
        }
        guard !chain.isEmpty else { throw .decodeError } // RFC 8446, 4.4.2.4.
        certificateChain = chain
    }

    /// Checks that the server holds the first certificate's key (RFC 8446, 4.4.3).
    private func handleCertificateVerify(_ body: RawSpan) throws(TLSFailure) {
        var reader = TLSMessageReader(body)
        let scheme = try TLSSignatureScheme(rawValue: reader.uint16())
        // RFC 8446, 4.4.3: one of those offered.
        guard let scheme, configuration.signatureSchemes.contains(scheme) else { throw .signatureAlgorithm }
        let signature = try reader.vector(Byte2.self)
        try reader.expectEnd()
        guard let hash = transcript?.hash else { throw .internalError }
        let content = Self.verifiedContent(transcriptHash: hash.bytes)
        let signed = content.bytes.span.bytes.extracting(first: content.count)
        let leaf = certificateChain[0]
        guard let certificate = try? X509Certificate(derEncoded: leaf.span.bytes) else { throw .badCertificate }
        // RFC 8446, 4.4.2.2: a key usage, if it's there, must allow signatures.
        guard configuration.allowsSignatures(by: certificate) else { throw .certificateKeyUsage }
        // The key must be of the scheme's kind, and on its curve.
        let isSchemes = switch scheme {
        case .ecdsaP256SHA256: certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .prime256v1
        case .ecdsaP384SHA384: certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .secp384r1
        case .ecdsaP521SHA512: certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .secp521r1
        case .rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512, .rsaPSSKeySHA256, .rsaPSSKeySHA384, .rsaPSSKeySHA512:
            certificate.publicKeyAlgorithm == scheme.rsaKeyAlgorithm
        case .ed25519: certificate.publicKeyAlgorithm == .ed25519
        case .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512: false
        }
        guard isSchemes else { throw .signatureAlgorithm }
        guard let key = VerificationKey(certificate: certificate) else { throw .certificateKey }
        // (A PSS-only key's own limits are the key's to check.)
        guard key.isValidSignature(signature, for: signed, scheme.verification) else { throw .decryptError }
    }

    /// What a CertificateVerify signs: 64 spaces, a context string, a zero, and the transcript's hash.
    package static func verifiedContent(transcriptHash: RawSpan, sender: TLSSender = .server) -> (bytes: InlineArray<146, UInt8>, count: Int) {
        var content = InlineArray<146, UInt8>(repeating: 0x20)
        let context: StaticString = sender == .server ? "TLS 1.3, server CertificateVerify" : "TLS 1.3, client CertificateVerify"
        let end = 64 &+ context.utf8CodeUnitCount
        var span = content.mutableSpan
        span.copyBytes(from: context.bytes, toByteOffset: 64)
        span[end] = 0
        span.copyBytes(from: transcriptHash, toByteOffset: end &+ 1)
        return (content, end &+ 1 &+ transcriptHash.byteCount)
    }

    // MARK: Finished

    private mutating func handleFinished(_ message: RawSpan, _ body: RawSpan) throws(TLSFailure) {
        guard secrets.value.serverHandshakeSecret != nil, secrets.value.clientHandshakeSecret != nil, secrets.value.schedule != nil, var transcript else { throw .internalError }
        let flightHash = transcript.hash
        let expected = secrets.value.serverHandshakeSecret!.finishedKey.verifyData(transcriptHash: flightHash.bytes)
        guard body.byteCount == expected.bytes.byteCount else { throw .decodeError }
        guard constantTimeEquals(body, expected.bytes) else { throw .finished }
        transcript.add(message)
        secrets.value.schedule!.finishHandshakeSecrets()
        let hash = transcript.hash
        secrets.value.clientApplicationSecret = secrets.value.schedule!.secret("c ap traffic", transcriptHash: hash.bytes)
        secrets.value.serverApplicationSecret = secrets.value.schedule!.secret("s ap traffic", transcriptHash: hash.bytes)
        logSecret("CLIENT_TRAFFIC_SECRET_0", secrets.value.clientApplicationSecret)
        logSecret("SERVER_TRAFFIC_SECRET_0", secrets.value.serverApplicationSecret)
        logSecret("EXPORTER_SECRET", secrets.value.schedule!.secret("exp master", transcriptHash: hash.bytes)) // (Made for the log: nothing is exported here.)
        // (The connection sends it, by the early data's key. QUIC has none: RFC 9001, 8.3.)
        if isEarlyDataAccepted, !isQUIC {
            let end = TLSEarlyData.end
            transcript.add(end.span.bytes)
        }

        var flight: [UInt8] = []
        if certificateRequested {
            // RFC 8446, 4.4.2: without a certificate, or one the server can use, an empty list and no CertificateVerify.
            let chosen = chosenIdentity
            flight.appendMessage(.certificate) { body in
                body.append(0)
                body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                    for certificate in chosen?.identity.certificateChain ?? [] {
                        list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate }
                        list.append(bigEndian: 0) // No extensions.
                    }
                }
            }
            transcript.add(flight.span.bytes)
            if let chosen {
                let hash = transcript.hash, start = flight.count
                let content = Self.verifiedContent(transcriptHash: hash.bytes, sender: .client)
                try Self.appendCertificateVerify(chosen.identity, chosen.scheme, for: content.bytes.span.bytes.extracting(first: content.count), to: &flight)
                transcript.add(flight.span.bytes.extracting(droppingFirst: start))
            }
        }
        let ownHash = transcript.hash
        let verifyData = secrets.value.clientHandshakeSecret!.finishedKey.verifyData(transcriptHash: ownHash.bytes)
        let finishedStart = flight.count
        flight.appendMessage(.finished) { $0.append(copying: verifyData.bytes) }
        if configuration.requestsTickets {
            transcript.add(flight.span.bytes.extracting(droppingFirst: finishedStart))
            prepareForTickets(transcript)
        }
        handshakeOutput.append(contentsOf: flight)
        ticketOffer = nil
        session12 = nil
        // (Over records it's still to seal the end of it.)
        if isQUIC { forget(&secrets.value.earlySecret) }
        work.value.transcript = nil
        forget(&secrets.value.schedule)
        state = .complete
    }

    // MARK: - ClientHello

    /// The suites offered, the fastest here first: AES-GCM with the CPU's instructions, ChaCha20-Poly1305 without.
    static var cipherSuites: [TLSCipherSuite] {
        #if HardwareCrypto && arch(arm64) && !Portable
        [.aes128GCMSHA256, .aes256GCMSHA384, .chaCha20Poly1305SHA256]
        #else
        [.chaCha20Poly1305SHA256, .aes128GCMSHA256, .aes256GCMSHA384]
        #endif
    }

    /// A ClientHello with `shares`.
    private static func clientHello(
        _ configuration: TLSClientConfiguration, random: InlineArray<32, UInt8>, sessionID: TLSSessionID,
        _ shares: borrowing TLSKeyShares, cookie: [UInt8]?, _ ticketOffer: TLSTicketOffer?, _ session12: TLSSessionTicket?, offersEarlyData: Bool = false
    ) -> [UInt8] {
        var hello: [UInt8] = []
        let ticketByteCount = ticketOffer.map { $0.ticket.ticket.count + 64 } ?? 0
        hello.reserveCapacity(512 + (shares.mlkem == nil ? 0 : 1220) + (cookie?.count ?? 0) + (configuration.quicTransportParameters?.count ?? 0) + ticketByteCount)
        hello.appendMessage(.clientHello) { body in
            body.append(bigEndian: 0x0303)
            body.append(copying: random.span.bytes)
            body.append(sectionPrefixedBy: UInt8.self) { $0.append(copying: sessionID.bytes) }
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { suites in
                if configuration.offersTLS13 {
                    for suite in configuration.cipherSuites {
                        suites.append(bigEndian: suite.rawValue)
                    }
                }
                if configuration.offersTLS12 {
                    for suite in configuration.tls12CipherSuites {
                        suites.append(bigEndian: suite.rawValue)
                    }
                }
            }
            body.append(sectionPrefixedBy: UInt8.self) { $0.append(0) } // No compression.
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                if let name = configuration.serverNameIndication {
                    extensions.appendExtension(TLSExtensionType.serverName) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                            list.append(0) // host_name
                            list.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0.append(contentsOf: name) }
                        }
                    }
                }
                if configuration.offersTLS13 {
                    extensions.appendExtension(TLSExtensionType.supportedVersions) { contents in
                        contents.append(sectionPrefixedBy: UInt8.self) { list in
                            list.append(bigEndian: TLSVersion.tls1_3.rawValue)
                            if configuration.offersTLS12 { list.append(bigEndian: TLSVersion.tls1_2.rawValue) }
                        }
                    }
                }
                extensions.appendExtension(TLSExtensionType.supportedGroups) { contents in
                    contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                        for group in configuration.keyExchangeGroups where configuration.offers(group) {
                            list.append(bigEndian: group.rawValue)
                        }
                    }
                }
                extensions.appendExtension(TLSExtensionType.signatureAlgorithms) { contents in
                    contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                        for scheme in configuration.signatureSchemes {
                            list.append(bigEndian: scheme.rawValue)
                        }
                    }
                }
                if configuration.offersTLS13 {
                    extensions.appendExtension(TLSExtensionType.keyShare) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { shares.appendShares(to: &$0) }
                    }
                }
                if configuration.requestsCertificateStatus {
                    // CertificateStatusRequest: ocsp, no responders known, and no extensions.
                    extensions.appendExtension(TLSExtensionType.statusRequest) { $0 += [1, 0, 0, 0, 0] }
                }
                if configuration.offersTLS12 {
                    appendExtensions12(to: &extensions, ticket: session12?.ticket ?? (configuration.requestsTickets ? [] : nil))
                }
                if !configuration.applicationProtocols.isEmpty {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                            for name in configuration.applicationProtocols {
                                precondition(!name.isEmpty, "An empty application protocol")
                                list.append(sectionPrefixedBy: UInt8.self) { $0.append(contentsOf: name) }
                            }
                        }
                    }
                }
                if let cookie {
                    extensions.appendExtension(TLSExtensionType.cookie) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0.append(contentsOf: cookie) }
                    }
                }
                if let parameters = configuration.quicTransportParameters {
                    extensions.appendExtension(TLSExtensionType.quicTransportParameters) { $0.append(contentsOf: parameters) }
                }
                if configuration.offersTLS13, configuration.requestsTickets || ticketOffer != nil {
                    // psk_dhe_ke, the only way a ticket is used here: always with a key exchange.
                    extensions.appendExtension(TLSExtensionType.pskKeyExchangeModes) { $0 += [1, 1] }
                }
                if offersEarlyData { extensions.appendExtension(TLSExtensionType.earlyData) { _ in } }
                // Last, whatever else is added (RFC 8446, 4.2.11): the binder is a MAC of all that's before it.
                if let ticketOffer { extensions.appendExtension(TLSExtensionType.preSharedKey) { ticketOffer.append(to: &$0) } }
            }
        }
        return hello
    }
}
