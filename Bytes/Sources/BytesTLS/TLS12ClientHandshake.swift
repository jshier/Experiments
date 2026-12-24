import Bytes
import BytesCrypto

// TLS 1.2's client handshake (RFC 5246, 7), from the ServerHello that chooses it: the server's certificate, its ephemeral key
// signed with the certificate's, and this side's answer once the caller has judged the certificate. ECDHE with an AEAD only
// (RFC 9325, 4.2): no other key exchange, no renegotiation, no compression. Resumption is in TLS12Resumption.swift.
//
// Its messages are the same state machine's as TLS 1.3's (`TLSClientHandshake`), so they're as strictly ordered. All of them
// are at the `.initial` level, unprotected, but for each side's Finished, at `.handshake`: the record layer changes keys
// before it, and refuses a ChangeCipherSpec anywhere but where `expectsChangeCipherSpec` says.

/// What a TLS 1.2 handshake keeps between its messages.
struct TLS12Handshake {
    let suite: TLS12CipherSuite
    let serverRandom: InlineArray<32, UInt8>
    /// Whether the server agreed to the extended master secret (RFC 7627).
    let hasExtendedMasterSecret: Bool
    /// Whether the server said that a CertificateStatus may come (RFC 6066, 8).
    var sendsStatus = false
    /// The ECDHE secret and this side's public key, from ServerKeyExchange until the certificate is accepted.
    var exchange: (secret: TLSClientHandshake.SharedSecret, publicKey: [UInt8])?
    /// The messages so far, for the client's CertificateVerify, which signs them with a hash of its own; nil without an identity, or once the
    /// server hasn't asked.
    var messages: [UInt8]?
    /// Each side's keys, from this side's last flight on.
    var keys: (client: TLSTrafficKeys, server: TLSTrafficKeys)?
    /// What both Finished are made from, until the server's has come.
    var secret: TLS12MasterSecret?
    /// The session's ID, if the server gave it one, and whether it said that a ticket comes; and that ticket.
    var serverSessionID: [UInt8] = []
    var givesTicket = false
    var ticket: (lifetime: UInt32, ticket: [UInt8])?
}

extension TLSClientHandshake {
    /// Whether the server's ChangeCipherSpec may come now: this side's Finished has been made, or the server goes on with a session, and nothing but the server's
    /// Finished is to come. One any earlier would have the rest protected with keys an attacker knows (CVE-2014-0224).
    package var expectsChangeCipherSpec: Bool { state == .finished12 && carry.isEmpty }

    /// The suites of TLS 1.2 offered, ECDSA's before RSA's, in TLS 1.3's order.
    static var cipherSuites12: [TLS12CipherSuite] {
        #if HardwareCrypto && arch(arm64) && !Portable
        [.ecdheECDSAWithAES128GCMSHA256, .ecdheRSAWithAES128GCMSHA256, .ecdheECDSAWithAES256GCMSHA384, .ecdheRSAWithAES256GCMSHA384,
         .ecdheECDSAWithChaCha20Poly1305SHA256, .ecdheRSAWithChaCha20Poly1305SHA256]
        #else
        [.ecdheECDSAWithChaCha20Poly1305SHA256, .ecdheRSAWithChaCha20Poly1305SHA256,
         .ecdheECDSAWithAES128GCMSHA256, .ecdheRSAWithAES128GCMSHA256, .ecdheECDSAWithAES256GCMSHA384, .ecdheRSAWithAES256GCMSHA384]
        #endif
    }

    /// The ClientHello's extensions for a server that chooses TLS 1.2: the extended master secret (RFC 7627), secure
    /// renegotiation's (RFC 5746), which says that this isn't one, and uncompressed points (RFC 8422, 5.1.2).
    ///
    /// - Parameter ticket: The session's that's offered; empty to ask for one (RFC 5077, 3.2), `nil` for neither.
    static func appendExtensions12(to extensions: inout [UInt8], ticket: [UInt8]?) {
        if let ticket { extensions.appendExtension(TLSExtensionType.sessionTicket) { $0 += ticket } }
        extensions.appendExtension(TLSExtensionType.extendedMasterSecret) { _ in }
        extensions.appendExtension(TLSExtensionType.renegotiationInfo) { $0.append(0) }
        extensions.appendExtension(TLSExtensionType.ecPointFormats) { contents in contents.appendVector(Byte.self) { $0.append(0) } }
    }

    // MARK: - Messages in

    /// A ServerHello without supported_versions, its random without a downgrade's mark, its suite one of TLS 1.2's.
    mutating func handleServerHello12(
        _ message: RawSpan, random: RawSpan, session: RawSpan, suite: TLS12CipherSuite, extensions block: RawSpan
    ) throws(TLSAlert) {
        // A server that repeats the session ID goes on with the session offered, whether that's what the ID stands for or it came along with a ticket
        // (RFC 5077, 3.4). If there was none, the ID was random, and the server claims to resume a session there never was.
        let isResumption = !sessionID.isEmpty && constantTimeEquals(session, sessionID.span.bytes)
        guard !isResumption || session12 != nil else { throw .illegalParameter }
        var hasExtendedMasterSecret = false, isRenegotiationSecure = false, givesTicket = false, sendsStatus = false
        var extensions = TLSExtensionReader(block)
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            guard offeredExtensions.contains(type) else { throw .unsupportedExtension }
            switch type {
            case TLSExtensionType.serverName:
                guard contents.isEmpty else { throw .decodeError }
            case TLSExtensionType.statusRequest:
                // RFC 6066, 8: CertificateStatus may follow the certificates, or not after all.
                guard contents.isEmpty else { throw .decodeError }
                sendsStatus = true
            case TLSExtensionType.extendedMasterSecret:
                guard contents.isEmpty else { throw .decodeError }
                hasExtendedMasterSecret = true
            case TLSExtensionType.sessionTicket:
                guard contents.isEmpty else { throw .decodeError }
                givesTicket = true
            case TLSExtensionType.renegotiationInfo:
                // RFC 5746, 3.4: empty, in a first handshake.
                guard contents.byteCount == 1, contents.byte(at: 0) == 0 else { throw .handshakeFailure }
                isRenegotiationSecure = true
            case TLSExtensionType.ecPointFormats:
                var reader = TLSMessageReader(contents)
                var formats = try TLSMessageReader(reader.vector(Byte.self))
                try reader.expectEnd()
                var hasUncompressed = false
                while !formats.isAtEnd {
                    if try formats.uint8() == 0 { hasUncompressed = true }
                }
                guard hasUncompressed else { throw .illegalParameter } // RFC 8422, 5.2.
            case TLSExtensionType.applicationLayerProtocolNegotiation:
                try handleApplicationProtocol(contents)
            case TLSExtensionType.supportedGroups:
                break // Not a server's to send, but some do (F5's BIG-IP), and OpenSSL and BoringSSL let them.
            default:
                throw .illegalParameter
            }
        }
        // RFC 9325, 3.5: a server that doesn't know secure renegotiation is refused.
        guard isRenegotiationSecure else { throw .handshakeFailure }
        var serverRandom = InlineArray<32, UInt8>(repeating: 0)
        var span = serverRandom.mutableSpan
        span.copyBytes(from: random, toByteOffset: 0)
        tls12 = TLS12Handshake(suite: suite, serverRandom: serverRandom, hasExtendedMasterSecret: hasExtendedMasterSecret)
        tls12?.serverSessionID = [UInt8](copying: session)
        tls12?.givesTicket = givesTicket
        tls12?.sendsStatus = sendsStatus
        version = .tls1_2
        var transcript = TLSTranscript(suite: suite.protection)
        transcript.add(clientHello.span.bytes)
        transcript.add(message)
        if configuration.identity != nil { tls12?.messages = clientHello + [UInt8](copying: message) }
        self.transcript = transcript
        clientHello = []
        state = .certificate12
        if isResumption, let session12 { try resume12(session12) }
    }

    /// Any message after it.
    mutating func handle12(_ type: TLSHandshakeType, message: RawSpan, _ body: RawSpan) throws(TLSAlert) {
        switch type {
        case .certificate:
            try handleCertificate12(body)
            state = tls12?.sendsStatus == true ? .certificateStatus12 : .serverKeyExchange12
        case .certificateStatus:
            var reader = TLSMessageReader(body)
            certificateStatus = try [UInt8](copying: reader.certificateStatus())
            state = .serverKeyExchange12
        case .serverKeyExchange:
            try handleServerKeyExchange(body)
            state = .certificateRequestOrDone12
        case .certificateRequest:
            try handleCertificateRequest12(body)
            certificateRequested = true
            state = .serverHelloDone12
        case .serverHelloDone:
            guard body.isEmpty else { throw .decodeError }
            state = .certificateDecision12
        case .newSessionTicket:
            try handleTicket12(body)
            state = .finished12
        case .finished:
            return try handleFinished12(message, body)
        default:
            throw .unexpectedMessage
        }
        transcript?.add(message)
        // (Without asking for the property's bytes: they're appended in place.)
        if tls12?.messages != nil { tls12!.messages!.append(copying: message) }
    }

    private mutating func handleCertificate12(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        var list = try TLSMessageReader(reader.vector(Byte3.self))
        try reader.expectEnd()
        var chain: [[UInt8]] = []
        while !list.isAtEnd {
            let certificate = try list.vector(Byte3.self)
            guard !certificate.isEmpty else { throw .decodeError }
            guard chain.count < 32 else { throw .badCertificate } // As in TLS 1.3.
            chain.append([UInt8](copying: certificate))
        }
        guard !chain.isEmpty else { throw .decodeError }
        certificateChain = chain
    }

    /// The server's ephemeral public key, signed with its certificate's over both randoms (RFC 8422, 5.4).
    private mutating func handleServerKeyExchange(_ body: RawSpan) throws(TLSAlert) {
        guard let suite = tls12?.suite, let serverRandom = tls12?.serverRandom else { throw .internalError }
        var reader = TLSMessageReader(body)
        // named_curve: the only kind RFC 8422 leaves.
        guard try reader.uint8() == 3, let group = try TLSNamedGroup(rawValue: reader.uint16()), group != .x25519MLKEM768, configuration.offers(group) else {
            throw .illegalParameter // The hybrid is TLS 1.3's only.
        }
        let key = try reader.vector(Byte.self)
        guard key.byteCount == group.publicKeyByteCount else { throw .illegalParameter }
        let scheme = try reader.uint16()
        let signature = try reader.vector(Byte2.self)
        try reader.expectEnd()

        // client_random, server_random, and the parameters: as they were sent, up to the key's end.
        let parameters = body.extracting(first: 4 &+ key.byteCount)
        var content = InlineArray<201, UInt8>(repeating: 0)
        do {
            var span = content.mutableSpan
            span.copyBytes(from: clientRandom.span.bytes, toByteOffset: 0)
            span.copyBytes(from: serverRandom.span.bytes, toByteOffset: 32)
            span.copyBytes(from: parameters, toByteOffset: 64)
        }
        try checkSignature12(signature, scheme: TLSSignatureScheme(rawValue: scheme), of: content.span.bytes.extracting(first: 64 &+ parameters.byteCount), suite)

        // Only now is the server's key anything to go by. A key made for TLS 1.3's shares, which that ServerHello left unused, serves here:
        // it's still for one exchange.
        var generator = SystemRandomNumberGenerator()
        shares.add(group, using: &generator)
        var publicKey: [UInt8] = []
        publicKey.reserveCapacity(group.publicKeyByteCount)
        shares.appendPublicKey(group, to: &publicKey)
        let secret = try sharedSecret(group, key)
        tls12?.exchange = (secret, publicKey)
        shares = TLSKeyShares()
    }

    /// Checks a signature by the server's first certificate.
    ///
    /// Not TLS 1.3's rules (`handleCertificateVerify`): the key must be the kind the suite names, a scheme's curve is only
    /// TLS 1.3's (an ECDSA key signs with any hash, RFC 8422, 5.1.3), and PKCS #1 v1.5 is allowed.
    private func checkSignature12(_ signature: RawSpan, scheme: TLSSignatureScheme?, of signed: RawSpan, _ suite: TLS12CipherSuite) throws(TLSAlert) {
        // RFC 5246, 7.4.3: one of those offered.
        guard let scheme, configuration.signatureSchemes.contains(scheme) else { throw .illegalParameter }
        let leaf = certificateChain[0]
        guard let certificate = try? X509Certificate(derEncoded: leaf.span.bytes) else { throw .badCertificate }
        guard certificate.keyUsage?.contains(.digitalSignature) ?? true, certificate.isSigner(of: suite) else { throw .illegalParameter }
        let isValid: Bool
        switch scheme {
        case .ecdsaP256SHA256, .ecdsaP384SHA384, .ecdsaP521SHA512:
            guard suite.isECDSA else { throw .illegalParameter }
            var storage = InlineArray<64, UInt8>(repeating: 0)
            scheme.digestAlgorithm.hash(signed, into: &storage)
            let digest = storage.span.bytes.extracting(first: scheme.digestAlgorithm.digestByteCount)
            switch certificate.namedCurve {
            case .prime256v1:
                guard let key = try? P256.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
                guard let value = try? P256.Signature(derRepresentation: signature) else { throw .decryptError }
                isValid = key.isValidSignature(value, digest: digest)
            case .secp384r1:
                guard let key = try? P384.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
                guard let value = try? P384.Signature(derRepresentation: signature) else { throw .decryptError }
                isValid = key.isValidSignature(value, digest: digest)
            case .secp521r1:
                guard let key = try? P521.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
                guard let value = try? P521.Signature(derRepresentation: signature) else { throw .decryptError }
                isValid = key.isValidSignature(value, digest: digest)
            default:
                throw .illegalParameter // A curve that wasn't offered (RFC 8422, 5.1.1).
            }
        case .ed25519:
            guard certificate.publicKeyAlgorithm == .ed25519 else { throw .illegalParameter }
            guard let key = try? Ed25519.PublicKey(certificate: certificate) else { throw .badCertificate }
            isValid = key.isValidSignature(signature, for: signed)
        case .rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512, .rsaPSSKeySHA256, .rsaPSSKeySHA384, .rsaPSSKeySHA512, .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512:
            guard certificate.publicKeyAlgorithm == scheme.rsaKeyAlgorithm else { throw .illegalParameter }
            guard let key = try? RSA.PublicKey(certificate: certificate) else { throw .badCertificate }
            isValid = scheme.isPKCS1
                ? key.isValidSignature(signature, for: signed, digestAlgorithm: scheme.digestAlgorithm)
                : key.isValidPSSSignature(signature, for: signed, parameters: RSA.PSSParameters(digestAlgorithm: scheme.digestAlgorithm))
        }
        guard isValid else { throw .decryptError }
    }

    /// RFC 5246, 7.4.4. The kinds of certificate say less than the algorithms, and the authorities are hints: only that they're well formed
    /// matters.
    private mutating func handleCertificateRequest12(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        let types = try reader.vector(Byte.self)
        let algorithms = try reader.vector(Byte2.self)
        var authorities = try TLSMessageReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        guard !types.isEmpty else { throw .decodeError }
        acceptedSchemes = try Self.schemes(algorithms)
        while !authorities.isAtEnd {
            guard try !authorities.vector(Byte2.self).isEmpty else { throw .decodeError }
        }
    }

    // MARK: - Messages out

    /// This side's flight, once the certificate is accepted: Certificate if one was asked for, empty without one, ClientKeyExchange, and
    /// with a certificate CertificateVerify, all at `.initial`; then Finished, at `.handshake`.
    mutating func exchangeKeys12() throws(TLSAlert) {
        guard var tls12, var transcript, let exchange = tls12.exchange else { preconditionFailure("ServerKeyExchange came before ServerHelloDone") }
        var flight: [UInt8] = []
        let chosen = chosenIdentity
        if certificateRequested {
            flight.appendMessage(.certificate) { body in
                body.appendVector(Byte3.self) { list in
                    for certificate in chosen?.identity.certificateChain ?? [] {
                        list.appendVector(Byte3.self) { $0 += certificate }
                    }
                }
            }
        }
        flight.appendMessage(.clientKeyExchange) { body in body.appendVector(Byte.self) { $0.append(contentsOf: exchange.publicKey) } }
        transcript.add(flight.span.bytes)
        let hash = transcript.hash
        let secret = tls12.hasExtendedMasterSecret
            ? TLS12MasterSecret(sharedSecret: exchange.secret.bytes, sessionHash: hash.bytes, suite: tls12.suite)
            : TLS12MasterSecret(sharedSecret: exchange.secret.bytes, clientRandom: clientRandom, serverRandom: tls12.serverRandom, suite: tls12.suite)
        tls12.exchange?.secret.clear()
        tls12.keys = secret.keys(clientRandom: clientRandom, serverRandom: tls12.serverRandom)
        if let chosen, let messages = tls12.messages {
            // RFC 5246, 7.4.8: every message so far, these included. (The master secret's hash ends before it, RFC 7627, 3.)
            let start = flight.count, content = messages + flight
            try Self.appendCertificateVerify(chosen.identity, chosen.scheme, for: content.span.bytes, to: &flight)
            transcript.add(flight.span.bytes.extracting(droppingFirst: start))
        }
        tls12.messages = nil
        var finished: [UInt8] = []
        let flightHash = transcript.hash
        let verifyData = secret.verifyData(isClient: true, transcriptHash: flightHash.bytes)
        finished.appendMessage(.finished) { $0.append(copying: verifyData.span.bytes) }
        transcript.add(finished.span.bytes)
        tls12.secret = secret
        tls12.exchange = nil
        initialOutput.append(contentsOf: flight)
        handshakeOutput.append(contentsOf: finished)
        state = tls12.givesTicket ? .ticket12 : .finished12
        self.tls12 = tls12
        self.transcript = transcript
    }
}

extension TLSNamedGroup {
    /// A public key's length: X25519's 32 bytes, or an uncompressed point's, the only form there is (RFC 8422, 5.4.1).
    var publicKeyByteCount: Int {
        switch self {
        case .x25519MLKEM768: 1120 // The server's: a ciphertext and X25519's key.
        case .x25519: 32
        case .secp256r1: 65
        case .secp384r1: 97
        case .secp521r1: 133
        }
    }
}

private extension X509Certificate {
    /// Whether the key is of the kind that signs for `suite`: Ed25519's are ECDSA's (RFC 8422, 5.1).
    func isSigner(of suite: TLS12CipherSuite) -> Bool {
        suite.isECDSA ? publicKeyAlgorithm == .ecPublicKey || publicKeyAlgorithm == .ed25519 : publicKeyAlgorithm == .rsaEncryption || publicKeyAlgorithm == .rsassaPSS
    }
}
