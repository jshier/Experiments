public import Bytes
public import BytesCrypto

/// Who a client is, for servers that ask (mutual TLS): a certificate, those that lead from it to an authority the server knows, and the first
/// one's private key.
///
/// ```swift
/// var configuration = TLSClientConfiguration(serverName: "example.com")
/// configuration.identity = try TLSClientIdentity(certificateChain: [certificate, intermediate], key: .p256(key))
/// ```
///
/// It's sent only when the server asks during the handshake, and signs with an algorithm the server named; without one in common the server gets
/// no certificate, and decides. (A server that asks after the handshake gets no answer: `post_handshake_auth` isn't offered.)
public struct TLSClientIdentity: Sendable {
    /// A private key, of a kind that signs in TLS. Its copies share the one there is, which is cleared when the last of them goes.
    public struct PrivateKey: Sendable {
        enum Kind: Sendable {
            case p256(SecretBox<P256.PrivateKey>)
            case p384(SecretBox<P384.PrivateKey>)
            case p521(SecretBox<P521.PrivateKey>)
            // (These two share theirs themselves.)
            case ed25519(Ed25519.PrivateKey)
            case rsa(RSA.PrivateKey)
        }

        let kind: Kind

        /// P-256's, for ECDSA. (`key` itself is the caller's to clear, as with the other curves'.)
        public static func p256(_ key: P256.PrivateKey) -> PrivateKey { PrivateKey(kind: .p256(SecretBox(key))) }
        /// P-384's, for ECDSA.
        public static func p384(_ key: P384.PrivateKey) -> PrivateKey { PrivateKey(kind: .p384(SecretBox(key))) }
        /// P-521's, for ECDSA.
        public static func p521(_ key: P521.PrivateKey) -> PrivateKey { PrivateKey(kind: .p521(SecretBox(key))) }
        /// Ed25519's.
        public static func ed25519(_ key: Ed25519.PrivateKey) -> PrivateKey { PrivateKey(kind: .ed25519(key)) }
        /// RSA's, for PSS, and PKCS #1 v1.5 in TLS 1.2.
        public static func rsa(_ key: RSA.PrivateKey) -> PrivateKey { PrivateKey(kind: .rsa(key)) }

        private init(kind: Kind) { self.kind = kind }

        /// The public key that goes with it.
        package var publicKey: VerificationKey {
            switch kind {
            case let .p256(key): .p256(key.value.publicKey)
            case let .p384(key): .p384(key.value.publicKey)
            case let .p521(key): .p521(key.value.publicKey)
            case let .rsa(key): .rsa(key.publicKey)
            case let .ed25519(key): .ed25519(key.publicKey)
            }
        }

        /// A key from DER, whichever kind it is: PKCS #8, SEC 1 for a curve's, or PKCS #1 for RSA's.
        ///
        /// - Throws: ``BytesError/invalidValue`` for something else, or a kind that isn't here.
        public init(derRepresentation der: RawSpan) throws(BytesError) {
            self = try erasingDeadStack(depth: 1 << 15) { () throws(BytesError) in try Self.parse(der) }
        }

        private static func parse(_ der: RawSpan) throws(BytesError) -> PrivateKey {
            // Each refuses the others' by the algorithm it names.
            if let key = try? P256.PrivateKey(derRepresentation: der) {
                .p256(key)
            } else if let key = try? P384.PrivateKey(derRepresentation: der) {
                .p384(key)
            } else if let key = try? Ed25519.PrivateKey(derRepresentation: der) {
                .ed25519(key)
            } else if let key = try? P521.PrivateKey(derRepresentation: der) {
                .p521(key)
            } else if let key = try? RSA.PrivateKey(derRepresentation: der) {
                .rsa(key)
            } else {
                throw .invalidValue
            }
        }

        /// The first private key of a PEM text, which others and certificates may surround.
        ///
        /// - Parameters:
        ///   - text: The text.
        ///   - password: What it's encrypted with, if it is.
        /// - Throws: As ``BytesCrypto/PrivateKeyPEM/decode(_:password:)`` and ``init(derRepresentation:)``.
        public init(pem text: RawSpan, password: RawSpan? = nil) throws(BytesError) {
            var der = try PrivateKeyPEM.decode(text, password: password)
            defer { secureZero(&der) }
            try self.init(derRepresentation: der.span.bytes)
        }
    }

    /// The certificates, DER, each issued by the next one's subject. A root is best left out: the server has it, or doesn't trust it.
    public let certificateChain: [[UInt8]]
    let key: PrivateKey

    /// An identity.
    ///
    /// - Parameters:
    ///   - certificateChain: The certificates, DER, the client's own first.
    ///   - key: Its private key.
    /// - Throws: ``BytesError/invalidValue`` if the first certificate is another key's, and what parsing it throws.
    public init(certificateChain: [[UInt8]], key: PrivateKey) throws(BytesError) {
        // (A message has 24 bits for them all; a server takes far less.)
        guard let own = certificateChain.first, certificateChain.reduce(4, { $0 + $1.count + 5 }) < 1 << 24 else { throw .invalidValue }
        let certificate = try X509Certificate(derEncoded: own.span.bytes)
        // (Not a key that signs only with PSS: its schemes aren't among this one's.)
        guard certificate.publicKeyAlgorithm != .rsassaPSS, VerificationKey(certificate: certificate) == key.publicKey else { throw .invalidValue }
        self.certificateChain = certificateChain
        self.key = key
    }

    /// The schemes the key signs with, most wanted first. (In TLS 1.2 a curve goes with any hash, but nobody asks for only another's.)
    private func schemes(_ version: TLSVersion) -> [TLSSignatureScheme] {
        switch key.kind {
        case .p256: [.ecdsaP256SHA256]
        case .p384: [.ecdsaP384SHA384]
        case .p521: [.ecdsaP521SHA512]
        case .ed25519: [.ed25519]
        case .rsa: [.rsaPSSSHA256, .rsaPSSSHA384, .rsaPSSSHA512] + (version == .tls1_2 ? [.rsaPKCS1SHA256, .rsaPKCS1SHA384, .rsaPKCS1SHA512] : [])
        }
    }

    /// The scheme to sign with for a server that takes `accepted`, or nil if the key has none of them.
    func scheme(_ version: TLSVersion, accepted: [UInt16], offered: [TLSSignatureScheme]) -> TLSSignatureScheme? {
        schemes(version).first { accepted.contains($0.rawValue) && offered.contains($0) }
    }

    /// The signature of `content` as CertificateVerify has it.
    func signature(for content: RawSpan, _ scheme: TLSSignatureScheme) throws(BytesError) -> [UInt8] {
        switch key.kind {
        case let .p256(key):
            return key.value.signature(for: content).derRepresentation
        case let .p384(key):
            return key.value.signature(for: content).derRepresentation
        case let .p521(key):
            return key.value.signature(for: content).derRepresentation
        case let .rsa(key):
            return scheme.isPKCS1
                ? try key.signature(for: content, digestAlgorithm: scheme.digestAlgorithm)
                : try key.pssSignature(for: content, parameters: RSA.PSSParameters(digestAlgorithm: scheme.digestAlgorithm))
        case let .ed25519(key):
            let signature = key.signature(for: content)
            return [UInt8](copying: signature.span.bytes)
        }
    }
}

extension TLSClientHandshake {
    /// signature_algorithms' contents, or TLS 1.2's list: the schemes' values.
    static func schemes(_ list: RawSpan) throws(TLSFailure) -> [UInt16] {
        guard !list.isEmpty, list.byteCount.isMultiple(of: 2) else { throw .decodeError }
        var reader = TLSMessageReader(list), schemes: [UInt16] = []
        while !reader.isAtEnd {
            try schemes.append(reader.uint16())
        }
        return schemes
    }

    /// The identity, and what it signs with, if the server asked and takes it.
    var chosenIdentity: (identity: TLSClientIdentity, scheme: TLSSignatureScheme)? {
        guard certificateRequested, let identity = configuration.identity, let version, let scheme = identity.scheme(version, accepted: acceptedSchemes, offered: configuration.signatureSchemes) else { return nil }
        return (identity, scheme)
    }

    /// CertificateVerify, with the signature of `content`.
    static func appendCertificateVerify(_ identity: TLSClientIdentity, _ scheme: TLSSignatureScheme, for content: RawSpan, to flight: inout [UInt8]) throws(TLSFailure) {
        // (It fails only if the machine does.)
        guard let signature = try? identity.signature(for: content, scheme) else { throw .internalError }
        flight.appendMessage(.certificateVerify) { body in
            body.append(bigEndian: scheme.rawValue)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += signature }
        }
    }
}
