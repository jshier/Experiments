public import Bytes

// RSA public keys and PKCS #1 v1.5 signature verification (RFC 8017, 8.2.2 and 9.2), in Swift: what Apple's `.xip`
// archives and older certificate chains (Apple Root CA, the Software Update CA) are signed with. RSASSA-PSS, which shares
// the arithmetic, is in RSAPSS.swift.
//
// Verification computes s^e mod n with Montgomery multiplication on 64-bit limbs, by product scanning (a column of
// a·b + q·n at a time, in an accumulator of three limbs), with a dedicated squaring, specialized for 16, 24, 32, 48, and
// 64 limbs (1024 to 4096 bits; other sizes run in the next one up, their top limbs zero). Everything lives in fixed-size
// `InlineArray`s on the stack: nothing allocates. Then the encoding EMSA-PKCS1-v1_5 would produce for the digest is
// built and compared with the result: the decrypted block isn't parsed, so no BER variant, missing NULL, or trailing
// garbage can be accepted. (Versions and measurements: Benchmarks/RESULTS-rsa.md.)
//
// Variable time: verification handles only public values (the key, the signature, the digest), so the arithmetic
// branches on them freely (the exponent's bits, the final subtractions, comparisons). Don't use this code with
// secrets.

/// RSA: public keys and PKCS #1 v1.5 signature verification.
///
/// ```swift
/// let key = try RSA.PublicKey(derRepresentation: der)            // SubjectPublicKeyInfo or PKCS #1 RSAPublicKey
/// guard key.isValidSignature(signature, for: message, digestAlgorithm: .sha256) else { … }
/// // A precomputed digest, as Apple's archives sign their table of contents' SHA-1:
/// guard key.isValidSignature(signature, digest: checksum, digestAlgorithm: .sha1) else { … }
/// ```
///
/// Moduli of 1024 to 4096 bits, and public exponents that are odd, at least 3, and fit 64 bits (65537 nearly always).
/// 1024-bit keys and SHA-1 are accepted for verifying old signatures, but are weak: 1024-bit moduli are within reach
/// of factoring, and SHA-1 collisions are practical. Verification allocates nothing and isn't constant-time (it
/// handles only public values). RSASSA-PSS verification is ``RSA/PublicKey/isValidPSSSignature(_:digest:parameters:)``
/// (certificates signed with it verify through ``X509Certificate/isSigned(by:)``, as RSA PKCS #1 v1.5 ones do); signing
/// and encryption aren't implemented.
public enum RSA {
    /// The hash a PKCS #1 v1.5 signature's digest was made with: the DigestInfo the signature encodes.
    public enum DigestAlgorithm: Sendable, Hashable, CaseIterable {
        /// SHA-1 (20 bytes). Weak: accept it only for existing signatures.
        case sha1
        /// SHA-224 (28 bytes).
        case sha224
        /// SHA-256 (32 bytes).
        case sha256
        /// SHA-384 (48 bytes).
        case sha384
        /// SHA-512 (64 bytes).
        case sha512

        /// The digest's size in bytes.
        public var digestByteCount: Int {
            switch self {
            case .sha1: 20
            case .sha224: 28
            case .sha256: 32
            case .sha384: 48
            case .sha512: 64
            }
        }

        /// The algorithm of an X.509 signature algorithm identifier (`sha1WithRSAEncryption`, `sha224WithRSAEncryption`,
        /// `sha256WithRSAEncryption`, `sha384WithRSAEncryption`, `sha512WithRSAEncryption`), or nil for any other.
        ///
        /// - Parameter signatureAlgorithm: The identifier, such as ``X509Certificate/signatureAlgorithm``.
        public init?(signatureAlgorithm: ASN1ObjectIdentifier) {
            switch signatureAlgorithm {
            case .sha1WithRSAEncryption: self = .sha1
            case .sha224WithRSAEncryption: self = .sha224
            case .sha256WithRSAEncryption: self = .sha256
            case .sha384WithRSAEncryption: self = .sha384
            case .sha512WithRSAEncryption: self = .sha512
            default: return nil
            }
        }

        /// The hash of a hash algorithm identifier (`id-sha1`, `id-sha224`, `id-sha256`, `id-sha384`, `id-sha512`), as
        /// RSASSA-PSS parameters name them; nil for any other.
        package init?(hashIdentifier: ASN1ObjectIdentifier) {
            switch hashIdentifier {
            case .sha1: self = .sha1
            case .sha224: self = .sha224
            case .sha256: self = .sha256
            case .sha384: self = .sha384
            case .sha512: self = .sha512
            default: return nil
            }
        }

        /// Hashes `message` into the start of `digest`.
        @inline(__always)
        package func hash(_ message: RawSpan, into digest: inout InlineArray<64, UInt8>) {
            var span = digest.mutableSpan
            var output = MutableRawSpan(mutating: &span)
            switch self {
            case .sha1:
                var hash = SHA1()
                hash.update(message)
                hash.finalize(into: &output)
            case .sha224:
                var hash = SHA224()
                hash.update(message)
                hash.finalize(into: &output)
            case .sha256:
                var hash = SHA256()
                hash.update(message)
                hash.finalize(into: &output)
            case .sha384:
                var hash = SHA384()
                hash.update(message)
                hash.finalize(into: &output)
            case .sha512:
                var hash = SHA512()
                hash.update(message)
                hash.finalize(into: &output)
            }
        }

        /// The DER of DigestInfo up to the digest (RFC 8017, 9.2, note 1): SEQUENCE { SEQUENCE { the hash's OID,
        /// NULL }, OCTET STRING header }, in `prefix`'s first `count` bytes.
        @inline(__always)
        var digestInfoPrefix: (prefix: InlineArray<19, UInt8>, count: Int) {
            switch self {
            case .sha1:
                ([0x30, 0x21, 0x30, 0x09, 0x06, 0x05, 0x2B, 0x0E, 0x03, 0x02, 0x1A, 0x05, 0x00, 0x04, 0x14, 0, 0, 0, 0], 15)
            case .sha224:
                ([0x30, 0x2D, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x04, 0x05, 0x00, 0x04, 0x1C], 19)
            case .sha256:
                ([0x30, 0x31, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20], 19)
            case .sha384:
                ([0x30, 0x41, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30], 19)
            case .sha512:
                ([0x30, 0x51, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40], 19)
            }
        }
    }

    /// An RSA public key (n, e): a modulus of 1024 to 4096 bits and an odd exponent from 3 to 2⁶⁴ − 1.
    ///
    /// Making a key precomputes only −n⁻¹ mod 2⁶⁴. Verification takes the signature into Montgomery form by long
    /// division (`RSAModulus.toMontgomery`), so no key holds R² mod n: computing it when a key was made cost about a
    /// third of a verification (BoringSSL computes it at a key's first verification and caches it).
    public struct PublicKey: Sendable, Equatable {
        /// The smallest modulus accepted, in bits.
        public static var minimumModulusBitCount: Int { 1024 }
        /// The largest modulus accepted, in bits.
        public static var maximumModulusBitCount: Int { 4096 }

        /// n, least significant limb first; limbs from `limbCount` on are 0.
        let modulus: InlineArray<64, UInt64>
        /// −n⁻¹ mod 2⁶⁴.
        let negativeInverse: UInt64
        /// The limbs the arithmetic runs on: 16, 24, 32, 48, or 64.
        package let limbCount: Int
        /// e.
        public let publicExponent: UInt64
        /// The modulus' size in bits (its highest set bit's position plus one): 2048 for a 2048-bit key.
        public let modulusBitCount: Int
        /// Whether the key came as `id-RSASSA-PSS` (RFC 4055, 1.2): then it verifies RSASSA-PSS signatures only.
        package internal(set) var isPSSOnly = false
        /// The RSASSA-PSS parameters an `id-RSASSA-PSS` key carried: then it verifies with those only.
        package internal(set) var pssParameters: PSSParameters?

        /// The size of a signature (and of the modulus) in bytes.
        public var modulusByteCount: Int { (modulusBitCount &+ 7) &>> 3 }

        /// The raw public operation s^e mod n, big-endian in ``modulusByteCount`` bytes, for s of that many bytes
        /// and below n (else nil): what the tests check the arithmetic with.
        package func publicOperation(_ signature: RawSpan) -> [UInt8]? {
            guard signature.byteCount == modulusByteCount else { return nil }
            var output = InlineArray<512, UInt8>(repeating: 0)
            let raised = switch limbCount {
            case 16: RSAModulus<16>.raised(signature, self, into: &output)
            case 24: RSAModulus<24>.raised(signature, self, into: &output)
            case 32: RSAModulus<32>.raised(signature, self, into: &output)
            case 48: RSAModulus<48>.raised(signature, self, into: &output)
            default: RSAModulus<64>.raised(signature, self, into: &output)
            }
            guard raised else { return nil }
            return (0..<modulusByteCount).map { output[$0] }
        }

        /// A key from its modulus and exponent, big-endian magnitudes (leading zeros allowed).
        ///
        /// - Parameters:
        ///   - modulus: n: odd, 1024 to 4096 bits.
        ///   - publicExponent: e: odd, at least 3, at most 2⁶⁴ − 1.
        /// - Throws: ``BytesError/invalidValue`` for a modulus or exponent outside those ranges.
        public init(modulus: RawSpan, publicExponent: RawSpan) throws(BytesError) {
            var start = 0
            while start < modulus.byteCount, modulus.byteOffsetLoad(start) == 0 {
                start &+= 1
            }
            let n = modulus.extracting(droppingFirst: start)
            start = 0
            while start < publicExponent.byteCount, publicExponent.byteOffsetLoad(start) == 0 {
                start &+= 1
            }
            let e = publicExponent.extracting(droppingFirst: start)

            guard e.byteCount >= 1, e.byteCount <= 8 else { throw .invalidValue }
            var exponent: UInt64 = 0
            for index in 0..<e.byteCount {
                exponent = exponent &<< 8 | UInt64(e.byteOffsetLoad(index))
            }
            guard exponent >= 3, exponent & 1 == 1, n.byteCount >= 1 else { throw .invalidValue }
            let bits = n.byteCount &* 8 &- n.byteOffsetLoad(0).leadingZeroBitCount
            guard bits >= Self.minimumModulusBitCount, bits <= Self.maximumModulusBitCount,
                  n.byteOffsetLoad(n.byteCount &- 1) & 1 == 1 else { throw .invalidValue }

            let words: InlineArray<64, UInt64> = RSALimbs.read(bigEndian: n)
            let limbs = RSALimbs.arithmeticLimbCount(forBits: bits)
            self.modulus = words
            negativeInverse = RSALimbs.negativeInverse(words[0])
            limbCount = limbs
            self.publicExponent = exponent
            modulusBitCount = bits
        }

        /// A key from DER: a SubjectPublicKeyInfo naming `rsaEncryption` (with its `NULL` parameters, as RFC 3279
        /// requires), or a PKCS #1 RSAPublicKey, SEQUENCE { INTEGER n, INTEGER e }.
        ///
        /// - Parameter derRepresentation: The DER, and nothing after it.
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, another algorithm, or what
        ///   ``init(modulus:publicExponent:)`` throws.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            self = try parseDER(derRepresentation, .sequence) { sequence throws(BytesError) in
                if sequence.nextASN1Tag == .integer { return try Self(integers: &sequence) }
                var parameters: PSSParameters?
                let isPSS = try sequence.readASN1(.sequence) { algorithm throws(BytesError) in
                    let identifier = try algorithm.readASN1Contents(.objectIdentifier)
                    if ASN1ObjectIdentifier.rsassaPSS.matches(identifier) {
                        // RFC 4055, 3.1: parameters absent (any PSS parameters), or RSASSA-PSS-params (only those).
                        if !algorithm.isAtEnd { parameters = try PSSParameters(der: algorithm.readASN1Contents(.sequence)) }
                        return true
                    }
                    guard ASN1ObjectIdentifier.rsaEncryption.matches(identifier),
                          try algorithm.readASN1Contents(.null).byteCount == 0 else { throw .invalidValue }
                    return false
                }
                var key = try parseDER(sequence.readASN1BitString(), .sequence) { values throws(BytesError) in
                    try Self(integers: &values)
                }
                key.isPSSOnly = isPSS
                key.pssParameters = parameters
                return key
            }
        }

        /// A key from the contents of an RSAPublicKey: INTEGER n, INTEGER e.
        init(integers values: inout AlignedBytesReader) throws(BytesError) {
            let n = try values.readASN1UnsignedInteger()
            let e = try values.readASN1UnsignedInteger()
            try self.init(modulus: n, publicExponent: e)
        }

        /// A key from PEM: a "PUBLIC KEY" block (SubjectPublicKeyInfo, as `openssl rsa -pubout` writes) or an "RSA
        /// PUBLIC KEY" block (PKCS #1).
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError/insufficientData`` if there's neither block, and what ``PEM`` and
        ///   ``init(derRepresentation:)`` throw.
        public init(pemRepresentation: String) throws(BytesError) {
            // Bound to a local first: `.span` of a throwing call's result crashes the LLVM verifier at -Onone
            // (~/Scratch/swift-bugs/28).
            if let der = try PEM.decodeAll(pemRepresentation, label: "PUBLIC KEY").first {
                try self.init(derRepresentation: der.span.bytes)
            } else {
                let der = try PEM.decode(pemRepresentation, label: "RSA PUBLIC KEY")
                try self.init(derRepresentation: der.span.bytes)
            }
        }

        /// The key of a certificate whose ``X509Certificate/publicKeyAlgorithm`` is `rsaEncryption`.
        ///
        /// - Parameter certificate: The certificate.
        /// - Throws: ``BytesError/invalidValue`` for another kind of key, and what ``init(derRepresentation:)``
        ///   throws.
        public init(certificate: borrowing X509Certificate) throws(BytesError) {
            let algorithm = certificate.publicKeyAlgorithm
            guard algorithm == .rsaEncryption || algorithm == .rsassaPSS else { throw .invalidValue }
            try self.init(derRepresentation: certificate.subjectPublicKeyInfo)
        }

        /// n, big-endian, ``modulusByteCount`` bytes.
        public var modulusBytes: [UInt8] {
            var bytes = [UInt8](repeating: 0, count: modulusByteCount)
            for index in 0..<bytes.count {
                let fromEnd = bytes.count &- 1 &- index
                bytes[index] = UInt8(truncatingIfNeeded: modulus[fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
            }
            return bytes
        }

        /// PKCS #1's RSAPublicKey DER: SEQUENCE { INTEGER n, INTEGER e }.
        public var pkcs1DERRepresentation: [UInt8] {
            let n = modulusBytes
            var e = InlineArray<8, UInt8>(repeating: 0)
            for index in 0..<8 {
                e[index] = UInt8(truncatingIfNeeded: publicExponent &>> UInt64(56 &- 8 &* index))
            }
            // The sizes are known: the length first, no move.
            let contents = DERWriter.unsignedIntegerByteCount(n.span.bytes) &+ DERWriter.unsignedIntegerByteCount(e.span.bytes)
            return DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
                try writer.writeASN1Header(.sequence, length: contents)
                try writer.writeASN1UnsignedInteger(n.span.bytes)
                try writer.writeASN1UnsignedInteger(e.span.bytes)
            }
        }

        /// SubjectPublicKeyInfo DER (`rsaEncryption`, `NULL` parameters): what ``init(derRepresentation:)`` reads.
        public var derRepresentation: [UInt8] {
            let key = pkcs1DERRepresentation
            // The algorithm (an identifier and NULL) and the bit string's header, then the key; reserved lengths for
            // the two sequences.
            let bound = key.count &+ 1 &+ ASN1ObjectIdentifier.maximumByteCount &+ 5 &* DERWriter.headerBound
            return DERWriter.encode(maximumByteCount: bound) { writer throws(BytesError) in
                try writer.writeASN1(.sequence) { info throws(BytesError) in
                    try info.writeASN1(.sequence) { algorithm throws(BytesError) in
                        try algorithm.writeASN1(.rsaEncryption)
                        try algorithm.writeASN1Header(.null, length: 0)
                    }
                    try info.writeASN1BitString(key.span.bytes)
                }
            }
        }

        /// A "PUBLIC KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = derRepresentation
            return PEM.encode(der.span.bytes, label: "PUBLIC KEY")
        }

        /// Whether two keys have the same modulus and exponent, and the same restriction: an `id-RSASSA-PSS` key (and
        /// its parameters) isn't equal to the same n and e as `rsaEncryption`, which verifies more (RFC 4055), so
        /// pinning one by equality can't let the other through.
        public static func ==(a: Self, b: Self) -> Bool {
            guard a.publicExponent == b.publicExponent, a.modulusBitCount == b.modulusBitCount, a.isPSSOnly == b.isPSSOnly,
                  a.pssParameters == b.pssParameters else { return false }
            for index in 0..<a.limbCount where a.modulus[index] != b.modulus[index] {
                return false
            }
            return true
        }

        /// Whether `signature` is this key's RSASSA-PKCS1-v1_5 signature (RFC 8017, 8.2.2) of a message whose digest
        /// is `digest`.
        ///
        /// The signature must be exactly ``modulusByteCount`` bytes and below n; s^e mod n must equal, byte for byte,
        /// the encoding `00 01 FF … FF 00 ‖ DigestInfo(digestAlgorithm, digest)`, the DigestInfo DER with its `NULL`
        /// parameters. Allocates nothing.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - digest: The message's digest: ``DigestAlgorithm/digestByteCount`` bytes.
        ///   - digestAlgorithm: The hash that made `digest`, which the signature names.
        /// - Returns: `true` if the signature is valid; `false` for any other signature, digest, or length.
        public func isValidSignature(_ signature: RawSpan, digest: RawSpan, digestAlgorithm: DigestAlgorithm) -> Bool {
            let k = modulusByteCount
            let (prefix, prefixCount) = digestAlgorithm.digestInfoPrefix
            let digestCount = digestAlgorithm.digestByteCount
            let encodedCount = prefixCount &+ digestCount
            // An `id-RSASSA-PSS` key signs nothing else (RFC 4055, 1.2).
            guard !isPSSOnly, digest.byteCount == digestCount, signature.byteCount == k, k >= encodedCount &+ 11 else { return false }
            // EM = 00 01 FF…FF 00 ‖ prefix ‖ digest, k bytes.
            var expected = InlineArray<512, UInt8>(repeating: 0xFF)
            expected[0] = 0
            expected[1] = 1
            let prefixStart = k &- encodedCount
            expected[prefixStart &- 1] = 0
            for index in 0..<prefixCount {
                expected[prefixStart &+ index] = prefix[index]
            }
            let digestStart = prefixStart &+ prefixCount
            for index in 0..<digestCount {
                expected[digestStart &+ index] = digest.byteOffsetLoad(index)
            }
            let encoded = expected.span.bytes.extracting(first: k)
            switch limbCount {
            case 16: return RSAModulus<16>.verify(signature, encoded, self)
            case 24: return RSAModulus<24>.verify(signature, encoded, self)
            case 32: return RSAModulus<32>.verify(signature, encoded, self)
            case 48: return RSAModulus<48>.verify(signature, encoded, self)
            default: return RSAModulus<64>.verify(signature, encoded, self)
            }
        }

        /// Whether `signature` is this key's RSASSA-PKCS1-v1_5 signature of `message`, hashed with
        /// `digestAlgorithm`.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - message: The signed message.
        ///   - digestAlgorithm: The hash the signature was made with.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: RawSpan, for message: RawSpan, digestAlgorithm: DigestAlgorithm) -> Bool {
            var digest = InlineArray<64, UInt8>(repeating: 0)
            digestAlgorithm.hash(message, into: &digest)
            return isValidSignature(signature, digest: digest.span.bytes.extracting(first: digestAlgorithm.digestByteCount),
                                    digestAlgorithm: digestAlgorithm)
        }
    }
}

// MARK: - Arithmetic

/// Helpers on the 64-limb form keys store.
package enum RSALimbs {
    /// The value of big-endian `bytes` (at most `8 × n` of them), least significant limb first: the keys' 64-limb
    /// form, or ``RSAModulus``' `limbs`.
    @inline(__always)
    static func read<let n: Int>(bigEndian bytes: RawSpan) -> InlineArray<n, UInt64> {
        var words = InlineArray<n, UInt64>(repeating: 0)
        var end = bytes.byteCount
        var index = 0
        while end >= 8 {
            words[index] = UInt64(bigEndian: bytes.load(fromByteOffset: end &- 8, as: UInt64.self))
            end &-= 8
            index &+= 1
        }
        if end > 0 {
            var word: UInt64 = 0
            for offset in 0..<end {
                word = word &<< 8 | UInt64(bytes.byteOffsetLoad(offset))
            }
            words[index] = word
        }
        return words
    }

    /// The limb count the arithmetic uses for a modulus of `bits` bits: the smallest specialization that holds it.
    static func arithmeticLimbCount(forBits bits: Int) -> Int {
        let needed = (bits &+ 63) &>> 6
        if needed <= 16 { return 16 }
        if needed <= 24 { return 24 }
        if needed <= 32 { return 32 }
        if needed <= 48 { return 48 }
        return 64
    }

    /// −n₀⁻¹ mod 2⁶⁴ for odd n₀, by Newton's iteration: n₀ is its own inverse mod 8, and each step doubles the bits.
    package static func negativeInverse(_ n0: UInt64) -> UInt64 {
        var inverse = n0
        for _ in 0..<5 {
            inverse = inverse &* (2 &- n0 &* inverse)
        }
        return 0 &- inverse
    }
}

/// Montgomery arithmetic modulo an RSA modulus of `limbs` 64-bit limbs (its top limbs may be 0): a value a is held as
/// aR mod n, R = 2^(64 · limbs). Variable time.
///
/// The arithmetic works on limbs through pointers into a workspace on the stack (``withWorkspace(_:_:)``): with
/// `InlineArray` subscripts, LLVM couldn't prove the product loops' indices (j and i − j) in range, and their checks
/// were two compares and a branch on every product, a third of the inner loop. Every index below is in range by its
/// loop's bounds, stated where it's used.
enum RSAModulus<let limbs: Int> {
    typealias Limbs = InlineArray<limbs, UInt64>

    /// Runs `body` with a pointer to six blocks of `limbs` limbs, zeroed, in one stack array, block 0 holding n (the
    /// first `limbs` limbs of `modulus`). Block k starts at `words + k · limbs`.
    @inline(__always)
    static func withWorkspace<R>(_ modulus: borrowing InlineArray<64, UInt64>, _ body: (UnsafeMutablePointer<UInt64>) -> R) -> R {
        var blocks = InlineArray<6, Limbs>(repeating: Limbs(repeating: 0))
        for index in 0..<limbs {
            blocks[0][index] = modulus[index]
        }
        var span = blocks.mutableSpan
        // Unsafe: the blocks as one buffer of limbs (an InlineArray of UInt64 is laid out as its elements), for the
        // duration of `body`; the pointer doesn't escape it.
        return span.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.withMemoryRebound(to: UInt64.self) { words in
                // Unsafe: the buffer isn't empty (6 · limbs limbs).
                unsafe body(words.baseAddress.unsafelyUnwrapped)
            }
        }
    }

    /// Whether `value` is below n.
    @inline(__always)
    static func isBelow(_ value: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>) -> Bool {
        var index = limbs &- 1
        while index >= 0 {
            // Unsafe: unchecked reads, index in 0..<limbs.
            let v = unsafe value[index], n = unsafe modulus[index]
            if v != n { return v < n }
            index &-= 1
        }
        return false
    }

    /// value −= n, ignoring the borrow out.
    @inline(__always)
    static func subtract(_ value: UnsafeMutablePointer<UInt64>, _ modulus: UnsafePointer<UInt64>) {
        var borrow: UInt64 = 0
        for index in 0..<limbs {
            // Unsafe: unchecked reads and write, index in 0..<limbs.
            unsafe (value[index], borrow) = subtractWithBorrow(unsafe value[index], unsafe modulus[index], borrow)
        }
    }

    /// One column's sum of products: two running sums of two limbs (t and u), so that consecutive products go to
    /// independent carry chains, and the carries out of both (`top`). With one chain, every product waited on the
    /// last one's `adcs`: two took 3–5% fewer cycles at 2048 bits and 8–10% at 4096, for 2–3% more instructions.
    struct Column {
        var t0: UInt64 = 0, t1: UInt64 = 0, u0: UInt64 = 0, u1: UInt64 = 0, top: UInt64 = 0

        /// t += a·b: a `mul`, a `umulh`, and `adds`, `adcs`, `cinc`.
        @inline(__always)
        mutating func add(_ a: UInt64, _ b: UInt64) {
            let (high, low) = a.multipliedFullWidth(by: b)
            var carry: UInt64
            (t0, carry) = addWithCarry(t0, low, 0)
            (t1, carry) = addWithCarry(t1, high, carry)
            top &+= carry
        }

        /// t += limb.
        @inline(__always)
        mutating func add(limb: UInt64) {
            var carry: UInt64
            (t0, carry) = addWithCarry(t0, limb, 0)
            (t1, carry) = addWithCarry(t1, 0, carry)
            top &+= carry
        }

        /// u += a·b.
        @inline(__always)
        mutating func addOther(_ a: UInt64, _ b: UInt64) {
            let (high, low) = a.multipliedFullWidth(by: b)
            var carry: UInt64
            (u0, carry) = addWithCarry(u0, low, 0)
            (u1, carry) = addWithCarry(u1, high, carry)
            top &+= carry
        }

        /// t += u, u = 0: the column's sum in t0, t1, top.
        @inline(__always)
        mutating func merge() {
            var carry: UInt64
            (t0, carry) = addWithCarry(t0, u0, 0)
            (t1, carry) = addWithCarry(t1, u1, carry)
            top &+= carry
            (u0, u1) = (0, 0)
        }

        /// The next column, the carry out of this one (after ``merge()``): t0 dropped.
        @inline(__always)
        mutating func shift() {
            (t0, t1, top) = (t1, top, 0)
        }
    }

    /// Adds Σ x[k]·y[−k] for k in 0..<count to `column`: the products along one column, four per iteration,
    /// alternating between its two sums.
    @inline(__always)
    static func addProducts(_ x: UnsafePointer<UInt64>, _ y: UnsafePointer<UInt64>, _ count: Int, _ column: inout Column) {
        var k = 0
        while k &+ 3 < count {
            // Unsafe: unchecked reads at k to k + 3, below count, the callers' ranges.
            column.add(unsafe x[k], unsafe y[0 &- k])
            column.addOther(unsafe x[k &+ 1], unsafe y[-1 &- k])
            column.add(unsafe x[k &+ 2], unsafe y[-2 &- k])
            column.addOther(unsafe x[k &+ 3], unsafe y[-3 &- k])
            k &+= 4
        }
        while k < count {
            // Unsafe: an unchecked read at k below count.
            column.add(unsafe x[k], unsafe y[0 &- k])
            k &+= 1
        }
    }

    /// a·b·R⁻¹ mod n into `result`, for a and b below n, by product scanning (Koç, Acar, and Kaliski's FIPS): one
    /// column of the product a·b + q·n at a time, the reduction's multipliers q chosen column by column to clear the
    /// low limbs. Each product costs a `mul`, a `umulh`, and an `adds`/`adcs`/`cinc` chain, against operand scanning's
    /// two carry chains. The result is below 2n: a top bit and one conditional subtraction finish it. `result`
    /// mustn't be `a` or `b`; `q` is scratch.
    @inline(never)
    static func multiply(_ a: UnsafePointer<UInt64>, _ b: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>,
                         _ inverse: UInt64, _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        var column = Column()
        // Columns 0 to limbs − 1: each ends with q[i] chosen so that the column's low limb is 0, then shifted out.
        for i in 0..<limbs {
            // Unsafe: column i's products aⱼbᵢ₋ⱼ and qⱼnᵢ₋ⱼ, j in 0...i (q[i] last): indices in 0..<limbs.
            unsafe addProducts(a, b + i, i &+ 1, &column)
            unsafe addProducts(q, modulus + i, i, &column)
            column.merge()
            let multiplier = column.t0 &* inverse
            unsafe q[i] = multiplier
            column.add(multiplier, unsafe modulus[0])
            column.shift()
        }
        // Columns limbs to 2·limbs − 2: the result's limbs; what's left is the top bit.
        for i in limbs..<(2 &* limbs &- 1) {
            // Unsafe: column i's products, j in i − limbs + 1..<limbs, so j and i − j are in 0..<limbs; the write at
            // i − limbs, below limbs − 1.
            let start = i &- limbs &+ 1
            unsafe addProducts(a + start, b + (limbs &- 1), limbs &- start, &column)
            unsafe addProducts(q + start, modulus + (limbs &- 1), limbs &- start, &column)
            column.merge()
            unsafe result[i &- limbs] = column.t0
            column.shift()
        }
        // Unsafe: unchecked write of the last limb; then `limbs` limbs of `result` and the modulus compared, and
        // subtracted in place.
        unsafe result[limbs &- 1] = column.t0
        if unsafe column.t1 != 0 || !isBelow(result, modulus) { unsafe subtract(result, modulus) }
    }

    /// a²·R⁻¹ mod n into `result`, for a below n: ``multiply(_:_:_:_:_:into:)`` with each cross product aᵢaⱼ (i ≠ j)
    /// computed once and doubled, about three quarters of the products. `result` mustn't be `a`; `q` is scratch.
    @inline(never)
    static func square(_ a: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        var column = Column()
        for i in 0..<limbs {
            // Unsafe: column i's products, indices in 0..<limbs (as in `multiply`).
            unsafe addSquareColumn(a, i, &column)
            unsafe addProducts(q, modulus + i, i, &column)
            column.merge()
            let multiplier = column.t0 &* inverse
            unsafe q[i] = multiplier
            column.add(multiplier, unsafe modulus[0])
            column.shift()
        }
        for i in limbs..<(2 &* limbs &- 1) {
            // Unsafe: column i's products and the write at i − limbs, indices in 0..<limbs (as in `multiply`).
            let start = i &- limbs &+ 1
            unsafe addSquareColumn(a, i, &column)
            unsafe addProducts(q + start, modulus + (limbs &- 1), limbs &- start, &column)
            column.merge()
            unsafe result[i &- limbs] = column.t0
            column.shift()
        }
        // Unsafe: unchecked write of the last limb; then `limbs` limbs of `result` and the modulus compared, and
        // subtracted in place.
        unsafe result[limbs &- 1] = column.t0
        if unsafe column.t1 != 0 || !isBelow(result, modulus) { unsafe subtract(result, modulus) }
    }

    /// Adds column `i` (below 2·limbs − 1) of a² to `column`'s t: twice the cross products aⱼaᵢ₋ⱼ (j < i − j), plus
    /// a²ᵢ/₂ for even i. (One loop taking a cross product and two of the reduction's a pass, in three carry chains, was
    /// slower: 7.7 instructions a product against 7, and the columns' own work, register moves for the column's state,
    /// didn't shrink.)
    @inline(__always)
    static func addSquareColumn(_ a: UnsafePointer<UInt64>, _ i: Int, _ column: inout Column) {
        var cross = Column()
        let start = i < limbs ? 0 : i &- limbs &+ 1
        // Unsafe: j from start while j < i − j, so j < i − j ≤ limbs − 1.
        unsafe addProducts(a + start, a + (i &- start), ((i &+ 1) &>> 1) &- start, &cross)
        cross.merge()
        // Doubled: the cross sum fits three limbs with room (a column has under 2⁶ products of under 2¹²⁸).
        var carry: UInt64
        (column.t0, carry) = addWithCarry(column.t0, cross.t0 &<< 1, 0)
        (column.t1, carry) = addWithCarry(column.t1, cross.t1 &<< 1 | cross.t0 &>> 63, carry)
        column.top = column.top &+ (cross.top &<< 1 | cross.t1 &>> 63) &+ carry
        if i & 1 == 0 {
            // Unsafe: an unchecked read at i / 2 < limbs.
            let middle = unsafe a[i &>> 1]
            column.addOther(middle, middle)
        }
    }

    /// y·R⁻¹ mod n into `result`, for y below n: Montgomery's reduction alone, out of Montgomery form. A product
    /// with 1, without its row of products.
    @inline(never)
    static func reduce(_ y: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        var column = Column()
        for i in 0..<limbs {
            // Unsafe: column i's limb of y and products qⱼnᵢ₋ⱼ, indices in 0..<limbs (as in `multiply`).
            column.add(limb: unsafe y[i])
            unsafe addProducts(q, modulus + i, i, &column)
            column.merge()
            let multiplier = column.t0 &* inverse
            unsafe q[i] = multiplier
            column.add(multiplier, unsafe modulus[0])
            column.shift()
        }
        for i in limbs..<(2 &* limbs &- 1) {
            // Unsafe: column i's products and the write at i − limbs, indices in 0..<limbs (as in `multiply`).
            let start = i &- limbs &+ 1
            unsafe addProducts(q + start, modulus + (limbs &- 1), limbs &- start, &column)
            column.merge()
            unsafe result[i &- limbs] = column.t0
            column.shift()
        }
        // Unsafe: unchecked write of the last limb; then `limbs` limbs of `result` and the modulus compared, and
        // subtracted in place.
        unsafe result[limbs &- 1] = column.t0
        if unsafe column.t1 != 0 || !isBelow(result, modulus) { unsafe subtract(result, modulus) }
    }

    /// base^exponent in Montgomery form, left to right a bit at a time, alternating between `accumulator` and
    /// `other`; returns the one holding it. For base = xR, that's x^exponent·R. `q` is scratch.
    @inline(__always)
    static func power(_ base: UnsafePointer<UInt64>, _ exponent: UInt64, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                      _ q: UnsafeMutablePointer<UInt64>, _ accumulator: UnsafeMutablePointer<UInt64>,
                      _ other: UnsafeMutablePointer<UInt64>) -> UnsafeMutablePointer<UInt64> {
        // Unsafe (throughout): the pointers are distinct workspace blocks of `limbs` limbs (`q` too); the squaring and
        // multiplication read and write only those, and the swap exchanges which block is which.
        var accumulator = unsafe accumulator, other = unsafe other
        // Unsafe: copies `limbs` limbs between distinct blocks of a workspace.
        unsafe accumulator.update(from: base, count: limbs)
        var bit = 62 &- exponent.leadingZeroBitCount
        while bit >= 0 {
            unsafe square(accumulator, modulus, inverse, q, into: other)
            if (exponent &>> UInt64(bit)) & 1 == 1 {
                unsafe multiply(other, base, modulus, inverse, q, into: accumulator)
            } else {
                unsafe swap(&accumulator, &other)
            }
            bit &-= 1
        }
        return unsafe accumulator
    }

    /// x·R mod n in place, R = 2^(64·limbs), for x below n: Montgomery form by long division, x·2⁶⁴ mod n `limbs`
    /// times, instead of a Montgomery product with R² mod n (which a key would have to compute when made, about a
    /// third of a verification, or keep per key: BoringSSL computes it at the first verification and caches it).
    /// Variable time: for public values (signatures) only.
    ///
    /// n is normalized (shifted left until its top limb's top bit is set, into `normalized`) and x with it, so each
    /// step's quotient digit is estimated from the top two limbs by a 2-by-1 division with n's top limb's reciprocal
    /// (Möller and Granlund, "Improved division by invariant integers", algorithm 4: arm64 has no 128-by-64 division),
    /// refined with the third (Knuth's D3, which leaves it at most one too big), then x·2⁶⁴ − q·n′ in one pass, with n′
    /// added back in the rare case it went negative. `x` and `normalized` are blocks of `limbs` limbs; n has `m`
    /// significant limbs (at least 16), and limbs from m on stay 0.
    @unsafe @inline(never)
    static func toMontgomery(_ x: UnsafeMutablePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, significant m: Int,
                             normalized: UnsafeMutablePointer<UInt64>) {
        // Unsafe (throughout): indices below m ≤ limbs, in blocks of `limbs` limbs.
        let shift = UInt64(unsafe modulus[m &- 1].leadingZeroBitCount)
        unsafe shiftLeft(modulus, into: normalized, m, by: shift)
        unsafe shiftLeft(UnsafePointer(x), into: x, m, by: shift)
        let d = unsafe normalized[m &- 1], d2 = unsafe normalized[m &- 2]
        let reciprocal = d.dividingFullWidth((UInt64.max &- d, UInt64.max)).quotient
        for _ in 0..<limbs {
            // The dividend is x·2⁶⁴: its limbs from the top are x[m − 1], x[m − 2], x[m − 3].
            let top = unsafe x[m &- 1], next = unsafe x[m &- 2], third = unsafe x[m &- 3]
            var q: UInt64, r: UInt64, rOverflowed: Bool
            if top == d {
                // x < n′ allows top = d: q̂ = 2⁶⁴ − 1, r̂ = top·2⁶⁴ + next − q̂·d = next + d.
                q = .max
                (r, rOverflowed) = next.addingReportingOverflow(d)
            } else {
                (q, r) = divide(top, next, by: d, reciprocal: reciprocal)
                rOverflowed = false
            }
            while !rOverflowed {
                let (high, low) = q.multipliedFullWidth(by: d2)
                guard high > r || (high == r && low > third) else { break }
                q &-= 1
                (r, rOverflowed) = r.addingReportingOverflow(d)
            }
            // x·2⁶⁴ − q·n′: the dividend's limb j is x[j − 1] (0 for j = 0), kept in `previous` before x[j] is
            // overwritten.
            var previous: UInt64 = 0, productCarry: UInt64 = 0, borrow: UInt64 = 0
            for j in 0..<m {
                let (high, low) = q.multipliedFullWidth(by: unsafe normalized[j])
                let (product, carried) = low.addingReportingOverflow(productCarry)
                productCarry = high &+ (carried ? 1 : 0)
                let old = unsafe x[j]
                unsafe (x[j], borrow) = subtractWithBorrow(previous, product, borrow)
                previous = old
            }
            if subtractWithBorrow(previous, productCarry, borrow).borrow != 0 {
                // q was one too big: n′ back.
                var carry: UInt64 = 0
                for j in 0..<m {
                    unsafe (x[j], carry) = addWithCarry(unsafe x[j], unsafe normalized[j], carry)
                }
            }
        }
        unsafe shiftRight(x, m, by: shift)
    }

    /// (high·2⁶⁴ + low) ÷ d and the remainder, for d with its top bit set and high < d, with d's reciprocal
    /// ⌊(2¹²⁸ − 1)/d⌋ − 2⁶⁴ (Möller and Granlund's algorithm 4).
    @inline(__always)
    static func divide(_ high: UInt64, _ low: UInt64, by d: UInt64, reciprocal: UInt64) -> (quotient: UInt64, remainder: UInt64) {
        let (productHigh, productLow) = reciprocal.multipliedFullWidth(by: high)
        let (q0, carry) = productLow.addingReportingOverflow(low)
        var q1 = productHigh &+ high &+ (carry ? 1 : 0) &+ 1
        var r = low &- q1 &* d
        if r > q0 {
            q1 &-= 1
            r &+= d
        }
        if r >= d {
            q1 &+= 1
            r &-= d
        }
        return (q1, r)
    }

    /// The first `count` limbs of `value` shifted left by `shift` (below 64) into `result`, which may be `value`
    /// (written from the top down): bits shifted out of the top are dropped (the callers' values fit).
    @unsafe @inline(__always)
    static func shiftLeft(_ value: UnsafePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>, _ count: Int, by shift: UInt64) {
        // Unsafe (throughout): indices below `count`, within both blocks.
        guard shift != 0 else {
            if unsafe UnsafePointer(result) != value { unsafe result.update(from: value, count: count) }
            return
        }
        var index = count &- 1
        while index > 0 {
            unsafe result[index] = unsafe value[index] &<< shift | value[index &- 1] &>> (64 &- shift)
            index &-= 1
        }
        unsafe result[0] = unsafe value[0] &<< shift
    }

    /// The first `count` limbs of `value` shifted right by `shift` (below 64), in place.
    @unsafe @inline(__always)
    static func shiftRight(_ value: UnsafeMutablePointer<UInt64>, _ count: Int, by shift: UInt64) {
        // Unsafe (throughout): indices below `count`.
        guard shift != 0 else { return }
        for index in 0..<(count &- 1) {
            unsafe value[index] = unsafe value[index] &>> shift | value[index &+ 1] &<< (64 &- shift)
        }
        unsafe value[count &- 1] &>>= shift
    }

    /// Whether s^e mod n, for the signature s (big-endian, below n), equals `encoded` (big-endian, as long).
    @inline(never)
    static func verify(_ signature: RawSpan, _ encoded: RawSpan, _ key: borrowing RSA.PublicKey) -> Bool {
        let expected: Limbs = RSALimbs.read(bigEndian: encoded)
        guard let result = raised(signature, key) else { return false }
        for index in 0..<limbs where result[index] != expected[index] {
            return false
        }
        return true
    }

    /// s^e mod n written big-endian into the first ``RSA/PublicKey/modulusByteCount`` bytes of `output`: the encoded
    /// message RSASSA-PSS checks; `false` if s isn't below n.
    @inline(never)
    static func raised(_ signature: RawSpan, _ key: borrowing RSA.PublicKey, into output: inout InlineArray<512, UInt8>) -> Bool {
        guard let result = raised(signature, key) else { return false }
        let count = key.modulusByteCount
        for index in 0..<count {
            let fromEnd = count &- 1 &- index
            output[index] = UInt8(truncatingIfNeeded: result[fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
        }
        return true
    }

    /// s^e mod n for the signature s (big-endian), or nil if s isn't below n.
    @inline(__always)
    static func raised(_ signature: RawSpan, _ key: borrowing RSA.PublicKey) -> Limbs? {
        let s: Limbs = RSALimbs.read(bigEndian: signature)
        let exponent = key.publicExponent, inverse = key.negativeInverse
        let significant = (key.modulusBitCount &+ 63) &>> 6
        // Unsafe: a workspace of six blocks of `limbs` limbs, for the closure only (the pointer doesn't escape it).
        return unsafe withWorkspace(key.modulus) { workspace in
            // Unsafe (throughout): blocks of the workspace, indices below `limbs`.
            let n = unsafe UnsafePointer(workspace)
            let base = unsafe workspace + limbs, x = unsafe workspace + 2 &* limbs, y = unsafe workspace + 3 &* limbs
            let factor = unsafe workspace + 4 &* limbs, q = unsafe workspace + 5 &* limbs
            for index in 0..<limbs {
                unsafe base[index] = s[index]
            }
            guard unsafe isBelow(base, n) else { return nil }
            // sR (by division, `factor` holding the normalized n), then (sR)^e = s^e·R, then s^e.
            unsafe toMontgomery(base, n, significant: significant, normalized: factor)
            let raised = unsafe power(base, exponent, n, inverse, q, x, y)
            unsafe reduce(raised, n, inverse, q, into: factor)
            var value = Limbs(repeating: 0)
            for index in 0..<limbs {
                value[index] = unsafe factor[index]
            }
            return value
        }
    }
}
