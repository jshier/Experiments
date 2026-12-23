import Bytes
import BytesCrypto

// TLS 1.2's client handshake (RFC 5246, 7), from the ServerHello that chooses it: the server's certificate, its ephemeral key
// signed with the certificate's, and this side's answer once the caller has judged the certificate. ECDHE with an AEAD only
// (RFC 9325, 4.2): no other key exchange, no renegotiation, no resumption, no compression, no client certificate.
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
    /// The ECDHE secret and this side's public key, from ServerKeyExchange until the certificate is accepted.
    var exchange: (secret: TLSClientHandshake.SharedSecret, publicKey: [UInt8])?
    /// Each side's keys, from this side's last flight on.
    var keys: (client: TLSTrafficKeys, server: TLSTrafficKeys)?
    /// What the server's Finished must say.
    var serverVerifyData = InlineArray<12, UInt8>(repeating: 0)
}

extension TLSClientHandshake {
    /// Whether the server's ChangeCipherSpec may come now: this side's Finished has been made, and none of the server's has
    /// come. One any earlier would have the rest protected with keys an attacker knows (CVE-2014-0224).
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
    static func appendExtensions12(to extensions: inout [UInt8]) {
        extensions.appendExtension(TLSExtensionType.extendedMasterSecret) { _ in }
        extensions.appendExtension(TLSExtensionType.renegotiationInfo) { $0.append(0) }
        extensions.appendExtension(TLSExtensionType.ecPointFormats) { contents in contents.appendVector(Byte.self) { $0.append(0) } }
    }

    // MARK: - Messages in

    /// A ServerHello without supported_versions, its random without a downgrade's mark, its suite one of TLS 1.2's.
    mutating func handleServerHello12(
        _ message: RawSpan, random: RawSpan, session: RawSpan, suite: TLS12CipherSuite, extensions block: RawSpan
    ) throws(TLSAlert) {
        // The session ID sent is random: a server that repeats it claims to resume a session there never was.
        guard sessionID.isEmpty || !constantTimeEquals(session, sessionID.span.bytes) else { throw .illegalParameter }
        var hasExtendedMasterSecret = false, isRenegotiationSecure = false
        var extensions = TLSExtensionReader(block)
        var type: UInt16 = 0
        while let contents = try extensions.next(type: &type) {
            guard offeredExtensions.contains(type) else { throw .unsupportedExtension }
            switch type {
            case TLSExtensionType.serverName:
                guard contents.isEmpty else { throw .decodeError }
            case TLSExtensionType.extendedMasterSecret:
                guard contents.isEmpty else { throw .decodeError }
                hasExtendedMasterSecret = true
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
        version = .tls1_2
        var transcript = TLSTranscript(suite: suite.protection)
        transcript.add(clientHello.span.bytes)
        transcript.add(message)
        self.transcript = transcript
        clientHello = []
        state = .certificate12
    }

    /// Any message after it.
    mutating func handle12(_ type: TLSHandshakeType, message: RawSpan, _ body: RawSpan) throws(TLSAlert) {
        switch type {
        case .certificate:
            try handleCertificate12(body)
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
        case .finished:
            guard let tls12 else { throw .internalError }
            guard body.byteCount == 12 else { throw .decodeError }
            guard constantTimeEquals(body, tls12.serverVerifyData.span.bytes) else { throw .decryptError }
            state = .complete
            return
        default:
            throw .unexpectedMessage
        }
        transcript?.add(message)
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
        guard try reader.uint8() == 3, let group = try TLSNamedGroup(rawValue: reader.uint16()) else { throw .illegalParameter }
        let key = try reader.vector(Byte.self)
        guard key.byteCount == group.publicKeyByteCount else { throw .illegalParameter }
        let scheme = try reader.uint16()
        let signature = try reader.vector(Byte2.self)
        try reader.expectEnd()

        // client_random, server_random, and the parameters: as they were sent, up to the key's end.
        let parameters = body.extracting(first: 4 &+ key.byteCount)
        var content = InlineArray<165, UInt8>(repeating: 0)
        do {
            var span = content.mutableSpan
            span.copyBytes(from: clientRandom.span.bytes, toByteOffset: 0)
            span.copyBytes(from: serverRandom.span.bytes, toByteOffset: 32)
            span.copyBytes(from: parameters, toByteOffset: 64)
        }
        try checkSignature12(signature, scheme: TLSSignatureScheme(rawValue: scheme), of: content.span.bytes.extracting(first: 64 &+ parameters.byteCount), suite)

        // Only now is the server's key anything to go by. The keys made for TLS 1.3's shares, which that ServerHello left
        // unused, serve here: each is still for one exchange.
        if group == .secp384r1 { p384 = P384.PrivateKey() }
        let publicKey: [UInt8]? = switch group {
        case .x25519: x25519.map { [UInt8](copying: $0.publicKey.rawBytes.span.bytes) }
        case .secp256r1: p256.map { [UInt8](copying: $0.publicKey.x963Bytes.span.bytes) }
        case .secp384r1: p384.map { [UInt8](copying: $0.publicKey.x963Bytes.span.bytes) }
        }
        guard let publicKey else { throw .internalError }
        let secret = try sharedSecret(group, key)
        tls12?.exchange = (secret, publicKey)
        (x25519, p256, p384) = (nil, nil, nil)
    }

    /// Checks a signature by the server's first certificate.
    ///
    /// Not TLS 1.3's rules (`handleCertificateVerify`): the key must be the kind the suite names, a scheme's curve is only
    /// TLS 1.3's (an ECDSA key signs with any hash, RFC 8422, 5.1.3), and PKCS #1 v1.5 is allowed.
    private func checkSignature12(_ signature: RawSpan, scheme: TLSSignatureScheme?, of signed: RawSpan, _ suite: TLS12CipherSuite) throws(TLSAlert) {
        let leaf = certificateChain[0]
        guard let certificate = try? X509Certificate(derEncoded: leaf.span.bytes) else { throw .badCertificate }
        guard certificate.keyUsage?.contains(.digitalSignature) ?? true, certificate.publicKeyAlgorithm == (suite.isECDSA ? .ecPublicKey : .rsaEncryption) else { throw .illegalParameter }
        let isValid: Bool
        switch scheme {
        case .ecdsaP256SHA256, .ecdsaP384SHA384:
            guard suite.isECDSA else { throw .illegalParameter }
            let digest = Self.digest(signed, isSHA384: scheme == .ecdsaP384SHA384)
            switch certificate.namedCurve {
            case .prime256v1:
                guard let key = try? P256.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
                guard let value = try? P256.Signature(derRepresentation: signature) else { throw .decryptError }
                isValid = key.isValidSignature(value, digest: digest.bytes)
            case .secp384r1:
                guard let key = try? P384.PublicKey(x963Representation: certificate.publicKey) else { throw .badCertificate }
                guard let value = try? P384.Signature(derRepresentation: signature) else { throw .decryptError }
                isValid = key.isValidSignature(value, digest: digest.bytes)
            default:
                throw .illegalParameter // A curve that wasn't offered (RFC 8422, 5.1.1).
            }
        case .rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512, .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512:
            guard !suite.isECDSA else { throw .illegalParameter }
            guard let key = try? RSA.PublicKey(certificate: certificate) else { throw .badCertificate }
            let algorithm: RSA.DigestAlgorithm = switch scheme {
            case .rsaPSSSHA256, .rsaPKCS1SHA256: .sha256
            case .rsaPSSSHA384, .rsaPKCS1SHA384: .sha384
            default: .sha512
            }
            switch scheme {
            case .rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512:
                isValid = key.isValidSignature(signature, for: signed, digestAlgorithm: algorithm)
            default:
                isValid = key.isValidPSSSignature(signature, for: signed, parameters: RSA.PSSParameters(digestAlgorithm: algorithm))
            }
        case nil:
            throw .illegalParameter
        }
        guard isValid else { throw .decryptError }
    }

    /// SHA-256 or SHA-384 of `bytes`.
    private static func digest(_ bytes: RawSpan, isSHA384: Bool) -> TLSSecret {
        var transcript = TLSTranscript(suite: isSHA384 ? .aes256GCMSHA384 : .aes128GCMSHA256)
        transcript.add(bytes)
        return transcript.hash
    }

    /// RFC 5246, 7.4.4. Nothing in it matters to a client without a certificate but that it's well formed.
    private func handleCertificateRequest12(_ body: RawSpan) throws(TLSAlert) {
        var reader = TLSMessageReader(body)
        let types = try reader.vector(Byte.self)
        let algorithms = try reader.vector(Byte2.self)
        var authorities = try TLSMessageReader(reader.vector(Byte2.self))
        try reader.expectEnd()
        guard !types.isEmpty, !algorithms.isEmpty, algorithms.byteCount.isMultiple(of: 2) else { throw .decodeError }
        while !authorities.isAtEnd {
            guard try !authorities.vector(Byte2.self).isEmpty else { throw .decodeError }
        }
    }

    // MARK: - Messages out

    /// This side's flight, once the certificate is accepted: an empty Certificate if one was asked for, and ClientKeyExchange,
    /// both at `.initial`; then Finished, at `.handshake`.
    mutating func exchangeKeys12() {
        guard var tls12, var transcript, let exchange = tls12.exchange else { preconditionFailure("ServerKeyExchange came before ServerHelloDone") }
        var flight: [UInt8] = []
        if certificateRequested {
            flight.appendMessage(.certificate) { body in body.appendVector(Byte3.self) { _ in } }
        }
        flight.appendMessage(.clientKeyExchange) { body in body.appendVector(Byte.self) { $0.append(contentsOf: exchange.publicKey) } }
        transcript.add(flight.span.bytes)
        let hash = transcript.hash
        let secret = tls12.hasExtendedMasterSecret
            ? TLS12MasterSecret(sharedSecret: exchange.secret.bytes, sessionHash: hash.bytes, suite: tls12.suite)
            : TLS12MasterSecret(sharedSecret: exchange.secret.bytes, clientRandom: clientRandom, serverRandom: tls12.serverRandom, suite: tls12.suite)
        tls12.keys = secret.keys(clientRandom: clientRandom, serverRandom: tls12.serverRandom)
        var finished: [UInt8] = []
        let verifyData = secret.verifyData(isClient: true, transcriptHash: hash.bytes)
        finished.appendMessage(.finished) { $0.append(copying: verifyData.span.bytes) }
        transcript.add(finished.span.bytes)
        let ownHash = transcript.hash
        tls12.serverVerifyData = secret.verifyData(isClient: false, transcriptHash: ownHash.bytes)
        tls12.exchange = nil
        initialOutput.append(contentsOf: flight)
        handshakeOutput.append(contentsOf: finished)
        self.tls12 = tls12
        self.transcript = nil
        state = .finished12
    }
}

extension TLSNamedGroup {
    /// A public key's length: X25519's 32 bytes, or an uncompressed point's, the only form there is (RFC 8422, 5.4.1).
    var publicKeyByteCount: Int {
        switch self {
        case .x25519: 32
        case .secp256r1: 65
        case .secp384r1: 97
        }
    }
}
