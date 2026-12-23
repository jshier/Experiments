import Bytes
public import BytesCrypto

// TLS 1.3's client handshake (RFC 8446, 2 and 4) as messages in and out at each encryption level: no records and no I/O,
// so TCP (`TLSClientConnection`) and QUIC (RFC 9001's CRYPTO frames) drive the same state machine. Full handshakes only:
// no resumption, no 0-RTT, no client certificate.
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

    var offersTLS13: Bool { maximumVersion == .tls1_3 || quicTransportParameters != nil }
    var offersTLS12: Bool { minimumVersion == .tls1_2 && quicTransportParameters == nil }

    /// A configuration.
    ///
    /// - Parameters:
    ///   - serverName: The server's name.
    ///   - applicationProtocols: The protocols to offer, such as `[Array("http/1.1".utf8)]`.
    ///   - quicTransportParameters: The encoded transport parameters, for QUIC.
    ///   - minimumVersion: The oldest version accepted.
    ///   - maximumVersion: The newest version offered.
    public init(
        serverName: String, applicationProtocols: [[UInt8]] = [], quicTransportParameters: [UInt8]? = nil,
        minimumVersion: TLSVersion = .tls1_2, maximumVersion: TLSVersion = .tls1_3
    ) {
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
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        for byte in name {
            let isLetter = (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
            guard isLetter || digits.contains(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".") else {
                return nil
            }
        }
        let last = name[((name.lastIndex(of: UInt8(ascii: ".")) ?? -1) + 1)...]
        if last.allSatisfy({ digits.contains($0) }) { return nil } // Also an empty label.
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
        case certificate12, serverKeyExchange12, certificateRequestOrDone12, serverHelloDone12, certificateDecision12, finished12
    }

    var state = State.serverHello
    /// The error it failed with.
    var failure: TLSClientError?
    let configuration: TLSClientConfiguration
    /// The ClientHello's random.
    public let clientRandom: InlineArray<32, UInt8>
    /// legacy_session_id: 32 random bytes over TCP (the compatibility mode of RFC 8446, D.4), empty in QUIC.
    let sessionID: [UInt8]
    /// The first ClientHello, until the suite it has to be hashed with is known.
    var clientHello: [UInt8]
    /// The extension types the ClientHello has: a server may answer only those.
    let offeredExtensions: [UInt16]

    // The key shares' private keys, each until the shared secret is made.
    var x25519: X25519.PrivateKey?
    var p256: P256.PrivateKey?
    var p384: P384.PrivateKey?
    /// The suite of the HelloRetryRequest, if there was one: ServerHello must keep to it. (Its group too, which having
    /// that group's key only sees to.)
    var retrySuite: TLSCipherSuite?
    /// A test's second ClientHello, and the key of its P-256 share.
    var fixedRetryHello: [UInt8]?
    var fixedRetryKey: P256.PrivateKey?

    var transcript: TLSTranscript?
    var schedule: TLSKeySchedule?
    var clientHandshakeSecret: TLSSecret?
    var serverHandshakeSecret: TLSSecret?
    var clientApplicationSecret: TLSSecret?
    var serverApplicationSecret: TLSSecret?

    /// What a TLS 1.2 handshake keeps, once the server has chosen it.
    var tls12: TLS12Handshake?

    /// Whether the server asked for a certificate: answered with none.
    var certificateRequested = false
    /// The start of a message whose rest hasn't arrived, or what came after the messages a decision waits on.
    var carry: [UInt8] = []
    var initialOutput: [UInt8]
    var handshakeOutput: [UInt8] = []

    /// The server's certificates, DER, its own first, as it sent them: from ``Status/certificateDecision`` on.
    public internal(set) var certificateChain: [[UInt8]] = []
    /// The application protocol the server chose, or nil if it chose none.
    public internal(set) var applicationProtocol: [UInt8]?
    /// The server's QUIC transport parameters, encoded. To be believed only once the handshake is complete.
    public private(set) var peerTransportParameters: [UInt8]?
    /// The version, once the server has chosen it.
    public internal(set) var version: TLSVersion?
    /// TLS 1.3's cipher suite, once the server has chosen it.
    public private(set) var cipherSuite: TLSCipherSuite?
    /// TLS 1.2's, if the server chose that version.
    public var tls12CipherSuite: TLS12CipherSuite? { tls12?.suite }

    /// Starts a handshake: its ClientHello is ready to be taken.
    ///
    /// - Parameter configuration: What to ask for.
    /// - Precondition: Each application protocol is 1 to 255 bytes, and the minimum version isn't past the maximum.
    public init(_ configuration: TLSClientConfiguration) {
        var generator = SystemRandomNumberGenerator()
        self.init(configuration, using: &generator)
    }

    /// Starts a handshake whose random values and keys come from `generator`: for tests.
    package init(_ configuration: TLSClientConfiguration, using generator: inout some RandomNumberGenerator) {
        precondition(configuration.minimumVersion <= configuration.maximumVersion, "No version to offer")
        var random = InlineArray<32, UInt8>(repeating: 0)
        randomFill(&random, count: 32, using: &generator)
        var session: [UInt8] = []
        var seed = InlineArray<32, UInt8>(repeating: 0)
        if configuration.quicTransportParameters == nil, configuration.offersTLS13 {
            randomFill(&seed, count: 32, using: &generator)
            session = [UInt8](copying: seed.span.bytes)
        }
        randomFill(&seed, count: 32, using: &generator)
        guard let x25519 = try? X25519.PrivateKey(rawRepresentation: seed.span.bytes) else { preconditionFailure("32 bytes are a key") }
        // Rejection sampling: P-256's order is so near 2²⁵⁶ that a second draw is never seen.
        var p256: P256.PrivateKey?
        while p256 == nil {
            randomFill(&seed, count: 32, using: &generator)
            p256 = try? P256.PrivateKey(rawRepresentation: seed.span.bytes)
        }
        do {
            var span = seed.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            secureZero(&raw)
        }
        let hello = Self.clientHello(configuration, random: random, sessionID: session, x25519: x25519, p256: p256, p384: nil, cookie: nil)
        self.init(configuration, clientHello: hello, random: random, x25519: x25519, p256: p256)
    }

    /// Continues from a ClientHello made elsewhere, with its keys: RFC 8448's traces.
    ///
    /// - Parameters:
    ///   - clientHello: The message, header included.
    ///   - x25519: The key of its X25519 share.
    ///   - retryClientHello: The second ClientHello, sent if the server asks for one.
    ///   - retryP256: The key of the second one's P-256 share.
    package init(
        clientHello: [UInt8], x25519: X25519.PrivateKey, retryClientHello: [UInt8]? = nil, retryP256: P256.PrivateKey? = nil
    ) {
        self.init(TLSClientConfiguration(serverName: "", minimumVersion: .tls1_3), clientHello: clientHello, random: InlineArray(repeating: 0), x25519: x25519, p256: nil)
        fixedRetryHello = retryClientHello
        fixedRetryKey = retryP256
    }

    private init(
        _ configuration: TLSClientConfiguration, clientHello: [UInt8], random: InlineArray<32, UInt8>, x25519: X25519.PrivateKey, p256: P256.PrivateKey?
    ) {
        self.configuration = configuration
        self.clientHello = clientHello
        clientRandom = random
        self.x25519 = x25519
        self.p256 = p256
        initialOutput = clientHello
        guard let offer = try? Self.offer(clientHello) else { preconditionFailure("The client's own message") }
        sessionID = offer.sessionID
        offeredExtensions = offer.extensions
    }

    /// What a ClientHello offered, read back from the message itself: its session ID and its extensions' types.
    private static func offer(_ clientHello: [UInt8]) throws(TLSAlert) -> (sessionID: [UInt8], extensions: [UInt16]) {
        var reader = TLSMessageReader(clientHello.span.bytes)
        _ = try reader.bytes(4 + 2 + 32)
        let session = try [UInt8](copying: reader.vector(Byte.self))
        _ = try reader.vector(Byte2.self)
        _ = try reader.vector(Byte.self)
        var extensions = try TLSMessageReader(reader.vector(Byte2.self))
        var types: [UInt16] = []
        types.reserveCapacity(16) // One allocation: twelve at most are sent.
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
        switch (level, sender) {
        case (.initial, _): nil
        case (.handshake, .client): clientHandshakeSecret
        case (.handshake, .server): serverHandshakeSecret
        case (.application, .client): clientApplicationSecret
        case (.application, .server): serverApplicationSecret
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
        do throws(TLSAlert) {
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
        guard state != .certificateDecision12 else { return exchangeKeys12() }
        precondition(state == .certificateDecision, "No certificate to accept")
        state = .finished
        do throws(TLSAlert) { try process(RawSpan()) } catch { throw fail(error) }
    }

    /// Refuses ``certificateChain``: the handshake fails.
    ///
    /// - Parameter alert: Why, for the server: `.unknownCA`, `.certificateExpired`, `.badCertificate`, ….
    /// - Precondition: ``status`` is `.certificateDecision`.
    public mutating func rejectCertificate(_ alert: TLSAlert) {
        precondition(status == .certificateDecision, "No certificate to refuse")
        _ = fail(alert)
    }

    /// Ends the handshake: the error for `alert`, thrown by every call from now on. The secrets stay, for sending it.
    private mutating func fail(_ alert: TLSAlert) -> TLSClientError {
        // `protocol_version` is thrown for a server without any version offered only.
        let error: TLSClientError = alert == .protocolVersion ? .unsupportedServerVersion : .failed(alert)
        state = .failed
        failure = error
        carry = []
        (x25519, p256, p384) = (nil, nil, nil)
        return error
    }

    // MARK: - Messages in

    /// The level the next message must come at.
    var expectedLevel: TLSEncryptionLevel {
        switch state {
        // TLS 1.2's flights are unprotected, but for each side's Finished.
        case .serverHello, .certificate12, .serverKeyExchange12, .certificateRequestOrDone12, .serverHelloDone12, .certificateDecision12: .initial
        case .complete: .application
        default: .handshake
        }
    }

    /// Handles the whole messages in what was kept and `bytes`, and keeps the rest.
    private mutating func process(_ bytes: RawSpan) throws(TLSAlert) {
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
    private mutating func processMessages(_ messages: RawSpan) throws(TLSAlert) -> Int {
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
            guard offset == messages.byteCount || (expectedLevel == level && (!isHello || state == .certificate12)) else { throw .unexpectedMessage }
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
        case .serverKeyExchange12: type == .serverKeyExchange
        case .certificateRequestOrDone12: type == .certificateRequest || type == .serverHelloDone
        case .serverHelloDone12: type == .serverHelloDone
        case .finished12: type == .finished
        case .certificateDecision, .certificateDecision12, .failed: false
        }
    }

    /// The longest message of a type taken: a local limit, except for Finished's exact size. Certificates get 128 KiB
    /// (OpenSSL's own limit is 100,000 bytes), a ticket all its fields allow.
    private func maximumByteCount(of type: TLSHandshakeType) -> Int {
        switch type {
        case .certificate: 1 << 17
        case .newSessionTicket: 1 << 18
        case .finished: version == .tls1_2 ? 12 : cipherSuite?.hashByteCount ?? 0
        case .certificateRequest: 1 << 17 // TLS 1.2's has two lists of 64 KiB.
        case .serverHelloDone: 0
        default: 1 << 16
        }
    }

    private mutating func handle(_ type: TLSHandshakeType, message: RawSpan) throws(TLSAlert) {
        let body = message.extracting(droppingFirst: 4)
        guard version != .tls1_2 else { return try handle12(type, message: message, body) }
        switch type {
        case .serverHello:
            try handleServerHello(message, body)
            return
        case .encryptedExtensions:
            try handleEncryptedExtensions(body)
            state = .certificateOrRequest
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
            return // No resumption: skipped.
        default:
            throw .unexpectedMessage
        }
        transcript?.add(message)
    }

    // MARK: ServerHello

    /// SHA-256 of "HelloRetryRequest": the random of a ServerHello that is one (RFC 8446, 4.1.3).
    package static var helloRetryRequestRandom: InlineArray<32, UInt8> {
        [0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91,
         0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C]
    }

    private mutating func handleServerHello(_ message: RawSpan, _ body: RawSpan) throws(TLSAlert) {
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
            guard !isMarked || random.byte(at: 31) > (configuration.offersTLS13 ? 1 : 0) else { throw .illegalParameter }
            guard configuration.offersTLS12, legacyVersion == 0x0303 else { throw .protocolVersion }
            // RFC 8446, 4.1.4: after a HelloRetryRequest the version is settled.
            guard retrySuite == nil, !isRetry, compression == 0, let suite = TLS12CipherSuite(rawValue: suiteValue) else { throw .illegalParameter }
            try handleServerHello12(message, random: random, session: session, suite: suite, extensions: block)
            return
        }
        guard configuration.offersTLS13 else { throw .unsupportedExtension } // Nor was the extension.
        var share: RawSpan?
        var cookie: RawSpan?
        var extensions = TLSExtensionReader(block)
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            switch type {
            case TLSExtensionType.supportedVersions: break
            case TLSExtensionType.keyShare: share = contents
            case TLSExtensionType.cookie where isRetry: cookie = contents
            default: throw offeredExtensions.contains(type) ? .illegalParameter : .unsupportedExtension
            }
        }
        guard version == 0x0304, legacyVersion == 0x0303, compression == 0,
              constantTimeEquals(session, sessionID.span.bytes),
              let suite = TLSCipherSuite(rawValue: suiteValue) else { throw .illegalParameter }
        if let retrySuite {
            guard !isRetry else { throw .unexpectedMessage } // RFC 8446, 4.1.4: no second one.
            guard suite == retrySuite else { throw .illegalParameter }
        }
        guard !isRetry else {
            try handleHelloRetryRequest(message, suite: suite, share: share, cookie: cookie)
            return
        }
        guard let share else { throw .missingExtension }
        let secret = try sharedSecret(share)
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
        self.transcript = transcript
        self.version = .tls1_3
        cipherSuite = suite
        var schedule = TLSKeySchedule(suite: suite)
        schedule.addSharedSecret(secret.bytes)
        clientHandshakeSecret = schedule.secret("c hs traffic", transcriptHash: hash.bytes)
        serverHandshakeSecret = schedule.secret("s hs traffic", transcriptHash: hash.bytes)
        self.schedule = schedule
        (x25519, p256, p384) = (nil, nil, nil)
        state = .encryptedExtensions
    }

    /// supported_versions' selected_version among a ServerHello's extensions, or nil without one.
    private static func selectedVersion(_ extensions: RawSpan) throws(TLSAlert) -> UInt16? {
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

    private mutating func handleHelloRetryRequest(_ message: RawSpan, suite: TLSCipherSuite, share: RawSpan?, cookie: RawSpan?) throws(TLSAlert) {
        var group: TLSNamedGroup?
        if let share {
            var reader = TLSMessageReader(share)
            let value = try reader.uint16()
            try reader.expectEnd()
            // RFC 8446, 4.2.8: a group that was offered, and without a share for it already.
            guard let named = TLSNamedGroup(rawValue: value), !hasShare(named) else { throw .illegalParameter }
            group = named
        }
        var cookieBytes: [UInt8]?
        if let cookie {
            var reader = TLSMessageReader(cookie)
            let value = try reader.vector(Byte2.self)
            try reader.expectEnd()
            guard !value.isEmpty else { throw .decodeError }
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
            (x25519, p256, p384) = (nil, nil, nil)
            switch group {
            case .x25519: x25519 = X25519.PrivateKey()
            case .secp256r1: p256 = fixedRetryKey ?? P256.PrivateKey()
            case .secp384r1: p384 = P384.PrivateKey()
            }
        }
        let second = fixedRetryHello ?? Self.clientHello(
            configuration, random: clientRandom, sessionID: sessionID, x25519: x25519, p256: p256, p384: p384, cookie: cookieBytes
        )
        transcript.add(second.span.bytes)
        self.transcript = transcript
        clientHello = []
        initialOutput.append(contentsOf: second)
        retrySuite = suite
    }

    /// Whether a share for `group` was sent in the last ClientHello.
    private func hasShare(_ group: TLSNamedGroup) -> Bool {
        switch group {
        case .x25519: x25519 != nil
        case .secp256r1: p256 != nil
        case .secp384r1: p384 != nil
        }
    }

    /// The (EC)DHE secret with the server's share, a KeyShareEntry.
    private func sharedSecret(_ share: RawSpan) throws(TLSAlert) -> SharedSecret {
        var reader = TLSMessageReader(share)
        let group = try TLSNamedGroup(rawValue: reader.uint16())
        let key = try reader.vector(Byte2.self)
        try reader.expectEnd()
        return try sharedSecret(group, key)
    }

    /// The (EC)DHE secret with the server's public key.
    func sharedSecret(_ group: TLSNamedGroup?, _ key: RawSpan) throws(TLSAlert) -> SharedSecret {
        // A share for a group this side sent none for, a point that isn't one, and X25519's all-zero secret (RFC 8446,
        // 7.4.2) are all the server's illegal parameters.
        do throws(BytesError) {
            switch group {
            case .x25519:
                guard let x25519 else { throw .invalidValue }
                let secret = try x25519.sharedSecret(with: X25519.PublicKey(rawRepresentation: key))
                return SharedSecret(secret.span.bytes)
            case .secp256r1:
                guard let p256 else { throw .invalidValue }
                let secret = try p256.sharedSecret(with: P256.PublicKey(x963Representation: key))
                return SharedSecret(secret.span.bytes)
            case .secp384r1:
                guard let p384 else { throw .invalidValue }
                let secret = try p384.sharedSecret(with: P384.PublicKey(x963Representation: key))
                return SharedSecret(secret.span.bytes)
            case nil:
                throw .invalidValue
            }
        } catch {
            throw .illegalParameter
        }
    }

    /// 32 or 48 bytes, whichever the group gives.
    struct SharedSecret {
        var storage = InlineArray<48, UInt8>(repeating: 0)
        let byteCount: Int

        init(_ secret: RawSpan) {
            byteCount = secret.byteCount
            var span = storage.mutableSpan
            span.copyBytes(from: secret, toByteOffset: 0)
        }

        var bytes: RawSpan {
            @_lifetime(borrow self) get { storage.span.bytes.extracting(first: byteCount) }
        }
    }

    // MARK: The server's flight

    private mutating func handleEncryptedExtensions(_ body: RawSpan) throws(TLSAlert) {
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
            default:
                break // supported_groups: what the server would rather have; nothing to do with it.
            }
        }
        if configuration.quicTransportParameters != nil {
            // RFC 9001, 8.1 and 8.2.
            guard peerTransportParameters != nil else { throw .missingExtension }
            guard applicationProtocol != nil else { throw .noApplicationProtocol }
        }
    }

    /// RFC 7301, 3.1: a list of exactly one, and one that was offered.
    mutating func handleApplicationProtocol(_ contents: RawSpan) throws(TLSAlert) {
        var list = TLSMessageReader(contents)
        var names = try TLSMessageReader(list.vector(Byte2.self))
        try list.expectEnd()
        let name = try [UInt8](copying: names.vector(Byte.self))
        try names.expectEnd()
        guard configuration.applicationProtocols.contains(name) else { throw .illegalParameter }
        applicationProtocol = name
    }

    private func handleCertificateRequest(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        let context = try reader.vector(Byte.self)
        var extensions = try TLSExtensionReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        guard context.isEmpty else { throw .illegalParameter } // RFC 8446, 4.3.2: empty in the handshake.
        var type: UInt16 = 0, hasAlgorithms = false
        while try extensions.next(type: &type) != nil {
            // Any others are the server's to say and nothing to a client without a certificate.
            if type == TLSExtensionType.signatureAlgorithms { hasAlgorithms = true }
        }
        guard hasAlgorithms else { throw .missingExtension }
    }

    private mutating func handleCertificate(_ body: RawSpan) throws(TLSAlert) {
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
            // OCSP responses and SCTs: neither is asked for.
            if try extensions.next(type: &type) != nil {
                throw offeredExtensions.contains(type) ? .illegalParameter : .unsupportedExtension
            }
            // Far past any real chain.
            guard chain.count < 32 else { throw .badCertificate }
            chain.append([UInt8](copying: certificate))
        }
        guard !chain.isEmpty else { throw .decodeError } // RFC 8446, 4.4.2.4.
        certificateChain = chain
    }

    /// Checks that the server holds the first certificate's key (RFC 8446, 4.4.3).
    private func handleCertificateVerify(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        let scheme = try TLSSignatureScheme(rawValue: reader.uint16())
        let signature = try reader.vector(Byte2.self)
        try reader.expectEnd()
        guard let hash = transcript?.hash else { throw .internalError }
        let content = Self.verifiedContent(transcriptHash: hash.bytes)
        let signed = content.bytes.span.bytes.extracting(first: content.count)
        let leaf = certificateChain[0]
        guard let certificate = try? X509Certificate(derEncoded: leaf.span.bytes) else { throw .badCertificate }
        // RFC 8446, 4.4.2.2: a key usage, if it's there, must allow signatures.
        guard certificate.keyUsage?.contains(.digitalSignature) ?? true else { throw .illegalParameter }
        let isValid: Bool
        switch scheme {
        case .ecdsaP256SHA256:
            guard certificate.publicKeyAlgorithm == .ecPublicKey, certificate.namedCurve == .prime256v1 else { throw .illegalParameter }
            guard let key = try? P256.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
            guard let value = try? P256.Signature(derRepresentation: signature) else { throw .decryptError }
            isValid = key.isValidSignature(value, for: signed)
        case .ecdsaP384SHA384:
            guard certificate.publicKeyAlgorithm == .ecPublicKey, certificate.namedCurve == .secp384r1 else { throw .illegalParameter }
            guard let key = try? P384.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
            guard let value = try? P384.Signature(derRepresentation: signature) else { throw .decryptError }
            isValid = key.isValidSignature(value, for: signed)
        case .rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512:
            // The `rsae` schemes: a plain rsaEncryption key, the salt as long as the hash.
            guard certificate.publicKeyAlgorithm == .rsaEncryption else { throw .illegalParameter }
            guard let key = try? RSA.PublicKey(certificate: certificate) else { throw .badCertificate }
            let algorithm: RSA.DigestAlgorithm = scheme == .rsaPSSSHA256 ? .sha256 : scheme == .rsaPSSSHA384 ? .sha384 : .sha512
            isValid = key.isValidPSSSignature(signature, for: signed, parameters: RSA.PSSParameters(digestAlgorithm: algorithm))
        case .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512, nil:
            throw .illegalParameter
        }
        guard isValid else { throw .decryptError }
    }

    /// What a server's CertificateVerify signs: 64 spaces, a context string, a zero, and the transcript's hash.
    package static func verifiedContent(transcriptHash: RawSpan) -> (bytes: InlineArray<146, UInt8>, count: Int) {
        var content = InlineArray<146, UInt8>(repeating: 0x20)
        let context: StaticString = "TLS 1.3, server CertificateVerify"
        let end = 64 &+ context.utf8CodeUnitCount
        var span = content.mutableSpan
        span.copyBytes(from: context.bytes, toByteOffset: 64)
        span[end] = 0
        span.copyBytes(from: transcriptHash, toByteOffset: end &+ 1)
        return (content, end &+ 1 &+ transcriptHash.byteCount)
    }

    // MARK: Finished

    private mutating func handleFinished(_ message: RawSpan, _ body: RawSpan) throws(TLSAlert) {
        guard let serverHandshakeSecret, let clientHandshakeSecret, var schedule, var transcript else { throw .internalError }
        let flightHash = transcript.hash
        let expected = serverHandshakeSecret.finishedKey.verifyData(transcriptHash: flightHash.bytes)
        guard body.byteCount == expected.bytes.byteCount else { throw .decodeError }
        guard constantTimeEquals(body, expected.bytes) else { throw .decryptError }
        transcript.add(message)
        schedule.finishHandshakeSecrets()
        let hash = transcript.hash
        clientApplicationSecret = schedule.secret("c ap traffic", transcriptHash: hash.bytes)
        serverApplicationSecret = schedule.secret("s ap traffic", transcriptHash: hash.bytes)

        var flight: [UInt8] = []
        if certificateRequested {
            // RFC 8446, 4.4.2: no certificate, so an empty list (and no CertificateVerify).
            flight.appendMessage(.certificate) { body in
                body.append(0)
                body.appendVector(Byte3.self) { _ in }
            }
            transcript.add(flight.span.bytes)
        }
        let ownHash = transcript.hash
        let verifyData = clientHandshakeSecret.finishedKey.verifyData(transcriptHash: ownHash.bytes)
        flight.appendMessage(.finished) { $0.append(copying: verifyData.bytes) }
        handshakeOutput.append(contentsOf: flight)
        self.transcript = nil
        self.schedule = nil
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

    /// A ClientHello with a share for each key given.
    ///
    /// The first has two, X25519's and P-256's, and lists P-384. P-256's costs 8 µs and 69 bytes, and saves a round trip
    /// (10 ms and more) with the servers that don't do X25519; P-384 alone is rare enough to be asked for.
    private static func clientHello(
        _ configuration: TLSClientConfiguration, random: InlineArray<32, UInt8>, sessionID: [UInt8],
        x25519: X25519.PrivateKey?, p256: P256.PrivateKey?, p384: P384.PrivateKey?, cookie: [UInt8]?
    ) -> [UInt8] {
        var hello: [UInt8] = []
        hello.reserveCapacity(512 + (cookie?.count ?? 0) + (configuration.quicTransportParameters?.count ?? 0))
        hello.appendMessage(.clientHello) { body in
            body.append(bigEndian: 0x0303)
            body.append(copying: random.span.bytes)
            body.appendVector(Byte.self) { $0.append(contentsOf: sessionID) }
            body.appendVector(Byte2.self) { suites in
                if configuration.offersTLS13 {
                    for suite in cipherSuites {
                        suites.append(bigEndian: suite.rawValue)
                    }
                }
                if configuration.offersTLS12 {
                    for suite in cipherSuites12 {
                        suites.append(bigEndian: suite.rawValue)
                    }
                }
            }
            body.appendVector(Byte.self) { $0.append(0) } // No compression.
            body.appendVector(Byte2.self) { extensions in
                if let name = configuration.serverNameIndication {
                    extensions.appendExtension(TLSExtensionType.serverName) { contents in
                        contents.appendVector(Byte2.self) { list in
                            list.append(0) // host_name
                            list.appendVector(Byte2.self) { $0.append(contentsOf: name) }
                        }
                    }
                }
                if configuration.offersTLS13 {
                    extensions.appendExtension(TLSExtensionType.supportedVersions) { contents in
                        contents.appendVector(Byte.self) { list in
                            list.append(bigEndian: TLSVersion.tls1_3.rawValue)
                            if configuration.offersTLS12 { list.append(bigEndian: TLSVersion.tls1_2.rawValue) }
                        }
                    }
                }
                extensions.appendExtension(TLSExtensionType.supportedGroups) { contents in
                    contents.appendVector(Byte2.self) { list in
                        for group in TLSNamedGroup.allCases {
                            list.append(bigEndian: group.rawValue)
                        }
                    }
                }
                extensions.appendExtension(TLSExtensionType.signatureAlgorithms) { contents in
                    contents.appendVector(Byte2.self) { list in
                        for scheme in TLSSignatureScheme.allCases {
                            list.append(bigEndian: scheme.rawValue)
                        }
                    }
                }
                if configuration.offersTLS13 {
                    extensions.appendExtension(TLSExtensionType.keyShare) { contents in
                        contents.appendVector(Byte2.self) { shares in
                            if let x25519 { appendShare(.x25519, x25519.publicKey.rawBytes.span.bytes, to: &shares) }
                            if let p256 { appendShare(.secp256r1, p256.publicKey.x963Bytes.span.bytes, to: &shares) }
                            if let p384 { appendShare(.secp384r1, p384.publicKey.x963Bytes.span.bytes, to: &shares) }
                        }
                    }
                }
                if configuration.offersTLS12 { appendExtensions12(to: &extensions) }
                if !configuration.applicationProtocols.isEmpty {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.appendVector(Byte2.self) { list in
                            for name in configuration.applicationProtocols {
                                precondition(!name.isEmpty, "An empty application protocol")
                                list.appendVector(Byte.self) { $0.append(contentsOf: name) }
                            }
                        }
                    }
                }
                if let cookie {
                    extensions.appendExtension(TLSExtensionType.cookie) { contents in
                        contents.appendVector(Byte2.self) { $0.append(contentsOf: cookie) }
                    }
                }
                if let parameters = configuration.quicTransportParameters {
                    extensions.appendExtension(TLSExtensionType.quicTransportParameters) { $0.append(contentsOf: parameters) }
                }
            }
        }
        return hello
    }

    private static func appendShare(_ group: TLSNamedGroup, _ key: RawSpan, to shares: inout [UInt8]) {
        shares.append(bigEndian: group.rawValue)
        shares.append(bigEndian: UInt16(key.byteCount))
        shares.append(copying: key)
    }
}
