public import Bytes

// RSA private keys and signing (RFC 8017: RSASSA-PKCS1-v1_5, 8.2.1, and RSASSA-PSS, 8.1.1), for TLS client
// certificates. Keys come as PKCS #1 RSAPrivateKey or PKCS #8 PrivateKeyInfo, with moduli of 2048 to 4096 bits whose
// primes each fit half the modulus' limbs (16, 24, or 32).
//
// Signing works modulo each prime (CRT) with the same Montgomery products verification uses, in their constant-time
// form (`RSALimbs.Finish`: the final subtraction under a mask, and only of a value past the limbs, since the next
// product takes any operand its limbs hold; the last reduction gives a value below the prime), and a fixed-window
// exponentiation: 5-bit windows over every bit the prime's limbs hold (not the exponent's length), five squares and one
// product a window, the window's power read by visiting all 32 entries of the table under masks (`readTable`; 6-bit
// windows double that read: 3% more cycles a signature at 2048 bits, 0.1% fewer at 4096). No blinding: nothing branches
// on or indexes by a secret. The result is checked against the public key (s^e = m) before it's returned, so
// that a fault in the arithmetic (Boneh, DeMillo, and Lipton's attack on CRT) can't leak a prime.
//
// What isn't constant-time: parsing a key (its checks say only whether it's well formed), and the encodings, which
// handle the public digest and salt.

public extension RSA {
    /// An RSA private key: its public key, the primes p and q, and the CRT exponents.
    ///
    /// ```swift
    /// let key = try RSA.PrivateKey(derRepresentation: der)       // PKCS #1 or PKCS #8
    /// let signature = try key.pssSignature(for: message, parameters: .init(digestAlgorithm: .sha256))
    /// let message = try key.decrypt(ciphertext, padding: .oaep(hash: .sha256))
    /// ```
    ///
    /// Moduli of 2048 to 4096 bits, two primes of at most half the modulus' 64-bit limbs each.
    ///
    /// Copies share one allocation for what's secret, cleared when the last goes; what reading a key or signing leaves on the stack is cleared too.
    struct PrivateKey: Sendable {
        /// The primes and what's computed from them.
        struct Secret: BitwiseCopyable {
            /// p, q, dp, dq, qinv (q⁻¹ mod p), R² mod p and R² mod q (R = 2^(64·primeLimbCount)), least significant limb
            /// first.
            let p: InlineArray<32, UInt64>
            let q: InlineArray<32, UInt64>
            let dp: InlineArray<32, UInt64>
            let dq: InlineArray<32, UInt64>
            let qInverse: InlineArray<32, UInt64>
            let pRSquared: InlineArray<32, UInt64>
            let qRSquared: InlineArray<32, UInt64>
            /// −p⁻¹ and −q⁻¹ mod 2⁶⁴.
            let pNegativeInverse: UInt64
            let qNegativeInverse: UInt64
            /// SHA-256 of d, in as many bytes as the modulus: what PKCS #1 v1.5's implicit rejection makes its messages from.
            let exponentDigest: InlineArray<32, UInt8>
        }

        /// (n, e).
        public let publicKey: PublicKey
        /// p's and q's limbs: 16, 24, or 32.
        let primeLimbCount: Int
        let secret: SecretBox<Secret>

        /// A key from DER: PKCS #1's RSAPrivateKey, or PKCS #8's PrivateKeyInfo naming `rsaEncryption`.
        ///
        /// - Parameter der: The DER, and nothing after it.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm, a multi-prime key, or values that don't make
        ///   a key this type supports (p·q ≠ n, exponents out of range, primes too large).
        public init(derRepresentation der: RawSpan) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in try Self.read(der) }
        }

        /// The key in `der`. What this leaves on the stack is its caller's to clear.
        private static func read(_ der: RawSpan) throws(BytesError) -> Self {
            try parseDER(der, .sequence) { sequence throws(BytesError) in
                let version = try sequence.readASN1SmallInteger()
                if sequence.nextASN1Tag == .integer {
                    guard version == 0 else { throw .invalidValue }
                    return try Self(integers: &sequence)
                }
                // PKCS #8: the algorithm, then the RSAPrivateKey in an OCTET STRING.
                guard version == 0 || version == 1 else { throw .invalidValue }
                try sequence.readASN1(.sequence) { algorithm throws(BytesError) in
                    guard try ASN1ObjectIdentifier.rsaEncryption.matches(algorithm.readASN1Contents(.objectIdentifier)),
                          try algorithm.readASN1Contents(.null).byteCount == 0 else { throw .invalidValue }
                }
                // (PKCS #1 only: a key in a key in a key would go as deep as the file says.)
                let key = try parseDER(sequence.readASN1Contents(.octetString), .sequence) { values throws(BytesError) in
                    guard try values.readASN1SmallInteger() == 0 else { throw .invalidValue }
                    return try Self(integers: &values)
                }
                // Attributes ([0]) and a public key ([1], OneAsymmetricKey's) may follow; they don't change the key.
                for (number, constructed) in [(UInt8(0), true), (UInt8(1), false)] where sequence.nextASN1Tag == .contextSpecific(number, constructed: constructed) {
                    _ = try sequence.readASN1Contents(.contextSpecific(number, constructed: constructed))
                }
                return key
            }
        }

        /// A key from PEM: "RSA PRIVATE KEY" (PKCS #1) or "PRIVATE KEY" (PKCS #8).
        ///
        /// - Parameter pem: The PEM text.
        /// - Throws: What ``PEM`` and ``init(derRepresentation:)`` throw.
        public init(pemRepresentation pem: String) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in
                try PEM.withSecret(pem, label: "RSA PRIVATE KEY", or: "PRIVATE KEY") { der, _ throws(BytesError) in try Self.read(der) }
            }
        }

        /// RSAPrivateKey's integers after the version: n, e, d, p, q, dp, dq, qinv.
        private init(integers values: inout AlignedBytesReader) throws(BytesError) {
            let n = try values.readASN1UnsignedInteger()
            let e = try values.readASN1UnsignedInteger()
            let d = try values.readASN1UnsignedInteger() // Only its digest is kept: the CRT values are used instead.
            let p = try values.readASN1UnsignedInteger()
            let q = try values.readASN1UnsignedInteger()
            let dp = try values.readASN1UnsignedInteger()
            let dq = try values.readASN1UnsignedInteger()
            let qinv = try values.readASN1UnsignedInteger()
            try values.expectEnd()
            let publicKey = try PublicKey(modulus: n, publicExponent: e)
            guard publicKey.modulusBitCount >= 2048, !publicKey.isPSSOnly else { throw .invalidValue }
            let half = publicKey.limbCount &>> 1
            func limbs(_ value: RawSpan) throws(BytesError) -> InlineArray<32, UInt64> {
                var start = 0
                while start < value.byteCount, value.byte(at: start) == 0 {
                    start &+= 1
                }
                guard value.byteCount &- start <= half &* 8 else { throw .invalidValue }
                return RSALimbs.read(bigEndian: value.extracting(droppingFirst: start))
            }
            let pLimbs = try limbs(p), qLimbs = try limbs(q)
            let dpLimbs = try limbs(dp), dqLimbs = try limbs(dq), qinvLimbs = try limbs(qinv)
            // Odd primes, exponents and q⁻¹ below their primes, and p·q = n.
            guard pLimbs[0] & 1 == 1, qLimbs[0] & 1 == 1, RSAPrimeArithmetic.isBelow(dpLimbs, pLimbs, half),
                  RSAPrimeArithmetic.isBelow(dqLimbs, qLimbs, half), RSAPrimeArithmetic.isBelow(qinvLimbs, pLimbs, half),
                  RSAPrimeArithmetic.equal(RSAPrimeArithmetic.product(pLimbs, qLimbs, half), publicKey.modulus) else { throw .invalidValue }
            self.publicKey = publicKey
            primeLimbCount = half
            secret = try SecretBox(Secret(
                p: pLimbs, q: qLimbs, dp: dpLimbs, dq: dqLimbs, qInverse: qinvLimbs, pRSquared: RSAPrimeArithmetic.rSquared(pLimbs, half),
                qRSquared: RSAPrimeArithmetic.rSquared(qLimbs, half), pNegativeInverse: RSALimbs.negativeInverse(pLimbs[0]),
                qNegativeInverse: RSALimbs.negativeInverse(qLimbs[0]), exponentDigest: Self.digest(ofExponent: d, byteCount: publicKey.modulusByteCount)
            ))
        }

        /// SHA-256 of d, big-endian in `byteCount` bytes.
        private static func digest(ofExponent d: RawSpan, byteCount: Int) throws(BytesError) -> InlineArray<32, UInt8> {
            var start = 0
            while start < d.byteCount, d.byte(at: start) == 0 {
                start &+= 1
            }
            let count = d.byteCount &- start
            guard count <= byteCount else { throw .invalidValue }
            var padded = InlineArray<512, UInt8>(repeating: 0)
            defer { secureZero(&padded) }
            for index in 0..<count {
                padded[byteCount &- count &+ index] = d.byte(at: start &+ index)
            }
            let digest = HashAlgorithm.sha256.hash(padded.span.bytes.extracting(first: byteCount))
            return inlineBytes { $0.copyBytes(from: digest.bytes, toByteOffset: 0) }
        }

        /// The RSASSA-PKCS1-v1_5 signature (RFC 8017, 8.2.1) of a message whose digest is `digest`.
        ///
        /// - Parameters:
        ///   - digest: The message's digest, ``RSA/DigestAlgorithm/digestByteCount`` bytes.
        ///   - digestAlgorithm: The hash that made it.
        /// - Returns: The signature, the modulus' byte count.
        /// - Throws: ``BytesError/invalidValue`` for a digest of the wrong length, or a result that fails the check
        ///   against the public key (a fault).
        public func signature(digest: RawSpan, digestAlgorithm: DigestAlgorithm) throws(BytesError) -> [UInt8] {
            guard let encoded = publicKey.pkcs1Encoding(digest: digest, digestAlgorithm: digestAlgorithm) else { throw .invalidValue }
            return try sign(encoded.span.bytes.extracting(first: publicKey.modulusByteCount))
        }

        /// The RSASSA-PKCS1-v1_5 signature of `message`, hashed with `digestAlgorithm`.
        ///
        /// - Throws: As ``signature(digest:digestAlgorithm:)``.
        public func signature(for message: RawSpan, digestAlgorithm: DigestAlgorithm) throws(BytesError) -> [UInt8] {
            var digest = InlineArray<64, UInt8>(repeating: 0)
            digestAlgorithm.hash(message, into: &digest)
            return try signature(digest: digest.span.bytes.extracting(first: digestAlgorithm.digestByteCount), digestAlgorithm: digestAlgorithm)
        }

        /// The RSASSA-PSS signature (RFC 8017, 8.1.1) of a message whose digest is `digest`, with a random salt of
        /// `parameters.saltByteCount` bytes.
        ///
        /// - Parameters:
        ///   - digest: The message's digest, with `parameters.digestAlgorithm`.
        ///   - parameters: The hash, MGF1's hash, and the salt's length.
        /// - Returns: The signature, the modulus' byte count.
        /// - Throws: ``BytesError/invalidValue`` for a digest of the wrong length, a salt too long for the modulus, or
        ///   a fault.
        public func pssSignature(digest: RawSpan, parameters: PSSParameters) throws(BytesError) -> [UInt8] {
            guard parameters.saltByteCount >= 0, parameters.saltByteCount <= 512 else { throw .invalidValue }
            var salt = InlineArray<512, UInt8>(repeating: 0)
            var generator = SystemGenerator()
            randomFill(&salt, count: (parameters.saltByteCount &+ 7) & ~7, using: &generator)
            return try pssSignature(digest: digest, parameters: parameters, salt: salt.span.bytes.extracting(first: parameters.saltByteCount))
        }

        /// The RSASSA-PSS signature of `message`, hashed with `parameters.digestAlgorithm`, with a random salt.
        ///
        /// - Throws: As ``pssSignature(digest:parameters:)``.
        public func pssSignature(for message: RawSpan, parameters: PSSParameters) throws(BytesError) -> [UInt8] {
            var digest = InlineArray<64, UInt8>(repeating: 0)
            parameters.digestAlgorithm.hash(message, into: &digest)
            return try pssSignature(digest: digest.span.bytes.extracting(first: parameters.digestAlgorithm.digestByteCount), parameters: parameters)
        }

        /// ``pssSignature(digest:parameters:)`` with a given salt (its length is the salt length): for known-answer
        /// tests.
        package func pssSignature(digest: RawSpan, parameters: PSSParameters, salt: RawSpan) throws(BytesError) -> [UInt8] {
            let hashCount = parameters.digestAlgorithm.digestByteCount, saltCount = salt.byteCount
            let k = publicKey.modulusByteCount
            let emBits = publicKey.modulusBitCount &- 1
            let emLength = (emBits &+ 7) &>> 3
            guard digest.byteCount == hashCount, emLength >= hashCount &+ saltCount &+ 2 else { throw .invalidValue }
            // H = Hash(0x00 × 8 ‖ mHash ‖ salt).
            var prime = InlineArray<584, UInt8>(repeating: 0)
            for index in 0..<hashCount {
                prime[8 &+ index] = digest.byte(at: index)
            }
            for index in 0..<saltCount {
                prime[8 &+ hashCount &+ index] = salt.byte(at: index)
            }
            var h = InlineArray<64, UInt8>(repeating: 0)
            parameters.digestAlgorithm.hash(prime.span.bytes.extracting(first: 8 &+ hashCount &+ saltCount), into: &h)
            // EM (right-aligned in k bytes) = maskedDB ‖ H ‖ 0xBC, DB = PS ‖ 0x01 ‖ salt.
            var em = InlineArray<512, UInt8>(repeating: 0)
            let start = k &- emLength
            let dbLength = emLength &- hashCount &- 1
            em[start &+ dbLength &- saltCount &- 1] = 0x01
            for index in 0..<saltCount {
                em[start &+ dbLength &- saltCount &+ index] = salt.byte(at: index)
            }
            for index in 0..<hashCount {
                em[start &+ dbLength &+ index] = h[index]
            }
            RSA.applyMGF1(parameters.maskDigestAlgorithm, seed: h.span.bytes.extracting(first: hashCount), to: &em, start: start, count: dbLength)
            em[start] &= UInt8(0xFF) &>> UInt8(8 &* emLength &- emBits)
            em[start &+ emLength &- 1] = 0xBC
            return try sign(em.span.bytes.extracting(first: k))
        }

        /// m^d mod n for the encoded message m (k bytes, below n), checked against the public key.
        func sign(_ encoded: RawSpan) throws(BytesError) -> [UInt8] {
            // (A faulty result among what's left on the stack: with a good one, or alone, it gives a prime away. The powers' tables and the copies of the
            // primes beside them take more of it than other operations: 62 KB, `SecretScan` says.)
            try erasingDeadStack(depth: 80 << 10) { () throws(BytesError) in try signed(encoded) }
        }

        /// m^d mod n for m below n: a signature, or a decrypted block. Its caller checks it against the public key, and clears the stack
        /// (``sign(_:)``, ``decrypt(_:padding:)``).
        @inline(__always)
        func privateOperation(_ m: InlineArray<64, UInt64>) -> InlineArray<64, UInt64> {
            withDataIndependentTiming {
                switch primeLimbCount {
                case 16: RSAModulus<16>.crt(m, secret.value)
                case 24: RSAModulus<24>.crt(m, secret.value)
                default: RSAModulus<32>.crt(m, secret.value)
                }
            }
        }

        private func signed(_ encoded: RawSpan) throws(BytesError) -> [UInt8] {
            let s = privateOperation(RSALimbs.read(bigEndian: encoded))
            let k = publicKey.modulusByteCount
            var signature = [UInt8](repeating: 0, count: k)
            for index in 0..<k {
                let fromEnd = k &- 1 &- index
                signature[index] = UInt8(truncatingIfNeeded: s[fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
            }
            // s^e must give m back (a fault in the arithmetic would otherwise leak a prime).
            guard let check = publicKey.publicOperation(signature.span.bytes) else { throw .invalidValue }
            var difference: UInt8 = 0
            for index in 0..<k {
                difference |= check[index] ^ encoded.byte(at: index)
            }
            guard difference == 0 else {
                secureZero(&signature)
                throw .invalidValue
            }
            return signature
        }
    }
}

extension RSA.PublicKey {
    /// EMSA-PKCS1-v1_5's encoding of `digest` in ``modulusByteCount`` bytes (00 01 FF … FF 00 ‖ DigestInfo), or nil
    /// for a digest of the wrong length or a modulus too short for it.
    @inline(__always)
    func pkcs1Encoding(digest: RawSpan, digestAlgorithm: RSA.DigestAlgorithm) -> InlineArray<512, UInt8>? {
        RSA.pkcs1Encoding(byteCount: modulusByteCount, digest: digest, digestAlgorithm: digestAlgorithm)
    }
}

extension RSA {
    /// The same in the first `k` bytes, for a key of any size: k is at most `n`.
    @inline(__always)
    static func pkcs1Encoding<let n: Int>(byteCount k: Int, digest: RawSpan, digestAlgorithm: DigestAlgorithm) -> InlineArray<n, UInt8>? {
        let (prefix, prefixCount) = digestAlgorithm.digestInfoPrefix
        let digestCount = digestAlgorithm.digestByteCount
        let encodedCount = prefixCount &+ digestCount
        guard digest.byteCount == digestCount, k >= encodedCount &+ 11 else { return nil }
        var expected = InlineArray<n, UInt8>(repeating: 0xFF)
        expected[0] = 0
        expected[1] = 1
        let prefixStart = k &- encodedCount
        expected[prefixStart &- 1] = 0
        for index in 0..<prefixCount {
            expected[prefixStart &+ index] = prefix[index]
        }
        for index in 0..<digestCount {
            expected[prefixStart &+ prefixCount &+ index] = digest.byte(at: index)
        }
        return expected
    }
}

/// Arithmetic on whole primes. `product` is part of signing, and `rSquared` handles a secret prime: both constant-time.
enum RSAPrimeArithmetic {
    /// Whether two 64-limb values are equal.
    static func equal(_ a: InlineArray<64, UInt64>, _ b: InlineArray<64, UInt64>) -> Bool {
        var bits: UInt64 = 0
        for index in 0..<64 {
            bits |= a[index] ^ b[index]
        }
        return bits == 0
    }

    /// Whether a < b over the first `count` limbs.
    static func isBelow<let n: Int>(_ a: InlineArray<n, UInt64>, _ b: InlineArray<n, UInt64>, _ count: Int) -> Bool {
        var borrow: UInt64 = 0
        for index in 0..<count {
            borrow = borrowOut(a[index], b[index], borrow)
        }
        return borrow == 1
    }

    /// a·b for `count`-limb a and b, in 64 limbs (2·`count` used).
    static func product(_ a: InlineArray<32, UInt64>, _ b: InlineArray<32, UInt64>, _ count: Int) -> InlineArray<64, UInt64> {
        var t = InlineArray<64, UInt64>(repeating: 0)
        for i in 0..<count {
            var carry: UInt64 = 0
            for j in 0..<count {
                (carry, t[i &+ j]) = multiplyAdd(a[i], b[j], t[i &+ j], carry)
            }
            t[i &+ count] = carry
        }
        return t
    }

    /// R² mod m, R = 2^(64·count), for odd m of `count` limbs: 1 doubled 128·count times, each doubling followed by a
    /// subtraction of m under a mask (constant time: m is a secret prime).
    static func rSquared(_ m: InlineArray<32, UInt64>, _ count: Int) -> InlineArray<32, UInt64> {
        var x = InlineArray<32, UInt64>(repeating: 0)
        x[0] = 1
        for _ in 0..<(128 &* count) {
            var top: UInt64 = 0
            for index in 0..<count {
                let word = x[index]
                x[index] = word &<< 1 | top
                top = word &>> 63
            }
            // 2x < 2m: subtract m when 2x ≥ m (a carry out, or no borrow).
            var borrow: UInt64 = 0
            for index in 0..<count {
                borrow = borrowOut(x[index], m[index], borrow)
            }
            let mask = (0 &- top) | (0 &- (borrow ^ 1))
            var second: UInt64 = 0
            for index in 0..<count {
                (x[index], second) = subtractWithBorrow(x[index], m[index] & mask, second)
            }
        }
        return x
    }
}

package extension RSALimbs {
    /// value^dp mod p and value^dq mod q, for p and q odd with as many limbs (16, 24, or 32) and `value` (twice as many) below p · 2^(64 · limbs) and q times that: in lanes,
    /// where the build has them, or one after the other in the general registers. For the tests.
    static func powers(inLanes: Bool, of value: [UInt64], p: [UInt64], q: [UInt64], dp: [UInt64], dq: [UInt64]) -> [[UInt64]] {
        func limbs(_ words: [UInt64]) -> InlineArray<32, UInt64> { InlineArray { $0 < words.count ? words[$0] : 0 } }
        let count = p.count, wide = InlineArray<64, UInt64> { $0 < value.count ? value[$0] : 0 }
        let key = RSA.PrivateKey.Secret(
            p: limbs(p), q: limbs(q), dp: limbs(dp), dq: limbs(dq), qInverse: limbs([]), pRSquared: RSAPrimeArithmetic.rSquared(limbs(p), count),
            qRSquared: RSAPrimeArithmetic.rSquared(limbs(q), count), pNegativeInverse: negativeInverse(p[0]), qNegativeInverse: negativeInverse(q[0]),
            exponentDigest: InlineArray(repeating: 0)
        )
        var sp = InlineArray<32, UInt64>(repeating: 0), sq = sp
        switch count {
        case 16: RSAModulus<16>.powers(wide, key, inLanes: inLanes, &sp, &sq)
        case 24: RSAModulus<24>.powers(wide, key, inLanes: inLanes, &sp, &sq)
        default: RSAModulus<32>.powers(wide, key, inLanes: inLanes, &sp, &sq)
        }
        return [(0..<count).map { sp[$0] }, (0..<count).map { sq[$0] }]
    }
}

extension RSAModulus {
    /// The signature m^d mod n by CRT, for a prime size of `limbs` limbs (n of 2·`limbs`): sp = m^dp mod p, sq = m^dq
    /// mod q, h = qinv·(sp − sq) mod p, s = sq + q·h. Constant time.
    static func crt(_ m: InlineArray<64, UInt64>, _ key: RSA.PrivateKey.Secret) -> InlineArray<64, UInt64> {
        var sp = InlineArray<32, UInt64>(repeating: 0), sq = InlineArray<32, UInt64>(repeating: 0)
        var wide = InlineArray<64, UInt64>(repeating: 0)
        for index in 0..<(2 &* limbs) {
            wide[index] = m[index]
        }
        powers(wide, key, inLanes: true, &sp, &sq)
        // sq mod p, as a product with 1 (sq may be above p: `multiplyMod` takes any a its limbs hold).
        var one = InlineArray<32, UInt64>(repeating: 0)
        one[0] = 1
        var sqModP = multiplyMod(sq, one, key)
        // sp − sq mod p, p added back under a mask.
        var difference = sp
        var borrow: UInt64 = 0
        for index in 0..<limbs {
            (difference[index], borrow) = subtractWithBorrow(sp[index], sqModP[index], borrow)
        }
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        for index in 0..<limbs {
            (difference[index], carry) = addWithCarry(difference[index], key.p[index] & mask, carry)
        }
        var h = multiplyMod(difference, key.qInverse, key)
        // s = sq + q·h, below n.
        var s = RSAPrimeArithmetic.product(key.q, h, limbs)
        carry = 0
        for index in 0..<(2 &* limbs) {
            (s[index], carry) = addWithCarry(s[index], index < limbs ? sq[index] : 0, carry)
        }
        secureZero(&sp)
        secureZero(&sq)
        secureZero(&sqModP)
        secureZero(&difference)
        secureZero(&h)
        return s
    }

    /// value^dp mod p and value^dq mod q, for `value` below p·R and q·R (2·`limbs` limbs): at once in the vector registers, where there are any. Constant time.
    @inline(__always)
    static func powers(
        _ value: InlineArray<64, UInt64>, _ key: RSA.PrivateKey.Secret, inLanes: Bool, _ sp: inout InlineArray<32, UInt64>, _ sq: inout InlineArray<32, UInt64>
    ) {
        #if HardwareCrypto && arch(arm64) && !Portable
        if inLanes {
            powersInLanes(value, key, &sp, &sq)
            return
        }
        #endif
        privatePower(value, prime: key.p, inverse: key.pNegativeInverse, rSquared: key.pRSquared, exponent: key.dp, into: &sp)
        privatePower(value, prime: key.q, inverse: key.qNegativeInverse, rSquared: key.qRSquared, exponent: key.dq, into: &sq)
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// value^dp mod p and value^dq mod q at once (RSALanes.swift), for `value` below p·R and q·R (2·`limbs` limbs). Constant time.
    static func powersInLanes(
        _ value: InlineArray<64, UInt64>, _ key: RSA.PrivateKey.Secret, _ sp: inout InlineArray<32, UInt64>, _ sq: inout InlineArray<32, UInt64>
    ) {
        // Limbs of 29 bits where 40 of them have room for a prime of 1,024 bits, four limbs, and 20 bits more; a multiple of 4 limbs of 28 for the longer ones.
        let count = limbs == 16 ? 40 : limbs == 24 ? 60 : 80, bits = limbs == 16 ? 29 : 28
        var p = laneModulus(value, prime: key.p, inverse: key.pNegativeInverse, rSquared: key.pRSquared, exponent: key.dp, count: count, bits: bits)
        var q = laneModulus(value, prime: key.q, inverse: key.qNegativeInverse, rSquared: key.qRSquared, exponent: key.dq, count: count, bits: bits)
        switch limbs {
        case 16: RSALanes<40, 29>.powers(&p, &q, words: limbs)
        case 24: RSALanes<60, 28>.powers(&p, &q, words: limbs)
        default: RSALanes<80, 28>.powers(&p, &q, words: limbs)
        }
        residue(of: p.base, prime: key.p, inverse: key.pNegativeInverse, rSquared: key.pRSquared, into: &sp)
        residue(of: q.base, prime: key.q, inverse: key.qNegativeInverse, rSquared: key.qRSquared, into: &sq)
        p.wipe()
        q.wipe()
    }

    /// `value` mod `prime`, for a value below prime · 2^(64 · `limbs`) (2 · `limbs` limbs): two Montgomery reductions, with a product by R² between them.
    private static func residue(
        of value: InlineArray<64, UInt64>, prime: InlineArray<32, UInt64>, inverse: UInt64, rSquared: InlineArray<32, UInt64>, into result: inout InlineArray<32, UInt64>
    ) {
        // Blocks: 0 prime, 1 R², 2 the residue, 3–4 scratch (t, 2·limbs), 5–6 the value (2·limbs).
        var blocks = InlineArray<7, Limbs>(repeating: Limbs(repeating: 0))
        for index in 0..<limbs {
            blocks[0][index] = prime[index]
            blocks[1][index] = rSquared[index]
            blocks[5][index] = value[index]
            blocks[6][index] = value[limbs &+ index]
        }
        var span = blocks.mutableSpan
        // Unsafe: the blocks as one buffer of 7·limbs limbs, inside the closure only.
        span.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.withMemoryRebound(to: UInt64.self) { words in
                // Unsafe (throughout): the blocks named above, each `limbs` limbs (t and the value 2·limbs).
                let base = unsafe words.baseAddress.unsafelyUnwrapped
                let p = unsafe UnsafePointer(base), r2 = unsafe UnsafePointer(base + limbs), plain = unsafe base + 2 &* limbs
                unsafe reduceWide(base + 5 &* limbs, p, inverse, into: plain, finish: .withinLimbs)
                unsafe multiply(plain, r2, p, inverse, base + 3 &* limbs, into: plain, finish: .constantTime)
                for index in 0..<limbs {
                    result[index] = unsafe plain[index]
                }
                // Unsafe: the same buffer, wiped of the prime and the value.
                unsafe secureZero(UnsafeMutableRawBufferPointer(words))
            }
        }
    }

    /// abR⁻¹ mod `prime`, for a and b below it.
    private static func montgomeryProduct(
        _ a: InlineArray<32, UInt64>, _ b: InlineArray<32, UInt64>, _ prime: InlineArray<32, UInt64>, _ inverse: UInt64
    ) -> InlineArray<32, UInt64> {
        // Blocks: 0 prime, 1 a and the product, 2 b, 3–4 scratch (t, 2·limbs).
        var blocks = InlineArray<5, Limbs>(repeating: Limbs(repeating: 0))
        for index in 0..<limbs {
            blocks[0][index] = prime[index]
            blocks[1][index] = a[index]
            blocks[2][index] = b[index]
        }
        var result = InlineArray<32, UInt64>(repeating: 0)
        var span = blocks.mutableSpan
        // Unsafe: the blocks as one buffer of 5·limbs limbs, inside the closure only.
        span.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.withMemoryRebound(to: UInt64.self) { words in
                // Unsafe (throughout): the blocks named above, each `limbs` limbs (t 2·limbs).
                let base = unsafe words.baseAddress.unsafelyUnwrapped
                unsafe multiply(base + limbs, base + 2 &* limbs, base, inverse, base + 3 &* limbs, into: base + limbs, finish: .constantTime)
                for index in 0..<limbs {
                    result[index] = unsafe base[limbs &+ index]
                }
                // Unsafe: the same buffer, wiped of the prime.
                unsafe secureZero(UnsafeMutableRawBufferPointer(words))
            }
        }
        return result
    }

    /// One prime's side of the exponentiations, in `count` limbs of `bits` bits.
    private static func laneModulus(
        _ value: InlineArray<64, UInt64>, prime: InlineArray<32, UInt64>, inverse: UInt64, rSquared: InlineArray<32, UInt64>, exponent: InlineArray<32, UInt64>, count: Int,
        bits: Int
    ) -> RSALaneModulus {
        var result = RSALaneModulus(multiple: InlineArray(repeating: 0), toMontgomery: InlineArray(repeating: 0), base: InlineArray(repeating: 0), exponent: exponent)
        // −1/prime mod 2¹²⁸, from that mod 2⁶⁴ (Newton's y(2 + py)), and mod 2^(4 · bits); the multiple is the prime times that.
        let low = UInt128(prime[0]) | UInt128(prime[1]) &<< 64, y = UInt128(inverse)
        let factor = y &* (2 &+ low &* y) & (1 &<< UInt128(4 &* bits) &- 1)
        let factors = (UInt64(truncatingIfNeeded: factor), UInt64(truncatingIfNeeded: factor &>> 64))
        var carry: UInt64 = 1 // P + 1.
        for index in 0..<limbs {
            (carry, result.multiple[index]) = multiplyAdd(prime[index], factors.0, 0, carry)
        }
        result.multiple[limbs] = carry
        carry = 0
        for index in 0..<limbs {
            (carry, result.multiple[index &+ 1]) = multiplyAdd(prime[index], factors.1, result.multiple[index &+ 1], carry)
        }
        result.multiple[limbs &+ 1] = carry

        // R⁴R⁻¹ (R = 2^(64 · `limbs`) here) times 2^k R⁻¹ is 2^(2 · bits · count) for this k, 272 to 384.
        var power = InlineArray<32, UInt64>(repeating: 0)
        let k = 2 &* bits &* count &- 128 &* limbs
        power[k &>> 6] = 1 &<< UInt64(k & 63)
        let square = montgomeryProduct(montgomeryProduct(rSquared, rSquared, prime, inverse), power, prime, inverse)
        var base = InlineArray<32, UInt64>(repeating: 0)
        residue(of: value, prime: prime, inverse: inverse, rSquared: rSquared, into: &base)
        for index in 0..<limbs {
            result.toMontgomery[index] = square[index]
            result.base[index] = base[index]
        }
        secureZero(&base)
        return result
    }
    #endif

    /// a·b mod p for b below p and any a of `limbs` limbs: a into Montgomery form (·R² then R⁻¹), then a Montgomery
    /// product with the plain b.
    static func multiplyMod(_ a: InlineArray<32, UInt64>, _ b: InlineArray<32, UInt64>, _ key: RSA.PrivateKey.Secret) -> InlineArray<32, UInt64> {
        var blocks = InlineArray<6, Limbs>(repeating: Limbs(repeating: 0))
        for index in 0..<limbs {
            blocks[0][index] = key.p[index]
            blocks[1][index] = a[index]
            blocks[2][index] = b[index]
            blocks[3][index] = key.pRSquared[index]
        }
        var result = InlineArray<32, UInt64>(repeating: 0)
        var span = blocks.mutableSpan
        // Unsafe: the blocks as one buffer of 6·limbs limbs, inside the closure only.
        span.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.withMemoryRebound(to: UInt64.self) { words in
                // Unsafe (throughout): blocks 0–3 (p, a, b, R²) and 4–5 (scratch t), `limbs` limbs each.
                let base = unsafe words.baseAddress.unsafelyUnwrapped
                let p = unsafe UnsafePointer(base), x = unsafe base + limbs, y = unsafe base + 2 &* limbs
                let r2 = unsafe UnsafePointer(base + 3 &* limbs), t = unsafe base + 4 &* limbs
                unsafe multiply(x, r2, p, key.pNegativeInverse, t, into: x, finish: .withinLimbs)
                unsafe multiply(x, y, p, key.pNegativeInverse, t, into: x, finish: .constantTime)
                for index in 0..<limbs {
                    result[index] = unsafe x[index]
                }
                // Unsafe: the same buffer, wiped of the prime, the powers, and the window's entry.
                unsafe secureZero(UnsafeMutableRawBufferPointer(words))
            }
        }
        return result
    }

    /// Entry `digit` (0…31) of a table of 32 entries of `limbs` limbs, into `entry`, in constant time: every entry
    /// visited, eight limbs of each at a time in four vectors held in registers, the wanted one selected by a mask.
    @unsafe @inline(never)
    static func readTable(_ table: UnsafePointer<UInt64>, at digit: UInt64, into entry: UnsafeMutablePointer<UInt64>) {
        let wanted = SIMD2<UInt64>(repeating: digit), one = SIMD2<UInt64>(repeating: 1), allOnes = SIMD2<UInt64>(repeating: .max)
        for limb in stride(from: 0, to: limbs, by: 8) {
            // Unsafe (throughout): limbs `limb`…`limb` + 7 of each entry and of the result (`limbs`, a prime's 16, 24, or 32, is a
            // multiple of 8); limbs are aligned as the loads and stores of pairs state (unaligned: 8 bytes).
            var row = unsafe UnsafeRawPointer(table + limb)
            var a = SIMD2<UInt64>(), b = a, c = a, d = a, index = a
            for _ in 0..<32 {
                let mask = SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== wanted)
                a = unsafe pick(row.loadUnaligned(as: SIMD2<UInt64>.self), a, mask)
                b = unsafe pick(row.loadUnaligned(fromByteOffset: 16, as: SIMD2<UInt64>.self), b, mask)
                c = unsafe pick(row.loadUnaligned(fromByteOffset: 32, as: SIMD2<UInt64>.self), c, mask)
                d = unsafe pick(row.loadUnaligned(fromByteOffset: 48, as: SIMD2<UInt64>.self), d, mask)
                index &+= one
                unsafe row += 8 &* limbs
            }
            let result = unsafe UnsafeMutableRawPointer(entry + limb)
            unsafe result.storeBytes(of: a, as: SIMD2<UInt64>.self)
            unsafe result.storeBytes(of: b, toByteOffset: 16, as: SIMD2<UInt64>.self)
            unsafe result.storeBytes(of: c, toByteOffset: 32, as: SIMD2<UInt64>.self)
            unsafe result.storeBytes(of: d, toByteOffset: 48, as: SIMD2<UInt64>.self)
        }
    }

    /// `new` where `mask` is all ones, `old` where it's 0.
    @inline(__always)
    private static func pick(_ new: SIMD2<UInt64>, _ old: SIMD2<UInt64>, _ mask: SIMD2<UInt64>) -> SIMD2<UInt64> {
        old ^ ((old ^ new) & mask)
    }

    /// value^exponent mod prime, for `value` below prime·R (2·`limbs` limbs), in constant time: value·R⁻¹ by a
    /// reduction, ·R² twice (to value·R, Montgomery form), then 5-bit fixed windows over the exponent's low `bits` bits
    /// (all of the prime's by default), every table entry visited under a mask, and the result out of Montgomery form.
    static func privatePower(_ value: InlineArray<64, UInt64>, prime: InlineArray<32, UInt64>, inverse: UInt64,
                             rSquared: InlineArray<32, UInt64>, exponent: InlineArray<32, UInt64>,
                             into result: inout InlineArray<32, UInt64>) {
        // Blocks: 0 prime, 1 R², 2 accumulator, 3 entry, 4–5 scratch (t, 2·limbs), 6–7 the value (2·limbs), then the
        // 32 table entries.
        var blocks = InlineArray<40, Limbs>(repeating: Limbs(repeating: 0))
        for index in 0..<limbs {
            blocks[0][index] = prime[index]
            blocks[1][index] = rSquared[index]
            blocks[6][index] = value[index]
            blocks[7][index] = value[limbs &+ index]
        }
        var span = blocks.mutableSpan
        // Unsafe: the blocks as one buffer of 40·limbs limbs, inside the closure only.
        span.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.withMemoryRebound(to: UInt64.self) { words in
                // Unsafe (throughout): the blocks named above, each `limbs` limbs (t and the value 2·limbs).
                let base = unsafe words.baseAddress.unsafelyUnwrapped
                let p = unsafe UnsafePointer(base), r2 = unsafe UnsafePointer(base + limbs)
                let accumulator = unsafe base + 2 &* limbs, entry = unsafe base + 3 &* limbs
                let t = unsafe base + 4 &* limbs, wide = unsafe base + 6 &* limbs, table = unsafe base + 8 &* limbs
                // value·R⁻¹, then value, then value·R: table[1].
                unsafe reduceWide(wide, p, inverse, into: table + limbs, finish: .withinLimbs)
                unsafe multiply(table + limbs, r2, p, inverse, t, into: table + limbs, finish: .withinLimbs)
                unsafe multiply(table + limbs, r2, p, inverse, t, into: table + limbs, finish: .withinLimbs)
                // table[0] = R (one): R²·1·R⁻¹.
                unsafe entry.update(repeating: 0, count: limbs)
                unsafe entry[0] = 1
                unsafe multiply(r2, entry, p, inverse, t, into: table, finish: .withinLimbs)
                for index in stride(from: 2, to: 32, by: 2) {
                    unsafe square(table + (index &>> 1) &* limbs, p, inverse, t, into: table + index &* limbs, finish: .withinLimbs)
                    unsafe multiply(table + index &* limbs, table + limbs, p, inverse, t, into: table + (index &+ 1) &* limbs, finish: .withinLimbs)
                }
                unsafe accumulator.update(from: table, count: limbs)
                let bits = 64 &* limbs
                var window = (bits &+ 4) / 5
                while window > 0 {
                    window &-= 1
                    for _ in 0..<5 {
                        unsafe square(accumulator, p, inverse, t, into: accumulator, finish: .withinLimbs)
                    }
                    // The window's 5 bits (past `bits`, zeros).
                    let bit = window &* 5
                    var digit: UInt64 = 0
                    for offset in 0..<5 where bit &+ offset < bits {
                        let position = bit &+ offset
                        digit |= ((exponent[position &>> 6] &>> UInt64(position & 63)) & 1) &<< UInt64(offset)
                    }
                    unsafe readTable(table, at: digit, into: entry)
                    unsafe multiply(accumulator, entry, p, inverse, t, into: accumulator, finish: .withinLimbs)
                }
                // Out of Montgomery form, and below the prime: (y + m·p)/R is at most p for y below R.
                unsafe reduce(accumulator, p, inverse, t, into: accumulator, finish: .constantTime)
                for index in 0..<limbs {
                    result[index] = unsafe accumulator[index]
                }
                // Unsafe: the same buffer, wiped of the prime, the powers, and the window's entry.
                unsafe secureZero(UnsafeMutableRawBufferPointer(words))
            }
        }
    }
}
