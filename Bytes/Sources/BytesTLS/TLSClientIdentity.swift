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
    /// A private key, of a kind that signs in TLS.
    public enum PrivateKey: Sendable {
        case p256(P256.PrivateKey)
        case p384(P384.PrivateKey)
        case p521(P521.PrivateKey)
        case ed25519(Ed25519.PrivateKey)
        case rsa(RSA.PrivateKey)

        /// A key from DER, whichever kind it is: PKCS #8, SEC 1 for a curve's, or PKCS #1 for RSA's.
        ///
        /// - Throws: ``BytesError/invalidValue`` for something else, or a kind that isn't here.
        public init(derRepresentation der: RawSpan) throws(BytesError) {
            // Each refuses the others' by the algorithm it names.
            if let key = try? P256.PrivateKey(derRepresentation: der) {
                self = .p256(key)
            } else if let key = try? P384.PrivateKey(derRepresentation: der) {
                self = .p384(key)
            } else if let key = try? Ed25519.PrivateKey(derRepresentation: der) {
                self = .ed25519(key)
            } else if let key = try? P521.PrivateKey(derRepresentation: der) {
                self = .p521(key)
            } else if let key = try? RSA.PrivateKey(derRepresentation: der) {
                self = .rsa(key)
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
        let isKeys: Bool = switch key {
        case let .p256(key):
            certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .prime256v1
                && (try? P256.PublicKey(x963Representation: certificate.publicKey)) == key.publicKey
        case let .p384(key):
            certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .secp384r1
                && (try? P384.PublicKey(x963Representation: certificate.publicKey)) == key.publicKey
        case let .p521(key):
            certificate.publicKeyAlgorithm == .ecPublicKey && certificate.namedCurve == .secp521r1
                && (try? P521.PublicKey(x963Representation: certificate.publicKey)) == key.publicKey
        case let .rsa(key):
            certificate.publicKeyAlgorithm == .rsaEncryption && (try? RSA.PublicKey(certificate: certificate)) == key.publicKey
        case let .ed25519(key):
            certificate.publicKeyAlgorithm == .ed25519 && (try? Ed25519.PublicKey(certificate: certificate)) == key.publicKey
        }
        guard isKeys else { throw .invalidValue }
        self.certificateChain = certificateChain
        self.key = key
    }

    /// The schemes the key signs with, most wanted first. (In TLS 1.2 a curve goes with any hash, but nobody asks for only another's.)
    private func schemes(_ version: TLSVersion) -> [TLSSignatureScheme] {
        switch key {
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
        switch key {
        case let .p256(key):
            return key.signature(for: content).derRepresentation
        case let .p384(key):
            return key.signature(for: content).derRepresentation
        case let .p521(key):
            return key.signature(for: content).derRepresentation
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
    static func schemes(_ list: RawSpan) throws(TLSAlert) -> [UInt16] {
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
    static func appendCertificateVerify(_ identity: TLSClientIdentity, _ scheme: TLSSignatureScheme, for content: RawSpan, to flight: inout [UInt8]) throws(TLSAlert) {
        // (It fails only if the machine does.)
        guard let signature = try? identity.signature(for: content, scheme) else { throw .internalError }
        flight.appendMessage(.certificateVerify) { body in
            body.append(bigEndian: scheme.rawValue)
            body.appendVector(Byte2.self) { $0 += signature }
        }
    }
}
