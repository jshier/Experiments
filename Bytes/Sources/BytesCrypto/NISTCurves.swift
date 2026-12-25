public import Bytes

// The public face of P-256 and P-384: keys, ECDSA signatures and verification, and ECDH, as concrete types over the
// generic cores in ECKeys.swift (each a specialization of the same code). CryptoKit has types named `P256` and
// `P384` too: qualify (`BytesCrypto.P256`) in files importing both.

/// NIST P-256 (secp256r1): ECDSA with SHA-256, and ECDH.
///
/// ```swift
/// let key = try P256.PublicKey(x963Representation: point)           // 65 bytes: 04 ‖ x ‖ y
/// let signature = try P256.Signature(derRepresentation: der)
/// guard key.isValidSignature(signature, for: message) else { … }
///
/// let privateKey = try P256.PrivateKey(pemRepresentation: pem)        // SEC 1 or PKCS #8
/// let secret = privateKey.sharedSecret(with: peerKey)                 // InlineArray<32, UInt8>: x of d·Q
/// ```
///
/// Verification, signing, and key agreement allocate nothing. Signing and key agreement are constant-time in the
/// private key (and the nonce); verification, which handles only public values, isn't.
///
/// One key type serves both ECDSA and ECDH, where CryptoKit has `P256.Signing` and `P256.KeyAgreement`: formats such as
/// Apple Encrypted Archives use one key for both, and the representations are the same. Keys and signatures convert
/// to and from CryptoKit's through their raw, X9.63, DER, or PEM forms. Signing (RFC 6979's nonces, hedged by default)
/// is public; signing with a chosen nonce and RFC 6979's nonces themselves are `package` (tests and timing checks:
/// either can give the key away). Public keys and signatures are `Equatable`; private keys aren't
/// (compare secrets in constant time, if at all).
public enum P256 {
    /// A public key: a point on the curve, checked when made.
    public struct PublicKey: Sendable, BitwiseCopyable, Equatable {
        let core: ECPublicKeyCore<P256Curve>

        init(core: ECPublicKeyCore<P256Curve>) {
            self.core = core
        }

        /// A key from X9.63's uncompressed form, 04 ‖ x ‖ y (65 bytes).
        ///
        /// - Parameter x963Representation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, a coordinate of p or more, or a
        ///   point not on the curve.
        public init(x963Representation: RawSpan) throws(BytesError) {
            guard x963Representation.byteCount == 65 else { throw .invalidValue }
            core = try ECPublicKeyCore(point: AffinePoint(x963: x963Representation))
        }

        /// A key from the compressed form, 02 or 03 (y's parity) ‖ x (33 bytes).
        ///
        /// - Parameter compressedRepresentation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, or an x with no point.
        public init(compressedRepresentation: RawSpan) throws(BytesError) {
            guard compressedRepresentation.byteCount == 33 else { throw .invalidValue }
            core = try ECPublicKeyCore(point: AffinePoint(x963: compressedRepresentation))
        }

        /// A key from a DER SubjectPublicKeyInfo naming P-256 (either point form).
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm or curve, or an invalid point.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            core = try ECPublicKeyCore(subjectPublicKeyInfo: derRepresentation)
        }

        /// A key from PEM: a "PUBLIC KEY" block (SubjectPublicKeyInfo).
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            core = try ECPublicKeyCore(pem: pemRepresentation)
        }

        /// 04 ‖ x ‖ y: 65 bytes.
        public var x963Representation: [UInt8] { core.x963 }

        /// ``x963Representation`` without allocating.
        public var x963Bytes: InlineArray<65, UInt8> { inlineBytes { core.point.writeX963(to: &$0) } }

        /// 02 or 03 ‖ x: 33 bytes.
        package var compressedRepresentation: [UInt8] { core.compressed }

        /// `compressedRepresentation` without allocating.
        package var compressedBytes: InlineArray<33, UInt8> { inlineBytes { core.point.writeCompressed(to: &$0) } }

        /// SubjectPublicKeyInfo DER, the point uncompressed: what ``init(derRepresentation:)`` reads.
        public var derRepresentation: [UInt8] { core.subjectPublicKeyInfo }

        /// A "PUBLIC KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = core.subjectPublicKeyInfo
            return PEM.encode(der.span.bytes, label: "PUBLIC KEY")
        }

        /// Whether two keys are the same point.
        public static func ==(a: Self, b: Self) -> Bool { a.core.isEqual(to: b.core) }

        /// Whether `signature` is this key's ECDSA signature of `message`, hashed with SHA-256.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - message: The signed message.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, for message: RawSpan) -> Bool {
            core.isValid(signature.core, message: message)
        }

        /// Whether `signature` is this key's ECDSA signature of a message with digest `digest` (of any hash: its
        /// leftmost 256 bits are used, as SEC 1 specifies).
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - digest: The message's digest.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, digest: RawSpan) -> Bool {
            core.isValid(signature.core, digest: digest)
        }
    }

    /// An ECDSA signature (r, s), both in [1, n − 1].
    public struct Signature: Sendable, Equatable {
        let core: ECSignatureCore<P256Curve>

        init(core: ECSignatureCore<P256Curve>) {
            self.core = core
        }

        /// A signature from DER: an ECDSA-Sig-Value, SEQUENCE { INTEGER r, INTEGER s }, strictly encoded.
        ///
        /// - Parameters:
        ///   - derRepresentation: The DER.
        ///   - allowingZeroPadding: Whether zero bytes may follow the sequence: signatures stored in fixed-size
        ///     fields (Apple Encrypted Archives') are padded so. Anything else after it is rejected either way.
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, or r or s out of range.
        public init(derRepresentation: RawSpan, allowingZeroPadding: Bool = false) throws(BytesError) {
            core = try ECSignatureCore(der: derRepresentation, allowingZeroPadding: allowingZeroPadding)
        }

        /// A signature from r ‖ s, 32 bytes each (IEEE P1363, CryptoKit's `rawRepresentation`).
        ///
        /// - Parameter rawRepresentation: 64 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or r or s out of range.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            core = try ECSignatureCore(raw: rawRepresentation)
        }

        /// r ‖ s: 64 bytes.
        public var rawRepresentation: [UInt8] { core.raw }

        /// ``rawRepresentation`` without allocating.
        public var rawBytes: InlineArray<64, UInt8> { inlineBytes { core.writeRaw(to: &$0) } }

        /// The ECDSA-Sig-Value DER: what ``init(derRepresentation:allowingZeroPadding:)`` reads.
        public var derRepresentation: [UInt8] { core.der }

        /// Whether two signatures have the same r and s.
        public static func ==(a: Self, b: Self) -> Bool { a.core.isEqual(to: b.core) }
    }

    /// A private key d in [1, n − 1], with its public key dG.
    public struct PrivateKey: Sendable, BitwiseCopyable {
        let core: ECPrivateKeyCore<P256Curve>

        init(core: ECPrivateKeyCore<P256Curve>) { self.core = core }

        /// A random key, the stack left as it is: for a caller that clears it.
        static var randomCore: ECPrivateKeyCore<P256Curve> {
            var generator = SystemRandomNumberGenerator()
            return ECPrivateKeyCore(using: &generator)
        }

        /// Clears d (and the public key with it) with a store the optimizer keeps: once the key is of no use any more. It can't be used afterwards; copies
        /// of it aren't reached, so don't make any. (The key is in the value itself, so that one made for a handshake allocates nothing. What an operation
        /// with it leaves on the stack is cleared by the operation.)
        public mutating func wipe() { secureZero(&self) }

        /// A random key from the system's secure generator.
        public init() {
            self.init(core: erasingDeadStack { Self.randomCore })
        }

        /// A key from d, big-endian, 32 bytes (CryptoKit's `rawRepresentation`).
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or d of 0 or n or more.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(scalar: rawRepresentation) }
        }

        /// A key from X9.63's private form: 04 ‖ x ‖ y ‖ d (97 bytes), the point d's public key.
        ///
        /// - Parameter x963Representation: 97 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, d out of range, or a point that isn't dG.
        public init(x963Representation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(x963: x963Representation) }
        }

        /// A key from DER: SEC 1's ECPrivateKey (`openssl ecparam -genkey`) or PKCS #8's PrivateKeyInfo. An
        /// embedded public key must be d's, and a named curve P-256.
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another curve, d out of range, or a mismatched public key.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(der: derRepresentation) }
        }

        /// A key from PEM: an "EC PRIVATE KEY" block (SEC 1; an "EC PARAMETERS" block before it is skipped) or a
        /// "PRIVATE KEY" block (PKCS #8).
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(pem: pemRepresentation) }
        }

        /// The public key, dG.
        public var publicKey: PublicKey { PublicKey(core: core.publicKey) }

        /// SEC 1's ECPrivateKey DER, with the named curve and public key (as `openssl ecparam -genkey` writes it):
        /// what ``init(derRepresentation:)`` reads. The caller's to clear.
        public var derRepresentation: [UInt8] { erasingDeadStack { core.sec1 } }

        /// An "EC PRIVATE KEY" PEM block of ``derRepresentation``. A `String`: nothing can clear it.
        public var pemRepresentation: String { erasingDeadStack { core.pem } }

        /// d, big-endian: 32 bytes: the caller's to clear (``secureZero(_:)-([UInt8])``).
        public var rawRepresentation: [UInt8] { core.raw }

        /// Calls `body` with ``rawRepresentation``'s bytes in a buffer cleared afterwards: d without a copy in an array
        /// that outlives its use. Keep it in ``SecretBytes`` to hold it for long.
        ///
        /// - Parameter body: What reads d (32 bytes); the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            try core.withRaw(body)
        }

        /// ECDH (SEC 1, 3.3.1): the x coordinate of d·Q, Q being `publicKey`. Constant-time in d. Allocates
        /// nothing.
        ///
        /// - Parameter publicKey: The other party's key (validated when it was made).
        /// - Returns: The shared secret: 32 bytes, big-endian, the caller's to clear. Derive keys from it (HKDF); don't use it as one.
        public func sharedSecret(with publicKey: PublicKey) -> InlineArray<32, UInt8> {
            erasingDeadStack { product(with: publicKey) }
        }

        /// ``sharedSecret(with:)``, the stack left as it is: for a caller that clears it.
        func product(with publicKey: PublicKey) -> InlineArray<32, UInt8> {
            var secret = InlineArray<32, UInt8>(repeating: 0)
            var span = secret.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            core.sharedSecret(with: publicKey.core, into: &bytes)
            return secret
        }

        /// ECDSA signature of `message`, hashed with SHA-256, with a hedged nonce: RFC 6979's (from the key and the
        /// message) with 32 random bytes mixed in, so a failing random generator can't reveal the key, and two
        /// signatures of one message differ. Constant-time in the key and nonce. Allocates nothing.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature.
        public func signature(for message: RawSpan) -> Signature {
            let random = ECPrivateKeyCore<P256Curve>.freshAdditionalData
            return erasingDeadStack { Signature(core: core.signature(message: message, additionalData: random.span.bytes)) }
        }

        /// ECDSA signature of `message`, hashed with SHA-256, with RFC 6979's nonce and `additionalData` mixed in
        /// (RFC 6979, 3.6): deterministic; empty additional data gives RFC 6979's own signatures.
        ///
        /// - Parameters:
        ///   - message: The message.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature(for message: RawSpan, additionalData: RawSpan) -> Signature {
            erasingDeadStack { Signature(core: core.signature(message: message, additionalData: additionalData)) }
        }

        /// ECDSA signature of a digest made with hash `H` (its leftmost 256 bits signed), the nonce RFC 6979's over
        /// `H` with `additionalData` mixed in.
        ///
        /// - Parameters:
        ///   - digest: The message's digest.
        ///   - hash: The hash that made it (the nonce's HMAC uses it).
        ///   - additionalData: Bytes mixed into the nonce (none for RFC 6979's signatures).
        /// - Returns: The signature.
        public func signature<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan = RawSpan()) -> Signature {
            erasingDeadStack { signed(digest: digest, hashedWith: hash, additionalData: additionalData) }
        }

        private func signed<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan) -> Signature {
            // This body is generic (a caller in another module can't specialize it), so the nonce's HMAC over `H` ran
            // unspecialized (+16.5 K instructions, 8%, a signature): this library's hashes go to concrete calls.
            if let signed = core.signature(digest: digest, knownHash: hash, additionalData: additionalData) {
                return Signature(core: signed)
            }
            // Another hash: the curve arithmetic called from here, where the curve is concrete, so it's specialized
            // however `H` is.
            let e = ECPublicKeyCore<P256Curve>.digestScalar(digest)
            var nonces = core.nonces(e: e, hash: hash, additionalData: additionalData)
            defer { nonces.wipe() }
            return Signature(core: core.signature(e: e) { nonces.next() })
        }

        /// ECDSA signature of a digest with a given nonce k (32 bytes, big-endian): for known-answer tests and timing
        /// checks only. A nonce used twice, or one that can be guessed, reveals the key.
        ///
        /// - Throws: `BytesError.invalidValue` for a nonce of another length, 0, or n or more.
        package func signature(digest: RawSpan, nonce: RawSpan) throws(BytesError) -> Signature {
            try Signature(core: core.signature(digest: digest, nonce: nonce))
        }

        /// For tests: whether PSTATE.DIT is set while signing runs, read as the signing loop takes its nonce (inside
        /// the scope `signature(e:nonces:)` opens), for a SHA-256 digest.
        package func ditIsSetWhileSigning(digest: RawSpan) -> Bool {
            let e = ECPublicKeyCore<P256Curve>.digestScalar(digest)
            var nonces = core.nonces(e: e, hash: SHA256.self, additionalData: RawSpan())
            defer { nonces.wipe() }
            var observed = false
            _ = core.signature(e: e) {
                observed = DataIndependentTiming.isSet
                return nonces.next()
            }
            return observed
        }

        /// The first `count` nonces RFC 6979 gives for this key and a digest made with `H` (32 bytes each,
        /// big-endian): for tests of the retry path only. Each is a secret, as the key is (with one, any signature made
        /// without additional data gives the key away), so neither hook is public.
        package func deterministicNonces<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, count: Int) -> [[UInt8]] {
            core.nonceSequence(digest: digest, hash: hash, count: count)
        }
    }
}

/// NIST P-384 (secp384r1): ECDSA with SHA-384 (the curve of Apple's root certificates), and ECDH. The same API as
/// ``P256``, with 48-byte coordinates and scalars.
public enum P384 {
    /// A public key: a point on the curve, checked when made.
    public struct PublicKey: Sendable, BitwiseCopyable, Equatable {
        let core: ECPublicKeyCore<P384Curve>

        init(core: ECPublicKeyCore<P384Curve>) {
            self.core = core
        }

        /// A key from X9.63's uncompressed form, 04 ‖ x ‖ y (97 bytes).
        ///
        /// - Parameter x963Representation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, or a point not on the curve.
        public init(x963Representation: RawSpan) throws(BytesError) {
            guard x963Representation.byteCount == 97 else { throw .invalidValue }
            core = try ECPublicKeyCore(point: AffinePoint(x963: x963Representation))
        }

        /// A key from the compressed form, 02 or 03 ‖ x (49 bytes).
        ///
        /// - Parameter compressedRepresentation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, or an x with no point.
        public init(compressedRepresentation: RawSpan) throws(BytesError) {
            guard compressedRepresentation.byteCount == 49 else { throw .invalidValue }
            core = try ECPublicKeyCore(point: AffinePoint(x963: compressedRepresentation))
        }

        /// A key from a DER SubjectPublicKeyInfo naming P-384 (either point form): a certificate's key.
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm or curve, or an invalid point.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            core = try ECPublicKeyCore(subjectPublicKeyInfo: derRepresentation)
        }

        /// A key from PEM: a "PUBLIC KEY" block.
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            core = try ECPublicKeyCore(pem: pemRepresentation)
        }

        /// 04 ‖ x ‖ y: 97 bytes.
        public var x963Representation: [UInt8] { core.x963 }

        /// ``x963Representation`` without allocating.
        public var x963Bytes: InlineArray<97, UInt8> { inlineBytes { core.point.writeX963(to: &$0) } }

        /// 02 or 03 ‖ x: 49 bytes.
        package var compressedRepresentation: [UInt8] { core.compressed }

        /// `compressedRepresentation` without allocating.
        package var compressedBytes: InlineArray<49, UInt8> { inlineBytes { core.point.writeCompressed(to: &$0) } }

        /// SubjectPublicKeyInfo DER, the point uncompressed: what ``init(derRepresentation:)`` reads.
        public var derRepresentation: [UInt8] { core.subjectPublicKeyInfo }

        /// A "PUBLIC KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = core.subjectPublicKeyInfo
            return PEM.encode(der.span.bytes, label: "PUBLIC KEY")
        }

        /// Whether two keys are the same point.
        public static func ==(a: Self, b: Self) -> Bool { a.core.isEqual(to: b.core) }

        /// Whether `signature` is this key's ECDSA signature of `message`, hashed with SHA-384.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - message: The signed message (a certificate's TBSCertificate).
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, for message: RawSpan) -> Bool {
            core.isValid(signature.core, message: message)
        }

        /// Whether `signature` is this key's ECDSA signature of a message with digest `digest` (of any hash: its
        /// leftmost 384 bits are used; a certificate signed with ecdsa-with-SHA256 passes a SHA-256 digest).
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - digest: The message's digest.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, digest: RawSpan) -> Bool {
            core.isValid(signature.core, digest: digest)
        }
    }

    /// An ECDSA signature (r, s), both in [1, n − 1].
    public struct Signature: Sendable, Equatable {
        let core: ECSignatureCore<P384Curve>

        init(core: ECSignatureCore<P384Curve>) {
            self.core = core
        }

        /// A signature from DER: an ECDSA-Sig-Value, strictly encoded (a certificate's signatureValue contents).
        ///
        /// - Parameters:
        ///   - derRepresentation: The DER.
        ///   - allowingZeroPadding: Whether zero bytes may follow the sequence.
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, or r or s out of range.
        public init(derRepresentation: RawSpan, allowingZeroPadding: Bool = false) throws(BytesError) {
            core = try ECSignatureCore(der: derRepresentation, allowingZeroPadding: allowingZeroPadding)
        }

        /// A signature from r ‖ s, 48 bytes each.
        ///
        /// - Parameter rawRepresentation: 96 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or r or s out of range.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            core = try ECSignatureCore(raw: rawRepresentation)
        }

        /// r ‖ s: 96 bytes.
        public var rawRepresentation: [UInt8] { core.raw }

        /// ``rawRepresentation`` without allocating.
        public var rawBytes: InlineArray<96, UInt8> { inlineBytes { core.writeRaw(to: &$0) } }

        /// The ECDSA-Sig-Value DER: what ``init(derRepresentation:allowingZeroPadding:)`` reads.
        public var derRepresentation: [UInt8] { core.der }

        /// Whether two signatures have the same r and s.
        public static func ==(a: Self, b: Self) -> Bool { a.core.isEqual(to: b.core) }
    }

    /// A private key d in [1, n − 1], with its public key dG.
    public struct PrivateKey: Sendable, BitwiseCopyable {
        let core: ECPrivateKeyCore<P384Curve>

        init(core: ECPrivateKeyCore<P384Curve>) { self.core = core }

        /// A random key, the stack left as it is: for a caller that clears it.
        static var randomCore: ECPrivateKeyCore<P384Curve> {
            var generator = SystemRandomNumberGenerator()
            return ECPrivateKeyCore(using: &generator)
        }

        /// Clears d (and the public key with it) with a store the optimizer keeps: once the key is of no use any more. It can't be used afterwards; copies
        /// of it aren't reached, so don't make any. (The key is in the value itself, so that one made for a handshake allocates nothing. What an operation
        /// with it leaves on the stack is cleared by the operation.)
        public mutating func wipe() { secureZero(&self) }

        /// A random key from the system's secure generator.
        public init() {
            self.init(core: erasingDeadStack { Self.randomCore })
        }

        /// A key from d, big-endian, 48 bytes.
        ///
        /// - Parameter rawRepresentation: 48 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or d of 0 or n or more.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(scalar: rawRepresentation) }
        }

        /// A key from X9.63's private form: 04 ‖ x ‖ y ‖ d (145 bytes).
        ///
        /// - Parameter x963Representation: 145 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, d out of range, or a point that isn't dG.
        public init(x963Representation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(x963: x963Representation) }
        }

        /// A key from DER: SEC 1's ECPrivateKey or PKCS #8's PrivateKeyInfo.
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another curve, d out of range, or a mismatched public key.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(der: derRepresentation) }
        }

        /// A key from PEM: an "EC PRIVATE KEY" or a "PRIVATE KEY" block.
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            core = try erasingDeadStack { () throws(BytesError) in try ECPrivateKeyCore(pem: pemRepresentation) }
        }

        /// The public key, dG.
        public var publicKey: PublicKey { PublicKey(core: core.publicKey) }

        /// SEC 1's ECPrivateKey DER, with the named curve and public key (as `openssl ecparam -genkey` writes it):
        /// what ``init(derRepresentation:)`` reads. The caller's to clear.
        public var derRepresentation: [UInt8] { erasingDeadStack { core.sec1 } }

        /// An "EC PRIVATE KEY" PEM block of ``derRepresentation``. A `String`: nothing can clear it.
        public var pemRepresentation: String { erasingDeadStack { core.pem } }

        /// d, big-endian: 48 bytes: the caller's to clear (``secureZero(_:)-([UInt8])``).
        public var rawRepresentation: [UInt8] { core.raw }

        /// Calls `body` with ``rawRepresentation``'s bytes in a buffer cleared afterwards. Keep it in ``SecretBytes``
        /// to hold it for long.
        ///
        /// - Parameter body: What reads d (48 bytes); the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            try core.withRaw(body)
        }

        /// ECDH: the x coordinate of d·Q. Constant-time in d. Allocates nothing.
        ///
        /// - Parameter publicKey: The other party's key.
        /// - Returns: The shared secret: 48 bytes, big-endian, the caller's to clear.
        public func sharedSecret(with publicKey: PublicKey) -> InlineArray<48, UInt8> {
            erasingDeadStack { product(with: publicKey) }
        }

        /// ``sharedSecret(with:)``, the stack left as it is: for a caller that clears it.
        func product(with publicKey: PublicKey) -> InlineArray<48, UInt8> {
            var secret = InlineArray<48, UInt8>(repeating: 0)
            var span = secret.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            core.sharedSecret(with: publicKey.core, into: &bytes)
            return secret
        }

        /// ECDSA signature of `message`, hashed with SHA-384, with a hedged nonce (RFC 6979's with 32 random bytes
        /// mixed in). Constant-time in the key and nonce. Allocates nothing.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature.
        public func signature(for message: RawSpan) -> Signature {
            let random = ECPrivateKeyCore<P384Curve>.freshAdditionalData
            return erasingDeadStack { Signature(core: core.signature(message: message, additionalData: random.span.bytes)) }
        }

        /// ECDSA signature of `message`, hashed with SHA-384, with RFC 6979's nonce and `additionalData` mixed in.
        ///
        /// - Parameters:
        ///   - message: The message.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature(for message: RawSpan, additionalData: RawSpan) -> Signature {
            erasingDeadStack { Signature(core: core.signature(message: message, additionalData: additionalData)) }
        }

        /// ECDSA signature of a digest made with hash `H` (its leftmost 384 bits signed), the nonce RFC 6979's over
        /// `H` with `additionalData` mixed in.
        ///
        /// - Parameters:
        ///   - digest: The message's digest.
        ///   - hash: The hash that made it.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan = RawSpan()) -> Signature {
            erasingDeadStack { signed(digest: digest, hashedWith: hash, additionalData: additionalData) }
        }

        private func signed<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan) -> Signature {
            // As P256's: this library's hashes as concrete calls, others with the curve arithmetic called where the curve
            // is concrete.
            if let signed = core.signature(digest: digest, knownHash: hash, additionalData: additionalData) {
                return Signature(core: signed)
            }
            let e = ECPublicKeyCore<P384Curve>.digestScalar(digest)
            var nonces = core.nonces(e: e, hash: hash, additionalData: additionalData)
            defer { nonces.wipe() }
            return Signature(core: core.signature(e: e) { nonces.next() })
        }

        /// ECDSA signature of a digest with a given nonce k (48 bytes, big-endian): for known-answer tests and timing
        /// checks only. A nonce used twice, or one that can be guessed, reveals the key.
        ///
        /// - Throws: `BytesError.invalidValue` for a nonce of another length, 0, or n or more.
        package func signature(digest: RawSpan, nonce: RawSpan) throws(BytesError) -> Signature {
            try Signature(core: core.signature(digest: digest, nonce: nonce))
        }
    }
}
