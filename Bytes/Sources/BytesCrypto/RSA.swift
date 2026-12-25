public import Bytes

// RSA public keys and PKCS #1 v1.5 signature verification (RFC 8017, 8.2.2 and 9.2), in Swift: what Apple's `.xip`
// archives and older certificate chains (Apple Root CA, the Software Update CA) are signed with. RSASSA-PSS, which shares
// the arithmetic, is in RSAPSS.swift.
//
// Verification computes s^e mod n with Montgomery multiplication on 64-bit limbs, by operand scanning in blocks of four
// limbs (CIOS for products, a square's cross products once and then a separate reduction), specialized for 16, 24, 32,
// 48, and 64 limbs (1024 to 4096 bits; other sizes run in the next one up, their top limbs zero). Everything lives in fixed-size
// `InlineArray`s on the stack: nothing allocates. Then the encoding EMSA-PKCS1-v1_5 would produce for the digest is
// built and compared with the result: the decrypted block isn't parsed, so no BER variant, missing NULL, or trailing
// garbage can be accepted. (Versions and measurements: Benchmarks/RESULTS-rsa.md.)
//
// Variable time: verification handles only public values (the key, the signature, the digest), so the arithmetic
// branches on them freely (the exponent's bits, the final subtractions, comparisons). Signing has arithmetic of its
// own, without such branches (RSASigning.swift), and so has encryption (RSAEncryption.swift).

/// RSA: keys, signatures (PKCS #1 v1.5's and PSS's), and encryption (OAEP and PKCS #1 v1.5).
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
/// is ``RSA/PrivateKey``'s. Encryption, ``RSA/PublicKey/encrypt(_:padding:)`` and ``RSA/PrivateKey/decrypt(_:padding:)``, is constant-time.
public enum RSA {
    /// The hash a PKCS #1 v1.5 signature's digest was made with (the DigestInfo the signature encodes), or PSS's, OAEP's, or MGF1's.
    public enum DigestAlgorithm: Sendable, Hashable, CaseIterable {
        /// SHA-1 (20 bytes). Weak: accept it only for existing signatures. (For OAEP and MGF1, which don't need what's broken, it's still sound.)
        case sha1
        /// SHA-224 (28 bytes).
        case sha224
        /// SHA-256 (32 bytes).
        case sha256
        /// SHA-384 (48 bytes).
        case sha384
        /// SHA-512 (64 bytes).
        case sha512

        /// The hash function. (Not the other way around: what a signature may be made with is this list, however long that one gets.)
        public var hashAlgorithm: HashAlgorithm {
            switch self {
            case .sha1: .sha1
            case .sha224: .sha224
            case .sha256: .sha256
            case .sha384: .sha384
            case .sha512: .sha512
            }
        }

        /// The digest's size in bytes.
        public var digestByteCount: Int { hashAlgorithm.digestByteCount }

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
        package func hash(_ message: RawSpan, into digest: inout InlineArray<64, UInt8>) { hashAlgorithm.hash(message, into: &digest) }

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
        package static var minimumModulusBitCount: Int { 1024 }
        /// The largest modulus accepted, in bits.
        package static var maximumModulusBitCount: Int { 4096 }

        /// n, least significant limb first; limbs from `limbCount` on are 0.
        let modulus: InlineArray<64, UInt64>
        /// −n⁻¹ mod 2⁶⁴.
        let negativeInverse: UInt64
        /// The limbs the arithmetic runs on: 16, 24, 32, 48, or 64.
        package let limbCount: Int
        /// e.
        package let publicExponent: UInt64
        /// The modulus' size in bits (its highest set bit's position plus one): 2048 for a 2048-bit key.
        package let modulusBitCount: Int
        /// Whether the key came as `id-RSASSA-PSS` (RFC 4055, 1.2): then it verifies RSASSA-PSS signatures only.
        package internal(set) var isPSSOnly = false
        /// The RSASSA-PSS parameters an `id-RSASSA-PSS` key carried: then it verifies with those only.
        package internal(set) var pssParameters: PSSParameters?

        /// The size of a signature (and of the modulus) in bytes.
        package var modulusByteCount: Int { (modulusBitCount &+ 7) &>> 3 }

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
        package init(modulus: RawSpan, publicExponent: RawSpan) throws(BytesError) {
            var start = 0
            while start < modulus.byteCount, modulus.byte(at: start) == 0 {
                start &+= 1
            }
            let n = modulus.extracting(droppingFirst: start)
            start = 0
            while start < publicExponent.byteCount, publicExponent.byte(at: start) == 0 {
                start &+= 1
            }
            let e = publicExponent.extracting(droppingFirst: start)

            guard e.byteCount >= 1, e.byteCount <= 8 else { throw .invalidValue }
            let exponent = e.integer(at: 0, byteCount: e.byteCount, .bigEndian)
            guard exponent >= 3, exponent & 1 == 1, n.byteCount >= 1 else { throw .invalidValue }
            let bits = n.byteCount &* 8 &- n.byte(at: 0).leadingZeroBitCount
            guard bits >= Self.minimumModulusBitCount, bits <= Self.maximumModulusBitCount,
                  n.byte(at: n.byteCount &- 1) & 1 == 1 else { throw .invalidValue }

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
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, another algorithm, an even modulus or one outside
        ///   1024 to 4096 bits, or an exponent that's even, below 3, or over 2⁶⁴ − 1.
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

        /// n, big-endian, `modulusByteCount` bytes.
        package var modulusBytes: [UInt8] {
            var bytes = [UInt8](repeating: 0, count: modulusByteCount)
            for index in 0..<bytes.count {
                let fromEnd = bytes.count &- 1 &- index
                bytes[index] = UInt8(truncatingIfNeeded: modulus[fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
            }
            return bytes
        }

        /// PKCS #1's RSAPublicKey DER: SEQUENCE { INTEGER n, INTEGER e }.
        package var pkcs1DERRepresentation: [UInt8] {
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
        /// The signature must be exactly the modulus' byte count and below n; s^e mod n must equal, byte for byte,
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
            // An `id-RSASSA-PSS` key signs nothing else (RFC 4055, 1.2). EM = 00 01 FF…FF 00 ‖ prefix ‖ digest, k bytes.
            guard !isPSSOnly, signature.byteCount == k,
                  let expected = pkcs1Encoding(digest: digest, digestAlgorithm: digestAlgorithm) else { return false }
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
            words[index] = bytes.integer(at: 0, byteCount: end, .bigEndian)
        }
        return words
    }

    /// The low `byteCount` bytes of `words`, big-endian, into the start of `output`.
    @inline(__always)
    static func write<let n: Int>(_ words: InlineArray<n, UInt64>, byteCount: Int, into output: inout InlineArray<512, UInt8>) {
        for index in 0..<byteCount {
            let fromEnd = byteCount &- 1 &- index
            output[index] = UInt8(truncatingIfNeeded: words[fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
        }
    }

    /// The limb count the arithmetic uses for a modulus of `bits` bits: the smallest specialization that holds it.
    /// Each is a multiple of 4, as `RSAModulus`' products need (its `withWorkspace` checks).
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

    /// A Montgomery product of `RSAModulus`, for the tests.
    package enum Product: Sendable {
        /// a·b·R⁻¹ mod n.
        case multiply
        /// a²·R⁻¹ mod n (`b` unused).
        case square
        /// a·R⁻¹ mod n (`b` unused).
        case reduce
    }

    /// How a product's value, below 2n (below n + R for operands that `withinLimbs` left), becomes its result.
    package enum Finish: Sendable {
        /// Below n, by a comparison and a branch: public values only.
        case variableTime
        /// Below n, the subtraction under a mask.
        case constantTime
        /// Below R = 2^(64 · limbs) and congruent, not necessarily below n: n subtracted, under a mask, only when the
        /// value has a bit above its limbs. One pass instead of two, for exponentiation, whose products take such
        /// operands: a, b < R give (a·b + m·n)/R < R + n, which is below R once n is subtracted.
        case withinLimbs
    }

    /// `product` of a and b (below n) modulo the odd n, through the specialization verification runs for n's limb
    /// count (16, 24, 32, 48, or 64; a and b as many), with its result written over a when `inPlace` (as the
    /// exponentiation does) or into another block, and its scratch filled with garbage first: what the tests check
    /// the kernels with. With `finish` `withinLimbs`, a and b can be any values of n's limb count.
    package static func montgomery(_ product: Product, _ a: [UInt64], _ b: [UInt64], modulus: [UInt64], inPlace: Bool,
                                   finish: Finish = .variableTime) -> [UInt64] {
        switch modulus.count {
        case 16: RSAModulus<16>.product(product, a, b, modulus, inPlace, finish)
        case 24: RSAModulus<24>.product(product, a, b, modulus, inPlace, finish)
        case 32: RSAModulus<32>.product(product, a, b, modulus, inPlace, finish)
        case 48: RSAModulus<48>.product(product, a, b, modulus, inPlace, finish)
        case 64: RSAModulus<64>.product(product, a, b, modulus, inPlace, finish)
        default: preconditionFailure("RSA's limb counts are 16, 24, 32, 48, and 64")
        }
    }
}

/// Montgomery arithmetic modulo an RSA modulus of `limbs` 64-bit limbs (its top limbs may be 0): a value a is held as
/// aR mod n, R = 2^(64 · limbs). Variable time. `limbs` is a multiple of 4 (16, 24, 32, 48, or 64): the products run
/// in blocks of four limbs, with no remainder loops.
///
/// The arithmetic works on limbs through pointers into a workspace on the stack (``withWorkspace(_:_:)``): with
/// `InlineArray` subscripts, LLVM couldn't prove the product loops' indices in range, and their checks were two
/// compares and a branch on every product. Every index below is in range by its loop's bounds, stated where it's used.
///
/// The products (``multiply(_:_:_:_:_:into:)``, ``square(_:_:_:_:into:)``, ``reduce(_:_:_:_:into:)``) are built from
/// one block: rows of four products x[k…k+3]·y added into a window of four limbs held in registers, several rows to a
/// window (`row`). Each row carries its own top limb from one window to the next, and rows that start a limb or more
/// higher read x that many limbs lower, so that every row of a block lands in the same window. The window loops take
/// 5.3 instructions a product, the whole functions 5.6–5.9 (product scanning took 7.9–9.5), and 1.05–1.13 cycles: at
/// the bound of the two multipliers, a `mul` and a `umulh` each (CryptoComparison/RESULTS.md, 2026-12-21).
enum RSAModulus<let limbs: Int> {
    typealias Limbs = InlineArray<limbs, UInt64>

    /// Runs `body` with a pointer to six blocks of `limbs` limbs, zeroed, in one stack array, block 0 holding n (the
    /// first `limbs` limbs of `modulus`). Block k starts at `words + k · limbs`.
    @inline(__always)
    static func withWorkspace<R>(_ modulus: borrowing InlineArray<64, UInt64>, _ body: (UnsafeMutablePointer<UInt64>) -> R) -> R {
        // A constant per specialization: the blocks of four limbs the products run in.
        precondition(limbs & 3 == 0 && limbs >= 4, "RSA's limb counts are multiples of 4")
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

    /// ``RSALimbs/montgomery(_:_:_:modulus:inPlace:)``: a, b, n, the result, and the scratch in a workspace's blocks.
    static func product(_ product: RSALimbs.Product, _ a: [UInt64], _ b: [UInt64], _ modulus: [UInt64], _ inPlace: Bool,
                        _ finish: RSALimbs.Finish) -> [UInt64] {
        precondition(a.count == limbs && b.count == limbs && modulus.count == limbs && modulus[0] & 1 == 1)
        var key = InlineArray<64, UInt64>(repeating: 0)
        for index in 0..<limbs {
            key[index] = modulus[index]
        }
        // Unsafe: the workspace's six blocks, for the closure only (the pointer doesn't escape it).
        return unsafe withWorkspace(key) { workspace in
            // Unsafe (throughout): blocks 1 to 3 (a, b, a separate result) and 4–5 (scratch) of `limbs` limbs.
            let n = unsafe UnsafePointer(workspace), x = unsafe workspace + limbs, y = unsafe workspace + 2 &* limbs
            let other = unsafe workspace + 3 &* limbs, t = unsafe workspace + 4 &* limbs
            for index in 0..<limbs {
                unsafe x[index] = a[index]
                unsafe y[index] = b[index]
            }
            unsafe t.update(repeating: 0xA5A5_A5A5_A5A5_A5A5, count: 2 &* limbs)
            precondition(unsafe finish == .withinLimbs || (isBelow(x, n) && isBelow(y, n)), "the operands are below n")
            let inverse = RSALimbs.negativeInverse(modulus[0])
            let result = unsafe inPlace ? x : other
            switch product {
            case .multiply: unsafe multiply(x, y, n, inverse, t, into: result, finish: finish)
            case .square: unsafe square(x, n, inverse, t, into: result, finish: finish)
            case .reduce: unsafe reduce(x, n, inverse, t, into: result, finish: finish)
            }
            return (0..<limbs).map { unsafe result[$0] }
        }
    }

    /// Whether `value` is below n.
    @unsafe @inline(__always)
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

    /// value − n into `result` if value (`limbs` limbs, and `top` above them) is at least n, else value: the last
    /// step of every product, whose value is below 2n. `result` may be any block, `value`'s included.
    @unsafe @inline(__always)
    static func conclude(_ value: UnsafePointer<UInt64>, top: UInt64, _ modulus: UnsafePointer<UInt64>,
                         into result: UnsafeMutablePointer<UInt64>, _ finish: RSALimbs.Finish) {
        switch finish {
        case .variableTime: break
        case .constantTime:
            unsafe finishConstantTime(value, top: top, modulus, into: result)
            return
        case .withinLimbs:
            // One pass, the mask known before it starts: n or 0 subtracted.
            let subtract = 0 &- top
            var borrow: UInt64 = 0
            // Four limbs at a time, a step written out: the counter's compare takes the flags the chain runs in.
            var index = 0
            while index < limbs {
                for limb in index..<(index &+ 4) {
                    unsafe (result[limb], borrow) = subtractWithBorrow(unsafe value[limb], unsafe modulus[limb] & subtract, borrow)
                }
                index &+= 4
            }
            return
        }
        // Unsafe (throughout): reads and writes at indices below `limbs`, within each block.
        if unsafe top != 0 || !isBelow(value, modulus) {
            var borrow: UInt64 = 0
            for index in 0..<limbs {
                unsafe (result[index], borrow) = subtractWithBorrow(unsafe value[index], unsafe modulus[index], borrow)
            }
        } else if unsafe UnsafePointer(result) != value {
            unsafe result.update(from: value, count: limbs)
        }
    }

    /// ``conclude(_:top:_:into:_:)`` without a branch or an early exit on the value (signing's products, on
    /// secrets): the borrow of value − n found in one pass, then n or 0 subtracted, under a mask, in another.
    @unsafe @inline(__always)
    static func finishConstantTime(_ value: UnsafePointer<UInt64>, top: UInt64, _ modulus: UnsafePointer<UInt64>,
                                   into result: UnsafeMutablePointer<UInt64>) {
        // Unsafe (throughout): reads and writes at indices below `limbs`, within each block.
        var borrow: UInt64 = 0
        for index in 0..<limbs {
            borrow = unsafe borrowOut(value[index], modulus[index], borrow)
        }
        // Subtract when the top limb is set or value ≥ n (no borrow).
        let subtract = ~zeroMask(top) | (0 &- (borrow ^ 1))
        var second: UInt64 = 0
        for index in 0..<limbs {
            unsafe (result[index], second) = subtractWithBorrow(unsafe value[index], unsafe modulus[index] & subtract, second)
        }
    }

    /// s0…s3 += (x0, x1, x2, x3)·y + carry, and the limb above them into `carry`: four products, in two carry chains
    /// (the row's own five limbs x·y + carry, then their sum with s). The top limb never overflows: x·y + carry ≤
    /// 2³²⁰ − 2²⁵⁶, and s is below 2²⁵⁶. A zero x is a constant where it's inlined, and its products fold away.
    @inline(__always)
    static func row(_ x0: UInt64, _ x1: UInt64, _ x2: UInt64, _ x3: UInt64, _ y: UInt64, _ carry: inout UInt64,
                    _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64) {
        let (h0, l0) = x0.multipliedFullWidth(by: y)
        let (h1, l1) = x1.multipliedFullWidth(by: y)
        let (h2, l2) = x2.multipliedFullWidth(by: y)
        let (h3, l3) = x3.multipliedFullWidth(by: y)
        var c: UInt64
        let p0: UInt64, p1: UInt64, p2: UInt64, p3: UInt64
        (p0, c) = addWithCarry(l0, carry, 0)
        (p1, c) = addWithCarry(l1, h0, c)
        (p2, c) = addWithCarry(l2, h1, c)
        (p3, c) = addWithCarry(l3, h2, c)
        let p4 = h3 &+ c
        (s0, c) = addWithCarry(s0, p0, 0)
        (s1, c) = addWithCarry(s1, p1, c)
        (s2, c) = addWithCarry(s2, p2, c)
        (s3, c) = addWithCarry(s3, p3, c)
        carry = p4 &+ c
    }

    /// The carry out of a limb that a Montgomery multiplier clears: s + (n₀·m mod 2⁶⁴) is 0 mod 2⁶⁴ by m's choice, so
    /// it's 2⁶⁴ unless s was 0 already. The product's low limb needn't be computed (a `mul` a limb fewer).
    @inline(__always)
    static func carryOfClearing(_ s: UInt64) -> UInt64 {
        addWithCarry(s, .max, 0).carry
    }

    /// ``row(_:_:_:_:_:_:_:_:_:_:)`` for the multiplier m that clears s0 (which isn't written: it's 0 afterwards) and
    /// a carry in of 0: s0…s3 += (n0, n1, n2, n3)·m, and the limb above them into `carry`.
    @inline(__always)
    static func clearingRow(_ n0: UInt64, _ n1: UInt64, _ n2: UInt64, _ n3: UInt64, _ m: UInt64, _ carry: inout UInt64,
                            _ s0: UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64) {
        let h0 = n0.multipliedFullWidth(by: m).high
        let (h1, l1) = n1.multipliedFullWidth(by: m)
        let (h2, l2) = n2.multipliedFullWidth(by: m)
        let (h3, l3) = n3.multipliedFullWidth(by: m)
        var c: UInt64
        let p1: UInt64, p2: UInt64, p3: UInt64
        (p1, c) = addWithCarry(l1, h0, 0)
        (p2, c) = addWithCarry(l2, h1, c)
        (p3, c) = addWithCarry(l3, h2, c)
        let p4 = h3 &+ c
        (s1, c) = addWithCarry(s1, p1, carryOfClearing(s0))
        (s2, c) = addWithCarry(s2, p2, c)
        (s3, c) = addWithCarry(s3, p3, c)
        carry = p4 &+ c
    }

    /// The same a limb higher in the window: s1…s3 += (n0, n1, n2)·m, m clearing s1.
    @inline(__always)
    static func clearingRow(_ n0: UInt64, _ n1: UInt64, _ n2: UInt64, _ m: UInt64, _ carry: inout UInt64,
                            _ s1: UInt64, _ s2: inout UInt64, _ s3: inout UInt64) {
        let h0 = n0.multipliedFullWidth(by: m).high
        let (h1, l1) = n1.multipliedFullWidth(by: m)
        let (h2, l2) = n2.multipliedFullWidth(by: m)
        var c: UInt64
        let p2: UInt64, p3: UInt64
        (p2, c) = addWithCarry(l1, h0, 0)
        (p3, c) = addWithCarry(l2, h1, c)
        let p4 = h2 &+ c
        (s2, c) = addWithCarry(s2, p2, carryOfClearing(s1))
        (s3, c) = addWithCarry(s3, p3, c)
        carry = p4 &+ c
    }

    /// The same two limbs higher: s2 and s3 += (n0, n1)·m, m clearing s2.
    @inline(__always)
    static func clearingRow(_ n0: UInt64, _ n1: UInt64, _ m: UInt64, _ carry: inout UInt64, _ s2: UInt64, _ s3: inout UInt64) {
        let h0 = n0.multipliedFullWidth(by: m).high
        let (h1, l1) = n1.multipliedFullWidth(by: m)
        var c: UInt64
        let p3: UInt64
        (p3, c) = addWithCarry(l1, h0, 0)
        let p4 = h1 &+ c
        (s3, c) = addWithCarry(s3, p3, carryOfClearing(s2))
        carry = p4 &+ c
    }

    /// Two rows on one window, for `x` at x[k]: x[k…k+3]·y0, and x[k−1…k+2]·y1 (a limb higher, so read a limb lower).
    @unsafe @inline(__always)
    static func rows(_ x: UnsafePointer<UInt64>, _ y0: UInt64, _ y1: UInt64, _ c0: inout UInt64, _ c1: inout UInt64,
                     _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64) {
        // Unsafe: x[−1…3], in range by the callers' bounds (k ≥ 1, k + 3 < limbs).
        let xm = unsafe x[-1], x0 = unsafe x[0], x1 = unsafe x[1], x2 = unsafe x[2], x3 = unsafe x[3]
        row(x0, x1, x2, x3, y0, &c0, &s0, &s1, &s2, &s3)
        row(xm, x0, x1, x2, y1, &c1, &s0, &s1, &s2, &s3)
    }

    /// Four rows on one window, for `x` at x[k]: x[k…k+3]·y0, x[k−1…k+2]·y1, x[k−2…k+1]·y2, x[k−3…k]·y3.
    @unsafe @inline(__always)
    static func rows(_ x: UnsafePointer<UInt64>, _ y0: UInt64, _ y1: UInt64, _ y2: UInt64, _ y3: UInt64,
                     _ c0: inout UInt64, _ c1: inout UInt64, _ c2: inout UInt64, _ c3: inout UInt64,
                     _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64) {
        // Unsafe: x[−3…3], in range by the callers' bounds (k ≥ 3, k + 3 < limbs).
        let x0 = unsafe x[-3], x1 = unsafe x[-2], x2 = unsafe x[-1], x3 = unsafe x[0]
        let x4 = unsafe x[1], x5 = unsafe x[2], x6 = unsafe x[3]
        row(x3, x4, x5, x6, y0, &c0, &s0, &s1, &s2, &s3)
        row(x2, x3, x4, x5, y1, &c1, &s0, &s1, &s2, &s3)
        row(x1, x2, x3, x4, y2, &c2, &s0, &s1, &s2, &s3)
        row(x0, x1, x2, x3, y3, &c3, &s0, &s1, &s2, &s3)
    }

    /// a·b·R⁻¹ mod n into `result`, for a and b below n (or below R, for `withinLimbs`: ``Finish`` has the bounds then), by CIOS (Koç, Acar, and Kaliski) two limbs of b at a time:
    /// each pass adds a·(bᵢ + bᵢ₊₁·2⁶⁴) + n·(m₀ + m₁·2⁶⁴), the multipliers chosen in the pass's first window to clear
    /// its two low limbs, and shifts t down two limbs as it writes it back. Every window is four rows (a and n, each
    /// at two offsets), 16 products. t stays below 2n, so the result is below 2n before ``conclude(_:top:_:into:_:)``.
    /// `result` may be `a` or `b`; `t` is scratch of `limbs` + 1 limbs.
    @unsafe @inline(never)
    static func multiply(_ a: UnsafePointer<UInt64>, _ b: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>,
                         _ inverse: UInt64, _ t: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>, finish: RSALimbs.Finish) {
        // Unsafe (throughout): t[0…limbs], and a, b, and n at indices below `limbs`, as each block states.
        unsafe t.update(repeating: 0, count: limbs &+ 1)
        var i = 0
        while i < limbs {
            let b0 = unsafe b[i], b1 = unsafe b[i &+ 1]
            var ca0: UInt64 = 0, ca1: UInt64 = 0, cn0: UInt64 = 0, cn1: UInt64 = 0
            // The first window, t[0…3]: the multipliers m₀ and m₁ from its limbs 0 and 1 as the rows clear them.
            var s0 = unsafe t[0], s1 = unsafe t[1], s2 = unsafe t[2], s3 = unsafe t[3]
            let a0 = unsafe a[0], a1 = unsafe a[1], a2 = unsafe a[2], a3 = unsafe a[3]
            let n0 = unsafe modulus[0], n1 = unsafe modulus[1], n2 = unsafe modulus[2], n3 = unsafe modulus[3]
            row(a0, a1, a2, a3, b0, &ca0, &s0, &s1, &s2, &s3)
            let m0 = s0 &* inverse
            clearingRow(n0, n1, n2, n3, m0, &cn0, s0, &s1, &s2, &s3)
            row(0, a0, a1, a2, b1, &ca1, &s0, &s1, &s2, &s3)
            let m1 = s1 &* inverse
            clearingRow(n0, n1, n2, m1, &cn1, s1, &s2, &s3)
            unsafe t[0] = s2
            unsafe t[1] = s3
            // Windows t[k…k+3] for k = 4, 8, …, limbs − 4, written back two limbs down (to t[k−2…k+1], already read).
            var ap = unsafe a + 4, np = unsafe modulus + 4, tp = unsafe t + 4
            let end = unsafe t + limbs
            while unsafe tp < end {
                var s0 = unsafe tp[0], s1 = unsafe tp[1], s2 = unsafe tp[2], s3 = unsafe tp[3]
                unsafe rows(ap, b0, b1, &ca0, &ca1, &s0, &s1, &s2, &s3)
                unsafe rows(np, m0, m1, &cn0, &cn1, &s0, &s1, &s2, &s3)
                unsafe tp[-2] = s0
                unsafe tp[-1] = s1
                unsafe tp[0] = s2
                unsafe tp[1] = s3
                unsafe ap += 4
                unsafe np += 4
                unsafe tp += 4
            }
            // Limbs `limbs` and `limbs` + 1: the rows' carries, the products a[limbs − 1]·bᵢ₊₁ and n[limbs − 1]·m₁
            // the second rows didn't reach, and t's top limb; written to t[limbs − 2…limbs].
            let (uh, ul) = unsafe a[limbs &- 1].multipliedFullWidth(by: b1)
            let (vh, vl) = unsafe modulus[limbs &- 1].multipliedFullWidth(by: m1)
            var c: UInt64, w0: UInt64, w1: UInt64, w2: UInt64, x0: UInt64, x1: UInt64
            (w0, c) = addWithCarry(ul, ca1, 0)
            w1 = uh &+ c
            (x0, c) = addWithCarry(vl, cn1, 0)
            x1 = vh &+ c
            (w0, c) = addWithCarry(w0, x0, 0)
            (w1, c) = addWithCarry(w1, x1, c)
            w2 = c
            (w0, c) = addWithCarry(w0, ca0, 0)
            (w1, c) = addWithCarry(w1, 0, c)
            w2 &+= c
            (w0, c) = addWithCarry(w0, cn0, 0)
            (w1, c) = addWithCarry(w1, 0, c)
            w2 &+= c
            (w0, c) = addWithCarry(w0, unsafe t[limbs], 0)
            (w1, c) = addWithCarry(w1, 0, c)
            unsafe t[limbs &- 2] = w0
            unsafe t[limbs &- 1] = w1
            unsafe t[limbs] = w2 &+ c
            i &+= 2
        }
        unsafe conclude(t, top: t[limbs], modulus, into: result, finish)
    }

    /// a²·R⁻¹ mod n into `result`, for a below n (or below R, as for a product): the cross products aᵢaⱼ (i < j) once, four rows to a window, then
    /// doubled with the squares aᵢ² added, then ``reduceWide(_:_:_:into:)``: about three quarters of a product's
    /// products. `result` may be `a`; `t` is scratch of 2·`limbs` limbs.
    @unsafe @inline(never)
    static func square(_ a: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ t: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>, finish: RSALimbs.Finish) {
        // Unsafe (throughout): t[0..<2·limbs] and a below `limbs`, as each block states. Every limb of t is written
        // before it's read: the low half zeroed here; the upper half four limbs at a time, t[i+limbs…i+limbs+3] by
        // block i's tail, and read back only by later blocks' windows (block i + 4 onward reaches up to i + limbs + 3).
        unsafe t.update(repeating: 0, count: limbs)
        var i = 0
        while i < limbs {
            // Rows aᵢ…aᵢ₊₃ (row r a limb above row r − 1, as in `rows`), each over the limbs of a above its own.
            let y0 = unsafe a[i], y1 = unsafe a[i &+ 1], y2 = unsafe a[i &+ 2], y3 = unsafe a[i &+ 3]
            var c0: UInt64 = 0, c1: UInt64 = 0, c2: UInt64 = 0, c3: UInt64 = 0
            let more = i &+ 4 < limbs
            // The window t[2i…2i+3]: a[i+1…i+3]·aᵢ, and a[i+2]·aᵢ₊₁.
            var s0 = unsafe t[2 &* i], s1 = unsafe t[2 &* i &+ 1], s2 = unsafe t[2 &* i &+ 2], s3 = unsafe t[2 &* i &+ 3]
            let x1 = unsafe a[i &+ 1], x2 = unsafe a[i &+ 2], x3 = unsafe a[i &+ 3]
            row(0, x1, x2, x3, y0, &c0, &s0, &s1, &s2, &s3)
            row(0, 0, 0, x2, y1, &c1, &s0, &s1, &s2, &s3)
            unsafe t[2 &* i] = s0
            unsafe t[2 &* i &+ 1] = s1
            unsafe t[2 &* i &+ 2] = s2
            unsafe t[2 &* i &+ 3] = s3
            if more {
                // The window t[2i+4…2i+7]: rows 2 and 3 start, without aᵢ₊₂ and aᵢ₊₃ themselves (i + 7 < limbs).
                let w = unsafe t + (2 &* i &+ 4)
                var s0 = unsafe w[0], s1 = unsafe w[1], s2 = unsafe w[2], s3 = unsafe w[3]
                let x4 = unsafe a[i &+ 4], x5 = unsafe a[i &+ 5], x6 = unsafe a[i &+ 6], x7 = unsafe a[i &+ 7]
                row(x4, x5, x6, x7, y0, &c0, &s0, &s1, &s2, &s3)
                row(x3, x4, x5, x6, y1, &c1, &s0, &s1, &s2, &s3)
                row(0, x3, x4, x5, y2, &c2, &s0, &s1, &s2, &s3)
                row(0, 0, 0, x4, y3, &c3, &s0, &s1, &s2, &s3)
                unsafe w[0] = s0
                unsafe w[1] = s1
                unsafe w[2] = s2
                unsafe w[3] = s3
                // Windows t[i+k…i+k+3] for k = i + 8, …, limbs − 4: a[k−3…k+3].
                var ap = unsafe a + (i &+ 8), wp = unsafe t + (2 &* i &+ 8)
                let end = unsafe t + (i &+ limbs)
                while unsafe wp < end {
                    var s0 = unsafe wp[0], s1 = unsafe wp[1], s2 = unsafe wp[2], s3 = unsafe wp[3]
                    unsafe rows(ap, y0, y1, y2, y3, &c0, &c1, &c2, &c3, &s0, &s1, &s2, &s3)
                    unsafe wp[0] = s0
                    unsafe wp[1] = s1
                    unsafe wp[2] = s2
                    unsafe wp[3] = s3
                    unsafe ap += 4
                    unsafe wp += 4
                }
            }
            // t[i+limbs…i+limbs+3], not written yet: the carries, and the rows' products past the last window (the
            // top a[limbs − 3…limbs − 1], fewer of them when these are the last four rows, a[i+2…i+3] being rows
            // themselves). No carry out: the products of a[0…i+3] with a are below 2^(64·(i + limbs + 4)).
            var t0 = c0, t1: UInt64 = 0, t2: UInt64 = 0, t3: UInt64 = 0
            let z1 = unsafe a[limbs &- 3], z2 = unsafe a[limbs &- 2], z3 = unsafe a[limbs &- 1]
            row(z3, 0, 0, 0, y1, &c1, &t0, &t1, &t2, &t3)
            if more {
                row(z2, z3, 0, 0, y2, &c2, &t0, &t1, &t2, &t3)
                row(z1, z2, z3, 0, y3, &c3, &t0, &t1, &t2, &t3)
            } else {
                row(0, z3, 0, 0, y2, &c2, &t0, &t1, &t2, &t3)
            }
            unsafe t[i &+ limbs] = t0
            unsafe t[i &+ limbs &+ 1] = t1
            unsafe t[i &+ limbs &+ 2] = t2
            unsafe t[i &+ limbs &+ 3] = t3
            i &+= 4
        }
        // Doubled, with aₖ² added at 2k: one carry chain over t, the bit shifted out of each limb into the next. The
        // carry and bit out of the top are 0 (a² < 2^(128·limbs)).
        var carry: UInt64 = 0, shifted: UInt64 = 0
        var k = 0
        while k < limbs {
            for index in k..<(k &+ 4) {
                let (h, l) = unsafe a[index].multipliedFullWidth(by: a[index])
                let x0 = unsafe t[2 &* index], x1 = unsafe t[2 &* index &+ 1]
                let d0 = x0 &<< 1 | shifted, d1 = x1 &<< 1 | x0 &>> 63
                shifted = x1 &>> 63
                unsafe (t[2 &* index], carry) = addWithCarry(d0, l, carry)
                unsafe (t[2 &* index &+ 1], carry) = addWithCarry(d1, h, carry)
            }
            k &+= 4
        }
        unsafe reduceWide(t, modulus, inverse, into: result, finish: finish)
    }

    /// y·R⁻¹ mod n into `result`, for y below n: Montgomery's reduction alone, out of Montgomery form.
    /// `result` may be `y`; `t` is scratch of 2·`limbs` limbs.
    @unsafe @inline(never)
    static func reduce(_ y: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ t: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>, finish: RSALimbs.Finish) {
        // Unsafe: t's 2·limbs limbs, y's `limbs`.
        unsafe t.update(from: y, count: limbs)
        unsafe (t + limbs).update(repeating: 0, count: limbs)
        unsafe reduceWide(t, modulus, inverse, into: result, finish: finish)
    }

    /// t·R⁻¹ mod n into `result`, for t (2·`limbs` limbs) below n·R: Montgomery's reduction in place, four limbs a
    /// pass. Each pass's first window chooses m₀…m₃ as its rows clear t's four low limbs; its last window takes the
    /// rows' carries and the products past it, and leaves its carry out (a few units) for the next pass's last window,
    /// four limbs up. The value left in t's upper half and that carry is below 2n (below n + R for any t of that size, which
    /// `withinLimbs` takes).
    @unsafe @inline(__always)
    static func reduceWide(_ t: UnsafeMutablePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                           into result: UnsafeMutablePointer<UInt64>, finish: RSALimbs.Finish) {
        // Unsafe (throughout): t[0..<2·limbs] and n below `limbs`; each pass reads and writes t[i…i+limbs+3], with
        // i + limbs + 3 < 2·limbs.
        var e: UInt64 = 0
        var i = 0
        while i < limbs {
            let w = unsafe t + i
            var c0: UInt64 = 0, c1: UInt64 = 0, c2: UInt64 = 0, c3: UInt64 = 0
            var s0 = unsafe w[0], s1 = unsafe w[1], s2 = unsafe w[2], s3 = unsafe w[3]
            let n0 = unsafe modulus[0], n1 = unsafe modulus[1], n2 = unsafe modulus[2], n3 = unsafe modulus[3]
            let m0 = s0 &* inverse
            clearingRow(n0, n1, n2, n3, m0, &c0, s0, &s1, &s2, &s3)
            let m1 = s1 &* inverse
            clearingRow(n0, n1, n2, m1, &c1, s1, &s2, &s3)
            let m2 = s2 &* inverse
            clearingRow(n0, n1, m2, &c2, s2, &s3)
            let m3 = s3 &* inverse
            // The last row clears the window's top limb: what's left is n₀·m₃'s high limb and the carry.
            c3 = n0.multipliedFullWidth(by: m3).high &+ carryOfClearing(s3)
            // Windows w[k…k+3] for k = 4, …, limbs − 4 (their limbs 0 now, not written back).
            var np = unsafe modulus + 4, wp = unsafe w + 4
            let end = unsafe w + limbs
            while unsafe wp < end {
                var s0 = unsafe wp[0], s1 = unsafe wp[1], s2 = unsafe wp[2], s3 = unsafe wp[3]
                unsafe rows(np, m0, m1, m2, m3, &c0, &c1, &c2, &c3, &s0, &s1, &s2, &s3)
                unsafe wp[0] = s0
                unsafe wp[1] = s1
                unsafe wp[2] = s2
                unsafe wp[3] = s3
                unsafe np += 4
                unsafe wp += 4
            }
            // w[limbs…limbs+3]: rows 1–3's last products, the carries, and the last pass's carry out.
            let z1 = unsafe modulus[limbs &- 3], z2 = unsafe modulus[limbs &- 2], z3 = unsafe modulus[limbs &- 1]
            var t0 = unsafe w[limbs], t1 = unsafe w[limbs &+ 1], t2 = unsafe w[limbs &+ 2], t3 = unsafe w[limbs &+ 3]
            row(z3, 0, 0, 0, m1, &c1, &t0, &t1, &t2, &t3)
            row(z2, z3, 0, 0, m2, &c2, &t0, &t1, &t2, &t3)
            row(z1, z2, z3, 0, m3, &c3, &t0, &t1, &t2, &t3)
            var c: UInt64
            (t0, c) = addWithCarry(t0, c0, 0)
            (t1, c) = addWithCarry(t1, 0, c)
            (t2, c) = addWithCarry(t2, 0, c)
            (t3, c) = addWithCarry(t3, 0, c)
            var top = c &+ c1 &+ c2 &+ c3
            (t0, c) = addWithCarry(t0, e, 0)
            (t1, c) = addWithCarry(t1, 0, c)
            (t2, c) = addWithCarry(t2, 0, c)
            (t3, c) = addWithCarry(t3, 0, c)
            top &+= c
            unsafe w[limbs] = t0
            unsafe w[limbs &+ 1] = t1
            unsafe w[limbs &+ 2] = t2
            unsafe w[limbs &+ 3] = t3
            e = top
            i &+= 4
        }
        unsafe conclude(t + limbs, top: e, modulus, into: result, finish)
    }

    /// x^exponent, out of Montgomery form, into `accumulator`, for base = xR and `plain` = x, and an odd exponent of at
    /// least 3: left to right a bit at a time in Montgomery form, x^(exponent − 1)·R before the last bit, whose product
    /// with the plain x (Montgomery's, times R⁻¹) leaves the domain: no reduction after it (3% of a verification).
    /// `t` is scratch of 2·`limbs` limbs. It branches on the exponent, which is public; on x only as `finish` does (which gives values below n).
    @unsafe @inline(__always)
    static func power(_ base: UnsafePointer<UInt64>, plain: UnsafePointer<UInt64>, _ exponent: UInt64, _ modulus: UnsafePointer<UInt64>,
                      _ inverse: UInt64, _ t: UnsafeMutablePointer<UInt64>, into accumulator: UnsafeMutablePointer<UInt64>, finish: RSALimbs.Finish) {
        // Unsafe (throughout): distinct workspace blocks of `limbs` limbs (`t` two of them); the products read their
        // operands before writing their result, so the accumulator is both.
        unsafe accumulator.update(from: base, count: limbs)
        var bit = 62 &- exponent.leadingZeroBitCount
        while bit >= 1 {
            unsafe square(accumulator, modulus, inverse, t, into: accumulator, finish: finish)
            if (exponent &>> UInt64(bit)) & 1 == 1 {
                unsafe multiply(accumulator, base, modulus, inverse, t, into: accumulator, finish: finish)
            }
            bit &-= 1
        }
        // Bit 0, set (the exponent is odd).
        unsafe square(accumulator, modulus, inverse, t, into: accumulator, finish: finish)
        unsafe multiply(accumulator, plain, modulus, inverse, t, into: accumulator, finish: finish)
    }

    /// x·R mod n in place, R = 2^(64·limbs), for x below n: Montgomery form by long division, x·2⁶⁴ mod n `limbs`
    /// times, instead of a Montgomery product with R² mod n (which a key would have to compute when made, about a
    /// third of a verification, or keep per key: BoringSSL computes it at the first verification and caches it).
    /// Variable time: for public values (signatures) only.
    ///
    /// n is normalized (shifted left until its top limb's top bit is set, into `normalized`) and x with it, so each
    /// step's quotient digit is estimated from the top two limbs by a 2-by-1 division with n's top limb's reciprocal
    /// (Möller and Granlund, "Improved division by invariant integers", algorithm 4: arm64 has no 128-by-64 division),
    /// refined with the third (Knuth's D3, which leaves it at most one too big), then x·2⁶⁴ − q·n′ in one pass, four
    /// limbs at a time, with n′ added back in the rare case it went negative. `x` and `normalized` are blocks of
    /// `limbs` limbs whose limbs from m on are 0; n has `m` significant limbs (at least 16). The passes run over m
    /// rounded up to a multiple of 4 (n′'s limbs there are 0, and so are x's after each step, the remainder being
    /// below n′).
    @unsafe @inline(never)
    static func toMontgomery(_ x: UnsafeMutablePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, significant m: Int,
                             normalized: UnsafeMutablePointer<UInt64>) {
        // Unsafe (throughout): indices below m4 ≤ limbs, in blocks of `limbs` limbs.
        let m4 = (m &+ 3) & ~3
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
            // x·2⁶⁴ − q·n′, four limbs at a time: q·n′[j…j+3] (plus the last block's top limb) as in `row`, subtracted
            // from the dividend's limbs j…j+3, x[j−1…j+2] (x[−1] = 0), the old x[j+3] kept in `previous` for the next.
            var previous: UInt64 = 0, productCarry: UInt64 = 0, borrow: UInt64 = 0
            var j = 0
            while j < m4 {
                let n0 = unsafe normalized[j], n1 = unsafe normalized[j &+ 1]
                let n2 = unsafe normalized[j &+ 2], n3 = unsafe normalized[j &+ 3]
                let x0 = unsafe x[j], x1 = unsafe x[j &+ 1], x2 = unsafe x[j &+ 2], x3 = unsafe x[j &+ 3]
                let (h0, l0) = n0.multipliedFullWidth(by: q), (h1, l1) = n1.multipliedFullWidth(by: q)
                let (h2, l2) = n2.multipliedFullWidth(by: q), (h3, l3) = n3.multipliedFullWidth(by: q)
                var c: UInt64
                let p0: UInt64, p1: UInt64, p2: UInt64, p3: UInt64
                (p0, c) = addWithCarry(l0, productCarry, 0)
                (p1, c) = addWithCarry(l1, h0, c)
                (p2, c) = addWithCarry(l2, h1, c)
                (p3, c) = addWithCarry(l3, h2, c)
                productCarry = h3 &+ c
                unsafe (x[j], borrow) = subtractWithBorrow(previous, p0, borrow)
                unsafe (x[j &+ 1], borrow) = subtractWithBorrow(x0, p1, borrow)
                unsafe (x[j &+ 2], borrow) = subtractWithBorrow(x1, p2, borrow)
                unsafe (x[j &+ 3], borrow) = subtractWithBorrow(x2, p3, borrow)
                previous = x3
                j &+= 4
            }
            if subtractWithBorrow(previous, productCarry, borrow).borrow != 0 {
                // q was one too big: n′ back (the carry out of the top dropped: the value is below n′ again).
                var carry: UInt64 = 0
                for j in 0..<m4 {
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
        RSALimbs.write(result, byteCount: key.modulusByteCount, into: &output)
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
            // Unsafe (throughout): blocks of the workspace, indices below `limbs` (the products' scratch `t`, blocks 4
            // and 5, below 2·limbs).
            let n = unsafe UnsafePointer(workspace)
            let base = unsafe workspace + limbs, x = unsafe workspace + 2 &* limbs, factor = unsafe workspace + 3 &* limbs
            let t = unsafe workspace + 4 &* limbs
            for index in 0..<limbs {
                unsafe base[index] = s[index]
            }
            guard unsafe isBelow(base, n) else { return nil }
            // sR (by division, `factor` holding the normalized n), then s^e (the last product with the plain s, put in
            // `factor` once the division is done with it).
            unsafe toMontgomery(base, n, significant: significant, normalized: factor)
            for index in 0..<limbs {
                unsafe factor[index] = s[index]
            }
            unsafe power(base, plain: factor, exponent, n, inverse, t, into: x, finish: .variableTime)
            var value = Limbs(repeating: 0)
            for index in 0..<limbs {
                value[index] = unsafe x[index]
            }
            return value
        }
    }
}
