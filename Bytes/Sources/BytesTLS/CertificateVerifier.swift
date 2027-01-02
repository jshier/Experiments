internal import Bytes
internal import BytesCrypto

/// Validates the certificate chain a TLS server sends: RFC 5280's path validation to a certificate in a ``TrustStore``, and
/// RFC 9525's check that the server's certificate is for the host asked for.
///
/// ```swift
/// let verifier = CertificateVerifier(trustStore: try TrustStore(pem: bundle))
/// try verifier.verify(chain: certificateMessage, host: host.utf8Span.span.bytes, unixTime: now)
/// // The first certificate's key may check CertificateVerify now, and not before.
/// ```
///
/// Whatever isn't certain is refused. Each step requires:
///
/// - strict DER, no repeated extension, and no critical one this type doesn't implement, but for those on policies, which are passed over;
/// - the time within the validity of every certificate, the trusted one's too;
/// - signatures by the issuer's key with SHA-256, SHA-384, or SHA-512, and RSA (PKCS #1 or PSS, 2,048 to 8,192 bits) or
///   ECDSA (P-256 or P-384), to a trusted certificate, whose own signature says nothing and isn't checked;
/// - issuers that are certificate authorities (basic constraints), may sign certificates (key usage, if there's one), and
///   keep to their path length and name constraints (DNS names, addresses, directory names, email addresses, and URIs; a name of
///   another kind that's constrained is refused);
/// - `serverAuth` in each extended key usage there is, and `digitalSignature` in the server's key usage if there's one (or what ``serverKeyUsage`` says);
/// - a subject alternative name for the host. Common names are never read.
///
/// The peer's certificates may come in any order, with others among them; paths are tried until one is good, within limits
/// that bound the work a hostile chain can ask for. As in curl, any certificate in the store is trusted by itself: an
/// intermediate ends a path, and a server's certificate that's in the store (a self-signed one, usually) needs no issuer.
///
/// Revocation is checked only by lists given (``revocationLists``): nothing is fetched, and certificate
/// transparency isn't looked at. An OCSP response that the server sent is ``verifyStatus(_:chain:unixTime:)``'s to check.
public struct CertificateVerifier: Sendable {
    /// The certificates trusted.
    public var trustStore: TrustStore
    /// The lists that say which certificates are revoked, or nil (the default) for no such check.
    ///
    /// With them every certificate in the path but the root needs one that its issuer signed, in force now, on which it isn't; as with
    /// curl's `--crlfile`, and OpenSSL's `-crl_check_all`. Paths then end only in a self-signed certificate of the store, since the list
    /// that a trusted intermediate could be on is its issuer's. A list's signature may be over any hash ``BytesCrypto/X509Certificate/isSigned(by:)``
    /// takes, SHA-1 with RSA among them. Lists only of changes (delta), of several issuers' certificates (indirect), or for some
    /// reasons are passed over.
    public var revocationLists: RevocationLists?
    /// What a key usage in the server's certificate must allow: the same as the handshake's ``TLSClientConfiguration/serverKeyUsage``.
    public var serverKeyUsage = ServerKeyUsage.strict

    /// The most certificates in a path, the server's and the trusted one included.
    package static var maximumPathLength: Int { 8 }
    /// The most signatures checked for one chain.
    package static var maximumSignatureChecks: Int { 16 }
    /// How many of the certificates sent are looked at.
    package static var maximumSentCertificates: Int { 32 }
    /// The most names and name constraints read, each time one is, for one chain.
    package static var maximumNameComparisons: Int { 250_000 }

    /// A verifier trusting `trustStore`'s certificates.
    public init(trustStore: TrustStore) { self.trustStore = trustStore }

    /// Validates `chain` for `host` at `unixTime`. Returning is the only way to say the chain is good.
    ///
    /// - Parameters:
    ///   - chain: The certificates' DER as the server sent them, its own first.
    ///   - host: The host asked for: a DNS name (ASCII; an internationalized one in its `xn--` form), an IPv4 address of four
    ///     decimal numbers, or an IPv6 address, in brackets or not, without a zone.
    ///   - unixTime: The time, in seconds since 1970.
    /// - Returns: The path found, and the times at which it's good.
    /// - Throws: ``CertificateError``. Of several problems, the path's come first (a missing issuer before any other), then
    ///   the server certificate's own, then the host's, as OpenSSL and curl report them.
    @discardableResult
    public func verify(chain: [[UInt8]], host: RawSpan, unixTime: Int) throws(CertificateError) -> VerifiedChain {
        guard let first = chain.first else { throw .malformed }
        let leaf: X509Certificate
        do throws(BytesError) {
            leaf = try X509Certificate(derEncoded: first.span.bytes)
        } catch {
            throw .malformed
        }
        let time = Int64(unixTime)
        let leafProblem = problem(withServer: leaf, at: time)
        var validity: ClosedRange<Int64>?
        var path = InlineArray<8, Int>(repeating: 0), pathCount = 1 // The server's alone, if it's trusted itself.
        if !trustStore.contains(leaf) || (revocationLists != nil && !leaf.isSelfSigned) {
            var search = PathSearch(chain: chain, leaf: leaf, trustStore: trustStore, time: time, needsRoot: revocationLists != nil)
            if !search.reachesTrustedCertificate(from: leaf, count: 1, intermediates: 0) {
                switch search.failure {
                case .unableToGetLocalIssuer, .unableToGetIssuer, .selfSigned, .selfSignedInChain: throw search.failure
                default: throw leafProblem ?? search.failure
                }
            }
            validity = search.foundValidity
            (path, pathCount) = (search.path, search.pathCount)
            if let revocationLists {
                // (OpenSSL's order: a revoked certificate's dates say nothing more.)
                switch leafProblem {
                case nil, .expired, .notYetValid: break
                case let problem?: throw problem
                }
                if let problem = revocationLists.problem(in: search.foundPath, at: time) { throw problem }
            }
        }
        if let leafProblem { throw leafProblem }
        // (Each was found valid at this time, so none of these is empty.)
        guard let validity = validity ?? leaf.validity, validity.contains(time) else { throw .expired }

        // (A version 1 or 2 certificate has no extensions, so it ends here.)
        guard let names = leaf.extension(.subjectAlternativeName) else { throw .hostNameMismatch }
        let identity = try HostIdentity(host)
        guard try identity.isNamed(in: names.value) else { throw .hostNameMismatch }
        return VerifiedChain(validity: Int(validity.lowerBound)...Int(validity.upperBound), sent: chain, trustStore: trustStore, path: path, count: pathCount)
    }

    /// What's wrong with the server's certificate by itself, but for its names; nil if nothing is.
    private func problem(withServer leaf: borrowing X509Certificate, at time: Int64) -> CertificateError? {
        if leaf.hasUnknownCriticalExtension { return .unsupportedCriticalExtension }
        let wanted: X509KeyUsage = serverKeyUsage == .strict ? .digitalSignature : [.digitalSignature, .keyEncipherment, .keyAgreement]
        if let usage = leaf.keyUsage, usage.isDisjoint(with: wanted) { return .wrongPurpose }
        if !leaf.allowsServerAuthentication { return .wrongPurpose }
        return leaf.keyProblem ?? leaf.validityProblem(at: time)
    }
}

/// A chain that ``CertificateVerifier/verify(chain:host:unixTime:)`` found good: by which path, and when.
public struct VerifiedChain: Sendable {
    /// The times, the one asked about among them, at which each certificate of the path is valid, the trusted one's too: for whoever remembers that the chain was
    /// good. (``CertificateVerifier/revocationLists`` have times of their own, which aren't in it.)
    public let validity: ClosedRange<Int>
    private let sent: [[UInt8]]
    private let trustStore: TrustStore
    private let path: InlineArray<8, Int>
    /// How many certificates the path has.
    public let count: Int

    fileprivate init(validity: ClosedRange<Int>, sent: [[UInt8]], trustStore: TrustStore, path: InlineArray<8, Int>, count: Int) {
        self.validity = validity
        self.sent = sent
        self.trustStore = trustStore
        self.path = path
        self.count = count
    }

    /// The path's certificates, DER, the server's first and the trusted one, out of the store, last. (Each time they're asked for they're gathered.)
    public var certificates: [[UInt8]] {
        (0..<count).map { position in path[position] >= 0 ? sent[path[position]] : trustStore.certificate(at: ~path[position]) ?? [] }
    }
}

/// The search for a path from the server's certificate to a trusted one, depth first, and what's left of its limits.
struct PathSearch {
    private let chain: [[UInt8]]
    private let trustStore: TrustStore
    private let time: Int64
    /// How many of `chain` are looked at.
    private let sentCount: Int
    /// Each sent certificate's subject's hash, the server's own left out, and which of them have one (bit n: `chain[n]`).
    private var subjectHashes = InlineArray<32, UInt64>(repeating: 0)
    private var usable: UInt32 = 0
    /// Whether a path ends only in a self-signed certificate, not in any that's trusted.
    private let needsRoot: Bool
    /// The path so far, the server's certificate first: indices in `chain`, and those of the store's entries as their complements (`~index`).
    private(set) var path = InlineArray<8, Int>(repeating: 0)
    /// When each of those is valid.
    private var validities = InlineArray<8, ClosedRange<Int64>?>(repeating: nil)
    /// How many certificates the path found has, the trusted one included.
    private(set) var pathCount = 0
    private var signatureChecks = CertificateVerifier.maximumSignatureChecks
    private var nameComparisons = CertificateVerifier.maximumNameComparisons
    /// The first problem met on the longest path.
    private(set) var failure = CertificateError.unableToGetLocalIssuer
    private var failureCount = 0

    init(chain: [[UInt8]], leaf: borrowing X509Certificate, trustStore: TrustStore, time: Int64, needsRoot: Bool) {
        validities[0] = leaf.validity
        self.chain = chain
        self.trustStore = trustStore
        self.time = time
        self.needsRoot = needsRoot
        sentCount = min(chain.count, CertificateVerifier.maximumSentCertificates)
        for index in 1..<max(1, sentCount) {
            let certificate = chain[index]
            let der = certificate.span.bytes
            // One that isn't a certificate's start can't be an issuer; the rest are parsed when a path needs them.
            guard let subject = TrustStore.subject(in: der) else { continue }
            subjectHashes[index] = TrustStore.hash(der.extracting(subject))
            usable |= 1 << UInt32(index)
        }
    }

    /// The path found, once ``reachesTrustedCertificate(from:count:intermediates:isTrusted:)`` said there's one.
    var foundPath: CertificatePath {
        CertificatePath(certificates: (0..<pathCount).map { certificate(path[$0]) ?? [] })
    }

    /// The times at which every certificate of ``foundPath`` is valid; nil if there are none.
    var foundValidity: ClosedRange<Int64>? {
        var times = Int64.min...Int64.max
        for position in 0..<pathCount {
            guard let own = validities[position], own.overlaps(times) else { return nil }
            times = own.clamped(to: times)
        }
        return times
    }

    /// The DER of one of ``path``'s.
    private func certificate(_ index: Int) -> [UInt8]? { index >= 0 ? chain[index] : trustStore.certificate(at: ~index) }

    /// Whether a trusted certificate issued `certificate`, the path's last, itself or through certificates sent.
    ///
    /// - Parameters:
    ///   - count: How many certificates the path has.
    ///   - intermediates: How many of them a path length constraint counts: those between the server's and the next, less
    ///     the self-issued.
    ///   - isTrusted: Whether `certificate` is the store's: its issuer must be too.
    mutating func reachesTrustedCertificate(from certificate: borrowing X509Certificate, count: Int, intermediates: Int, isTrusted: Bool = false) -> Bool {
        guard count < CertificateVerifier.maximumPathLength else {
            note(.chainTooLong, count: count)
            return false
        }
        let issuerHash = TrustStore.hash(certificate.issuer.der)

        var index = 0
        while let der = trustStore.nextCertificate(subjectHash: issuerHash, from: &index) {
            guard let issuer = try? X509Certificate(derEncoded: der.span.bytes), Self.isNamedIssuer(issuer, of: certificate) else { continue }
            if let problem = problem(withIssuer: issuer, of: certificate, isTrusted: true, count: count, intermediates: intermediates) {
                note(problem, count: count)
                continue
            }
            path[count] = ~(index - 1)
            validities[count] = issuer.validity
            if !needsRoot || issuer.isSelfSigned {
                pathCount = count + 1
                return true
            }
            if reachesTrustedCertificate(from: issuer, count: count + 1, intermediates: intermediates + (issuer.isSelfIssued ? 0 : 1), isTrusted: true) {
                return true
            }
        }
        guard !isTrusted else {
            note(.unableToGetIssuer, count: count)
            return false
        }

        for index in 1..<max(1, sentCount) where usable & (1 << UInt32(index)) != 0 && subjectHashes[index] == issuerHash {
            let der = chain[index]
            guard let issuer = try? X509Certificate(derEncoded: der.span.bytes) else {
                note(.malformed, count: count)
                continue
            }
            guard Self.isNamedIssuer(issuer, of: certificate), !issuer.der.bytesEqual(certificate.der) else { continue }
            if let problem = problem(withIssuer: issuer, of: certificate, isTrusted: false, count: count, intermediates: intermediates) {
                note(problem, count: count)
                continue
            }
            path[count] = index
            validities[count] = issuer.validity
            usable &= ~(1 << UInt32(index)) // Once in a path.
            if reachesTrustedCertificate(from: issuer, count: count + 1, intermediates: intermediates + (issuer.isSelfIssued ? 0 : 1)) {
                return true
            }
            usable |= 1 << UInt32(index)
        }

        note(certificate.isSelfIssued ? (count == 1 ? .selfSigned : .selfSignedInChain) : .unableToGetLocalIssuer, count: count)
        return false
    }

    private mutating func note(_ problem: CertificateError, count: Int) {
        guard count > failureCount else { return }
        failure = problem
        failureCount = count
    }

    /// Whether `issuer` has the name `certificate` gives its issuer, and the key identifier, where both give one. (Names are
    /// the same bytes, not RFC 5280's looser comparison: issuers copy theirs.)
    private static func isNamedIssuer(_ issuer: borrowing X509Certificate, of certificate: borrowing X509Certificate) -> Bool {
        guard issuer.subject.der.bytesEqual(certificate.issuer.der) else { return false }
        guard let wanted = certificate.authorityKeyIdentifier, let identifier = issuer.subjectKeyIdentifier else { return true }
        return wanted.bytesEqual(identifier)
    }

    /// Why `issuer` can't have issued `certificate`, the path's last, for this server; nil if it did. The signature is
    /// checked last, so no limit is spent on an issuer that wouldn't do.
    private mutating func problem(
        withIssuer issuer: borrowing X509Certificate, of certificate: borrowing X509Certificate, isTrusted: Bool, count: Int, intermediates: Int
    ) -> CertificateError? {
        if issuer.hasUnknownCriticalExtension { return .unsupportedCriticalExtension }
        if let constraints = issuer.basicConstraints {
            guard constraints.isCertificateAuthority else { return .notCertificateAuthority }
            if let limit = constraints.pathLengthConstraint, intermediates > limit { return .pathLengthExceeded }
        } else {
            // Basic constraints came with version 3: a root from before them is an authority by being trusted.
            guard isTrusted, issuer.version == 1, issuer.isSelfIssued else { return .notCertificateAuthority }
        }
        if let usage = issuer.keyUsage, !usage.contains(.keyCertSign) { return .notCertificateAuthority }
        if !issuer.allowsServerAuthentication { return .wrongPurpose }
        if let problem = issuer.keyProblem ?? issuer.validityProblem(at: time) ?? certificate.signatureAlgorithmProblem { return problem }
        do throws(CertificateError) {
            try checkNames(against: issuer, count: count)
        } catch {
            return error
        }
        guard signatureChecks > 0 else { return .chainTooLong }
        signatureChecks -= 1
        return certificate.isSigned(by: issuer) ? nil : .signatureFailure
    }

    /// Checks the names of the path's `count` certificates against `issuer`'s name constraints, if it has any.
    private mutating func checkNames(against issuer: borrowing X509Certificate, count: Int) throws(CertificateError) {
        guard let item = issuer.extension(.nameConstraints) else { return }
        // (Before any signature is checked: whoever sent them needn't be anybody.)
        nameComparisons -= item.value.byteCount / 16
        guard nameComparisons >= 0 else { throw .nameConstraintViolation }
        let constraints = try NameConstraints(item.value)
        for position in 0..<count {
            guard let der = certificate(path[position]), let certificate = try? X509Certificate(derEncoded: der.span.bytes) else { throw .malformed }
            // RFC 5280, 6.1.3 (b): an authority that goes on under its own name, with another key, needn't be inside. The server's always is to be.
            guard position == 0 || !certificate.isSelfIssued else { continue }
            try constraints.check(certificate, comparisons: &nameComparisons)
        }
    }
}

// MARK: - One certificate's checks

extension X509Certificate {
    /// Whether it says its own key signed it: the names are the same, and the key identifiers too where it has both. (A certificate for
    /// an authority's next key, signed by the last one, has only the names.)
    var isSelfSigned: Bool {
        guard isSelfIssued else { return false }
        guard let signer = authorityKeyIdentifier, let own = subjectKeyIdentifier else { return true }
        return signer.bytesEqual(own)
    }
}

extension X509Certificate {
    /// Whether there's a critical extension other than those the verifier implements, and those on policies.
    ///
    /// Policies say by what rules a certificate was issued, which matters to whoever asks for some. Nobody does here, and RFC 5280's path validation then has
    /// one way left to fail by them: `requireExplicitPolicy`, which OpenSSL too looks at only when told to check policies, as curl doesn't.
    var hasUnknownCriticalExtension: Bool {
        var all = extensions
        while let item = all.next() {
            guard item.isCritical else { continue }
            switch item.identifier {
            case .basicConstraints, .keyUsage, .extendedKeyUsage, .subjectAlternativeName, .nameConstraints: continue
            case .certificatePolicies, .policyMappings, .policyConstraints, .inhibitAnyPolicy: continue
            default: return true
            }
        }
        return false
    }

    /// Whether the extended key usage, if there's one, has `serverAuth`. (`anyExtendedKeyUsage` doesn't do, nor for OpenSSL.)
    var allowsServerAuthentication: Bool {
        guard let purposes = extendedKeyUsage else { return true }
        return purposes.contains(.serverAuthentication)
    }

    /// From its first second to its last; nil if that's before the first.
    var validity: ClosedRange<Int64>? {
        let first = notBefore.secondsSince1970, last = notAfter.secondsSince1970
        return first <= last ? first...last : nil
    }

    func validityProblem(at time: Int64) -> CertificateError? {
        if time < notBefore.secondsSince1970 { return .notYetValid }
        return time > notAfter.secondsSince1970 ? .expired : nil
    }

    /// Whether the key is one to rely on: RSA of 2,048 to 8,192 bits, on P-256, P-384, or P-521, or Ed25519.
    var keyProblem: CertificateError? {
        switch publicKeyAlgorithm {
        case .rsaEncryption, .rsassaPSS:
            switch VerificationKey(certificate: self) {
            case let .rsa(key)?: return key.modulusBitCount >= 2048 ? nil : .weakKey
            case .largeRSA?: return nil
            default: break
            }
            // Of a size BytesCrypto doesn't take, or malformed.
            var outer = AlignedBytesReader(publicKey)
            guard var key = try? outer.readASN1(.sequence), let modulus = try? key.readASN1Contents(.integer) else { return .malformed }
            return modulus.byteCount < 256 ? .weakKey : modulus.byteCount > 1025 ? .unsupportedAlgorithm : .malformed
        case .ecPublicKey:
            switch namedCurve {
            case .prime256v1, .secp384r1, .secp521r1: return nil
            default: return .unsupportedAlgorithm
            }
        case .ed25519:
            return VerificationKey(certificate: self) == nil ? .malformed : nil
        default:
            return .unsupportedAlgorithm
        }
    }

    /// Whether the signature is over a hash to rely on. (``X509Certificate/isSigned(by:)`` takes SHA-1 and SHA-224 with PKCS #1.)
    var signatureAlgorithmProblem: CertificateError? {
        switch signatureAlgorithm {
        case .sha256WithRSAEncryption, .sha384WithRSAEncryption, .sha512WithRSAEncryption,
             .ecdsaWithSHA256, .ecdsaWithSHA384, .ecdsaWithSHA512, .ed25519:
            return nil
        case .rsassaPSS:
            guard let element = signatureAlgorithmParameters else { return .malformed }
            var reader = AlignedBytesReader(element)
            guard let contents = try? reader.readASN1Contents(.sequence), let parameters = try? RSA.PSSParameters(der: contents) else {
                return .unsupportedAlgorithm
            }
            switch parameters.digestAlgorithm {
            case .sha256, .sha384, .sha512: return parameters.maskDigestAlgorithm == parameters.digestAlgorithm ? nil : .unsupportedAlgorithm
            case .sha1, .sha224: return .weakHash
            }
        case .sha1WithRSAEncryption, .sha224WithRSAEncryption, .md5WithRSAEncryption, .ecdsaWithSHA1, .ecdsaWithSHA224:
            return .weakHash
        default:
            return .unsupportedAlgorithm
        }
    }

    /// The authority key identifier's `keyIdentifier`, or nil if there's none.
    var authorityKeyIdentifier: RawSpan? {
        @_lifetime(copy self) get {
            guard let item = self.extension(.authorityKeyIdentifier) else { return nil }
            var reader = AlignedBytesReader(item.value)
            guard var fields = try? reader.readASN1(.sequence) else { return nil }
            return try? fields.readASN1Contents(.contextSpecific(0, constructed: false))
        }
    }
}

extension X509Certificate {
    /// The subject key identifier, or nil if there's none (or it isn't an octet string: then it can't tell issuers apart,
    /// and the signature does).
    var subjectKeyIdentifier: RawSpan? {
        @_lifetime(copy self) get {
            guard let item = self.extension(.subjectKeyIdentifier) else { return nil }
            var reader = AlignedBytesReader(item.value)
            return try? reader.readASN1Contents(.octetString)
        }
    }
}

private extension ASN1ObjectIdentifier {
    // Signature algorithms known only to be refused by name.
    static var md5WithRSAEncryption: Self { literal("1.2.840.113549.1.1.4") }
    static var ecdsaWithSHA1: Self { literal("1.2.840.10045.4.1") }
    static var ecdsaWithSHA224: Self { literal("1.2.840.10045.4.3.1") }

    private static func literal(_ dotted: String) -> Self {
        do throws(BytesError) {
            return try Self(dotted)
        } catch {
            preconditionFailure("A malformed object identifier: \(dotted)")
        }
    }
}
