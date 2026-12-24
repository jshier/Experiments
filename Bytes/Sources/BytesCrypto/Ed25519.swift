public import Bytes

// Ed25519 (RFC 8032): signatures on edwards25519, −x² + y² = 1 + dx²y² over Curve25519's field, with SHA-512.
//
// Points are in extended coordinates (Hisil, Wong, Carter, Dawson 2008), whose addition formula is complete on this
// curve (−1 is a square, d isn't): the identity, equal, and opposite points, and points of small order, need no special
// case.
//
// - Verification handles nothing secret: width-w NAFs of both scalars over one chain of doublings, 8 odd multiples of
//   the key's point made per signature, 64 of the base point's from a table.
// - Signing and making a key are constant-time in the seed and all that comes from it: 64 signed radix-16 digits, each
//   window's 8 entries all read under masks, a digit's sign applied by masks, complete additions, field and scalar
//   arithmetic without branches, and a constant-time safegcd inversion (fixed rounds; SafeGCD.swift).

/// Ed25519 (RFC 8032): signatures with 32-byte keys, as TLS, SSH, and X.509 (RFC 8410) use them.
///
/// ```swift
/// let privateKey = Ed25519.PrivateKey()
/// let signature = privateKey.signature(for: message.span.bytes)               // InlineArray<64, UInt8>
/// let publicKey = try Ed25519.PublicKey(rawRepresentation: received)
/// guard publicKey.isValidSignature(signature.span.bytes, for: message.span.bytes) else { throw … }
/// ```
///
/// This is plain Ed25519 (no context, no prehashing). Everything here allocates nothing except the array forms.
public enum Ed25519 {
    /// A public key: a point on the curve, checked when made.
    public struct PublicKey: Sendable, Equatable {
        /// The encoding as four little-endian words: y, and x's sign in the top bit.
        let words: InlineArray<4, UInt64>
        /// −x: verification subtracts the key's multiple.
        let negatedX: Curve25519Field

        /// A key from its 32 bytes (RFC 8032, 5.1.2; CryptoKit's `rawRepresentation`), decoded as 5.1.3 says.
        ///
        /// Points of small order are keys, as they are to other implementations: with one, some signatures verify for
        /// many messages, so a protocol where the signer isn't trusted with its own key must refuse them itself.
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, a y of p or more, a y with no point on the curve, or
        ///   x = 0 with its sign bit set.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 32 else { throw .invalidValue }
            let words = X25519.words(rawRepresentation)
            guard let point = EdwardsPoint(encoding: words) else { throw .invalidValue }
            self.words = words
            negatedX = point.x.negated
        }

        /// The key at `point`, whose encoding is `words`.
        init(words: InlineArray<4, UInt64>, x: Curve25519Field) {
            self.words = words
            negatedX = x.negated
        }

        /// A key from a DER SubjectPublicKeyInfo naming Ed25519 (RFC 8410, 4).
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm, algorithm parameters (there must be none), or
        ///   what ``init(rawRepresentation:)`` throws.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            self = try parseDER(derRepresentation, .sequence) { info throws(BytesError) in
                try info.readASN1(.sequence) { algorithm throws(BytesError) in
                    guard try ASN1ObjectIdentifier.ed25519.matches(algorithm.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
                }
                return try PublicKey(rawRepresentation: info.readASN1BitString())
            }
        }

        /// The key of a certificate whose ``X509Certificate/publicKeyAlgorithm`` is Ed25519 (1.3.101.112).
        ///
        /// - Parameter certificate: The certificate.
        /// - Throws: ``BytesError/invalidValue`` for another kind of key, algorithm parameters (RFC 8410 allows none), or
        ///   a key ``init(rawRepresentation:)`` refuses.
        public init(certificate: borrowing X509Certificate) throws(BytesError) {
            guard certificate.publicKeyAlgorithm == .ed25519, certificate.publicKeyParameters == nil else { throw .invalidValue }
            try self.init(rawRepresentation: certificate.publicKey)
        }

        /// The key's 32 bytes, as they were given.
        public var rawRepresentation: [UInt8] {
            let bytes = rawBytes
            return [UInt8](copying: bytes.span.bytes)
        }

        /// ``rawRepresentation`` without allocating.
        public var rawBytes: InlineArray<32, UInt8> { X25519.bytes(words) }

        /// Whether two keys are the same point (public values: not constant-time).
        public static func ==(a: Self, b: Self) -> Bool { Ed25519.areEqual(a.words, b.words) }

        /// Whether `signature` is this key's signature of `message` (RFC 8032, 5.1.7, without the cofactor): S below the
        /// group's order, and [S]B − [k]A encoded exactly as the signature's R. Variable-time: everything here is public.
        ///
        /// - Parameters:
        ///   - signature: The signature, R ‖ S: 64 bytes. Any other length isn't valid.
        ///   - message: The signed message.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: RawSpan, for message: RawSpan) -> Bool {
            guard signature.byteCount == 64 else { return false }
            let r = X25519.words(signature.extracting(0..<32)), s = X25519.words(signature.extracting(32..<64))
            guard Scalar.isReduced(s) else { return false }
            let k = Ed25519.challenge(r: r, publicKey: words, message: message).canonicalWords
            return Ed25519.areEqual(Ed25519.combination(s: [s[0], s[1], s[2], s[3], 0, 0], k: k, negated: self), r)
        }
    }

    /// A private key: a 32-byte seed, with its public key.
    public struct PrivateKey: Sendable {
        /// The seed as four little-endian words.
        let seed: InlineArray<4, UInt64>
        /// The secret scalar: the first half of the seed's SHA-512, clamped, mod L.
        let scalar: Scalar
        /// The second half, which nonces are made from.
        let prefix: InlineArray<4, UInt64>
        /// The public key.
        public let publicKey: PublicKey

        /// A random key from the system's secure generator.
        public init() {
            var generator = SystemRandomNumberGenerator()
            var bytes = InlineArray<32, UInt8>(repeating: 0)
            defer { Ed25519.wipe(&bytes) }
            randomFill(&bytes, count: 32, using: &generator)
            self.init(seed: bytes.span.bytes)
        }

        /// A key from its 32-byte seed (RFC 8032's private key, and CryptoKit's `rawRepresentation`). Any 32 bytes are
        /// one.
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 32 else { throw .invalidValue }
            self.init(seed: rawRepresentation)
        }

        /// A key from PKCS #8 (RFC 8410, 7; RFC 5958), as `openssl genpkey -algorithm ED25519` writes it.
        ///
        /// - Parameter derRepresentation: The DER, and nothing after it.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm, or a public key in it that isn't this one's.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            self = try parseDER(derRepresentation, .sequence) { info throws(BytesError) in
                let version = try info.readASN1SmallInteger()
                guard version == 0 || version == 1 else { throw .invalidValue }
                try info.readASN1(.sequence) { algorithm throws(BytesError) in
                    guard try ASN1ObjectIdentifier.ed25519.matches(algorithm.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
                }
                var wrapped = try info.readASN1(.octetString)
                let key = try PrivateKey(rawRepresentation: wrapped.readASN1Contents(.octetString))
                try wrapped.expectEnd()
                let attributesTag = ASN1Tag.contextSpecific(0, constructed: true)
                if info.nextASN1Tag == attributesTag { _ = try info.readASN1Contents(attributesTag) }
                let publicKeyTag = ASN1Tag.contextSpecific(1, constructed: false)
                if version == 1, info.nextASN1Tag == publicKeyTag {
                    guard try PublicKey(rawRepresentation: info.readASN1BitString(publicKeyTag)) == key.publicKey else { throw .invalidValue }
                }
                return key
            }
        }

        /// The key of a seed of 32 bytes.
        init(seed bytes: RawSpan) {
            // All of it with data-independent timing: the scalar's reduction as well as aB.
            (seed, scalar, prefix, publicKey) = withDataIndependentTiming {
                var hash = SHA512()
                hash.update(bytes)
                var expanded = hash.finalize()
                defer {
                    Ed25519.wipe(&hash)
                    Ed25519.wipe(&expanded)
                }
                let scalar = Scalar(reducing: X25519.clamped(X25519.words(expanded.span.bytes.extracting(0..<32))))
                let point = Ed25519.multiplyBase(by: scalar.canonicalWords)
                let (x, words) = point.encoding
                return (X25519.words(bytes), scalar, X25519.words(expanded.span.bytes.extracting(32..<64)), PublicKey(words: words, x: x))
            }
        }

        /// The key's 32-byte seed.
        public var rawRepresentation: [UInt8] { withRawRepresentation { [UInt8](copying: $0) } }

        /// Calls `body` with ``rawRepresentation``'s bytes in a buffer cleared afterwards: the seed without a copy in an
        /// array that outlives its use. Keep it in ``SecretBytes`` to hold it for long.
        ///
        /// - Parameter body: What reads the seed (32 bytes); the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = X25519.bytes(seed)
            defer { Ed25519.wipe(&bytes) }
            return try body(bytes.span.bytes)
        }

        /// The signature of `message` (RFC 8032, 5.1.6): deterministic, the nonce made from the key and the message.
        /// Constant-time in the key. Allocates nothing.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature, R ‖ S.
        public func signature(for message: RawSpan) -> InlineArray<64, UInt8> {
            withDataIndependentTiming {
                var hash = SHA512()
                var prefix = X25519.bytes(prefix)
                hash.update(prefix.span.bytes)
                hash.update(message)
                var digest = hash.finalize()
                defer {
                    Ed25519.wipe(&hash)
                    Ed25519.wipe(&prefix)
                    Ed25519.wipe(&digest)
                }
                let nonce = Scalar(reducing: digest)
                let r = Ed25519.multiplyBase(by: nonce.canonicalWords).encoding.words
                let k = Ed25519.challenge(r: r, publicKey: publicKey.words, message: message)
                let s = (nonce + k * scalar).canonicalWords
                return inlineBytes { output in
                    for index in 0..<4 {
                        output.storeBytes(of: r[index].littleEndian, toByteOffset: 8 &* index, as: UInt64.self)
                        output.storeBytes(of: s[index].littleEndian, toByteOffset: 32 &+ 8 &* index, as: UInt64.self)
                    }
                }
            }
        }
    }

    /// An integer mod L, the base point's order.
    typealias Scalar = Residue<4, Ed25519OrderModulus>

    /// k = SHA-512(R ‖ A ‖ M) mod L.
    static func challenge(r: InlineArray<4, UInt64>, publicKey: InlineArray<4, UInt64>, message: RawSpan) -> Scalar {
        let r = X25519.bytes(r), a = X25519.bytes(publicKey)
        var hash = SHA512()
        hash.update(r.span.bytes)
        hash.update(a.span.bytes)
        hash.update(message)
        return Scalar(reducing: hash.finalize())
    }

    /// Whether two values' words are the same (public values: not constant-time).
    @inline(__always)
    static func areEqual(_ a: InlineArray<4, UInt64>, _ b: InlineArray<4, UInt64>) -> Bool {
        (a[0] ^ b[0]) | (a[1] ^ b[1]) | (a[2] ^ b[2]) | (a[3] ^ b[3]) == 0
    }

    /// Clears a secret's bytes.
    static func wipe<let count: Int>(_ bytes: inout InlineArray<count, UInt8>) {
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        secureZero(&raw)
    }

    /// Clears a hash that read a secret; it can't be used afterwards.
    static func wipe(_ hash: inout SHA512) {
        // Unsafe: a plain value (inline arrays of words and a count), overwritten in place within the closure.
        withUnsafeMutableBytes(of: &hash) { unsafe secureZero($0) }
    }
}

// MARK: - Scalars

/// L = 2²⁵² + 27742317777372353535851937790883648493, the base point's order.
enum Ed25519OrderModulus: MontgomeryModulus {
    package static var modulus: InlineArray<6, UInt64> {
        @inline(__always) get { [0x5812_631A_5CF5_D3ED, 0x14DE_F9DE_A2F7_9CD6, 0, 0x1000_0000_0000_0000, 0, 0] }
    }

    package static var negativeInverse: UInt64 { @inline(__always) get { 0xD2B5_1DA3_1254_7E1B } }
    package static var rSquared: InlineArray<6, UInt64> {
        @inline(__always) get { [0xA406_11E3_449C_0F01, 0xD00E_1BA7_6885_9347, 0xCEEC_73D2_17F5_BE65, 0x0399_411B_7C30_9A3D, 0, 0] }
    }

    package static var one: InlineArray<6, UInt64> {
        @inline(__always) get { [0xD6EC_3174_8D98_951D, 0xC6EF_5BF4_737D_CF70, 0xFFFF_FFFF_FFFF_FFFE, 0x0FFF_FFFF_FFFF_FFFF, 0, 0] }
    }

    package static var inversionExponent: InlineArray<6, UInt64> {
        @inline(__always) get { [0x5812_631A_5CF5_D3EB, 0x14DE_F9DE_A2F7_9CD6, 0, 0x1000_0000_0000_0000, 0, 0] }
    }
}

extension Residue where limbs == 4, M == Ed25519OrderModulus {
    /// Any 256-bit value mod L, constant-time: Montgomery's product takes one unreduced operand (aR² / R, below 2L before
    /// its last subtraction while R² mod L is the reduced one).
    @inline(__always)
    init(reducing words: InlineArray<4, UInt64>) {
        self.init(montgomeryWords: Self.montgomeryProduct(Self.constant(M.rSquared), words))
    }

    /// A SHA-512 digest, little-endian, mod L, constant-time: low + high·2²⁵⁶, and R is 2²⁵⁶.
    @inline(__always)
    init(reducing digest: InlineArray<64, UInt8>) {
        let bytes = digest.span.bytes
        let low = Self(reducing: X25519.words(bytes.extracting(0..<32))), high = Self(reducing: X25519.words(bytes.extracting(32..<64)))
        self = low + high * Self(montgomeryWords: Self.constant(M.rSquared))
    }

    /// Whether `words` are below L.
    @inline(__always)
    static func isReduced(_ words: InlineArray<4, UInt64>) -> Bool {
        var borrow: UInt64 = 0
        for index in 0..<4 {
            borrow = borrowOut(words[index], M.modulus[index], borrow)
        }
        return borrow == 1
    }
}

// MARK: - The field

extension Curve25519Field {
    /// d = −121665/121666, the curve's constant.
    static var edwardsD: Self {
        @inline(__always) get { Self(0x75EB_4DCA_1359_78A3, 0x0070_0A4D_4141_D8AB, 0x8CC7_4079_7779_E898, 0x5203_6CEE_2B6F_FE73) }
    }

    /// 2d.
    static var edwardsTwiceD: Self {
        @inline(__always) get { Self(0xEBD6_9B94_26B2_F159, 0x00E0_149A_8283_B156, 0x198E_80F2_EEF3_D130, 0x2406_D9DC_56DF_FCE7) }
    }

    /// 2^((p − 1)/4), a square root of −1.
    static var squareRootOfMinusOne: Self {
        @inline(__always) get { Self(0xC4EE_1B27_4A0E_A0B0, 0x2F43_1806_AD2F_E478, 0x2B4D_0099_3DFB_D7A7, 0x2B83_2480_4FC1_DF0B) }
    }

    /// The four limbs at `limbs`.
    @unsafe @inline(__always)
    init(limbs: UnsafePointer<UInt64>) {
        // Unsafe: four limbs, as the caller promises.
        unsafe self.init(limbs[0], limbs[1], limbs[2], limbs[3])
    }

    /// The same value, tight, for any value.
    var tightened: Self { @inline(__always) get { Self.foldTop(w0, w1, w2, w3, 0) } }

    /// −self, tight, for a tight value.
    var negated: Self { @inline(__always) get { (Self.zero - self).tightened } }

    /// Whether the value is 0 mod p (a branch on it is for public values only).
    var isZero: Bool {
        let words = canonicalWords
        return words[0] | words[1] | words[2] | words[3] == 0
    }

    /// self^((p − 5)/8) = self^(2²⁵² − 3): ``Curve25519Field/raisedTo2250Minus1`` with another end.
    var raisedToSquareRootExponent: Self {
        raisedTo2250Minus1.power.squared(times: 2) * self // 2²⁵² − 4 + 1
    }
}

// MARK: - Points

/// A point in extended coordinates: x = X/Z, y = Y/Z, and T = XY/Z. Every coordinate is tight.
struct EdwardsPoint: Sendable {
    var x, y, z, t: Curve25519Field

    static var identity: Self { @inline(__always) get { Self(x: .zero, y: .one, z: .one, t: .zero) } }

    @inline(__always)
    init(x: Curve25519Field, y: Curve25519Field, z: Curve25519Field, t: Curve25519Field) {
        self.x = x
        self.y = y
        self.z = z
        self.t = t
    }

    /// The point encoded as `words` (RFC 8032, 5.1.3), or `nil` if there's none: y is p or more, x² = (y² − 1)/(dy² + 1)
    /// has no root, or x is 0 and its sign bit set. Variable-time.
    ///
    /// (BoringSSL takes y mod p and ignores the sign of x = 0. The encodings it accepts and this doesn't are those of 19
    /// values of y and two signs, whose secret scalars, except the small orders', nobody knows.)
    init?(encoding words: InlineArray<4, UInt64>) {
        var yWords = words
        yWords[3] &= .max &>> 1
        let y = Curve25519Field(words: yWords)
        guard Ed25519.areEqual(y.canonicalWords, yWords) else { return nil }
        // x = u·(uv)^((p − 5)/8) for u = y² − 1 and v = dy² + 1 has vx² = u·(uv)^((p − 1)/4): ±u where u/v is a square
        // (then x or x√−1 is the root), and u times a root of −1 where it isn't. v is never 0: −1/d isn't a square.
        let ySquared = y.squared
        let u = (ySquared - .one).tightened, v = (ySquared * .edwardsD + .one).tightened
        var x = u * (u * v).raisedToSquareRootExponent
        let product = v * x.squared
        if !(product - u).isZero {
            guard (product + u).isZero else { return nil }
            x = x * .squareRootOfMinusOne
        }
        let sign = words[3] &>> 63
        if x.canonicalWords[0] & 1 != sign {
            guard !x.isZero else { return nil }
            x = x.negated
        }
        self.init(x: x, y: y, z: .one, t: x * y)
    }

    /// x, canonical, and the point's encoding: y, with x's lowest bit on top. Constant-time.
    var encoding: (x: Curve25519Field, words: InlineArray<4, UInt64>) {
        let inverse = z.inverted
        let x = (x * inverse).canonicalWords
        var words = (y * inverse).canonicalWords
        words[3] |= x[0] &<< 63
        return (Curve25519Field(words: x), words)
    }

    /// The operand that adds this point.
    var cached: CachedPoint {
        @inline(__always) get { CachedPoint(sum: y + x, difference: y - x, t2d: t * .edwardsTwiceD, z2: z + z) }
    }

    /// 2P, from X, Y, and Z alone ("dbl-2008-hwcd", RFC 8032's signs): 4 squarings, and 3 or 4 products to finish.
    @inline(__always)
    static func doubled(_ x: Curve25519Field, _ y: Curve25519Field, _ z: Curve25519Field) -> CompletedPoint {
        let a = x.squared, b = y.squared
        let h = (a + b).tightened, g = a - b
        return CompletedPoint(e: h - (x + y).squared, f: g.adding(z.squared, times: 2), g: g, h: h)
    }

    /// P + Q, or P − Q ("add-2008-hwcd-3", complete here): 4 products, and 3 or 4 to finish.
    @inline(__always)
    func adding(_ q: CachedPoint, isNegative: Bool) -> CompletedPoint {
        Self.sum(a: (y - x) * (isNegative ? q.sum : q.difference), b: (y + x) * (isNegative ? q.difference : q.sum),
                 c: t * q.t2d, d: z * q.z2, isNegative: isNegative)
    }

    /// P + Q, or P − Q, with Q affine: a product less.
    @inline(__always)
    func adding(_ q: AffineCachedPoint, isNegative: Bool = false) -> CompletedPoint {
        Self.sum(a: (y - x) * (isNegative ? q.sum : q.difference), b: (y + x) * (isNegative ? q.difference : q.sum),
                 c: t * q.t2d, d: (z + z).tightened, isNegative: isNegative)
    }

    @inline(__always)
    private static func sum(a: Curve25519Field, b: Curve25519Field, c: Curve25519Field, d: Curve25519Field, isNegative: Bool) -> CompletedPoint {
        let difference = d - c, sum = d + c
        return CompletedPoint(e: b - a, f: isNegative ? sum : difference, g: isNegative ? difference : sum, h: b + a)
    }
}

/// What a doubling or an addition gives: X = EF, Y = GH, Z = FG, T = EH, multiplied out as far as the next step needs. The
/// four are loose.
struct CompletedPoint {
    var e, f, g, h: Curve25519Field

    /// With T, for an addition next.
    var extended: EdwardsPoint { @inline(__always) get { EdwardsPoint(x: e * f, y: g * h, z: f * g, t: e * h) } }
}

/// A point as an addition's second operand: Y + X, Y − X, 2dT, 2Z. All may be loose.
struct CachedPoint {
    var sum, difference, t2d, z2: Curve25519Field
}

/// ``CachedPoint`` with Z = 1: y + x, y − x, 2dxy, an entry of the tables. All may be loose.
struct AffineCachedPoint {
    var sum, difference, t2d: Curve25519Field

    @inline(__always)
    init(sum: Curve25519Field, difference: Curve25519Field, t2d: Curve25519Field) {
        self.sum = sum
        self.difference = difference
        self.t2d = t2d
    }

    /// The table entry of 12 limbs at `entry`.
    @unsafe @inline(__always)
    init(entry: UnsafePointer<UInt64>) {
        // Unsafe: 12 limbs, as the caller promises.
        unsafe self.init(sum: Curve25519Field(limbs: entry), difference: Curve25519Field(limbs: entry + 4), t2d: Curve25519Field(limbs: entry + 8))
    }
}

// MARK: - Multiplication

extension Ed25519 {
    /// The encoding of [s]B − [k]A, for s and k below 2²⁵³. Variable-time.
    static func combination(s: InlineArray<6, UInt64>, k: InlineArray<6, UInt64>, negated key: PublicKey) -> InlineArray<4, UInt64> {
        // −A, 3(−A), …, 15(−A).
        var y = key.words
        y[3] &= .max &>> 1
        let yField = Curve25519Field(words: y)
        let point = EdwardsPoint(x: key.negatedX, y: yField, z: .one, t: key.negatedX * yField)
        var multiples = InlineArray<8, CachedPoint>(repeating: point.cached)
        let twice = EdwardsPoint.doubled(point.x, point.y, point.z).extended.cached
        var multiple = point
        for index in 1..<8 {
            multiple = multiple.adding(twice, isNegative: false).extended
            multiples[index] = multiple.cached
        }
        let table = ed25519BaseOddMultiples
        precondition(table.count == 64 * 12, "The base point's table has the wrong size")
        // Unsafe: the table's storage, read inside the closure only, its size checked.
        return table.withUnsafeBufferPointer { buffer in
            unsafe combination(baseDigits: nonAdjacentForm(s, bits: 253, width: 7), baseMultiples: buffer.baseAddress!,
                               digits: nonAdjacentForm(k, bits: 253, width: 4), multiples: multiples).encoding.words
        }
    }

    /// The sum of both digit strings' multiples, over one chain of doublings from the highest digit that isn't 0.
    ///
    /// Digits are odd or 0, below 2⁷ for the base point (`baseMultiples`: 64 entries of 12 limbs) and 2⁴ for the other.
    @unsafe @inline(never)
    static func combination(
        baseDigits: InlineArray<385, Int8>, baseMultiples: UnsafePointer<UInt64>, digits: InlineArray<385, Int8>, multiples: InlineArray<8, CachedPoint>
    ) -> EdwardsPoint {
        // Spans: indexing the arrays themselves copied each whole on every read (385 bytes, 1 KB).
        let baseDigits = baseDigits.span, digits = digits.span, multiples = multiples.span
        var top = 253
        while top >= 0, baseDigits[top] | digits[top] == 0 {
            top &-= 1
        }
        var x = Curve25519Field.zero, y = Curve25519Field.one, z = Curve25519Field.one
        while top >= 0 {
            var sum = EdwardsPoint.doubled(x, y, z)
            let digit = Int(digits[top]), baseDigit = Int(baseDigits[top])
            if digit != 0 {
                sum = sum.extended.adding(multiples[Int(digit.magnitude &>> 1 & 7)], isNegative: digit < 0)
            }
            if baseDigit != 0 {
                // Unsafe: an index below 64, in the table the caller promises.
                let entry = unsafe AffineCachedPoint(entry: baseMultiples + Int(baseDigit.magnitude &>> 1 & 63) &* 12)
                sum = sum.extended.adding(entry, isNegative: baseDigit < 0)
            }
            x = sum.e * sum.f
            y = sum.g * sum.h
            z = sum.f * sum.g
            top &-= 1
        }
        return EdwardsPoint(x: x, y: y, z: z, t: .zero)
    }

    /// [k]B for k below 2²⁵³, constant-time.
    static func multiplyBase(by k: InlineArray<6, UInt64>) -> EdwardsPoint {
        let table = ed25519BaseWindows
        precondition(table.count == 32 * 8 * 12, "The base point's windows have the wrong size")
        // Unsafe: the table's storage, read inside the closure only, its size checked.
        return table.withUnsafeBufferPointer { unsafe multiplyBase(by: k, windows: $0.baseAddress!) }
    }

    /// ``multiplyBase(by:)`` with the 32 windows of 8 entries at `windows`: k = Σ eᵢ16ⁱ with 64 digits from −8 to 8, the
    /// odd i's sum times 16 by four doublings, then the even ones'.
    @unsafe @inline(never)
    static func multiplyBase(by k: InlineArray<6, UInt64>, windows: UnsafePointer<UInt64>) -> EdwardsPoint {
        // Each digit of 8 or more less 16, and a carry into the next: the last is 2 at most.
        var digits = InlineArray<64, Int8>(repeating: 0)
        var carry: UInt64 = 0
        for index in 0..<64 {
            let digit = (k[index &>> 4] &>> UInt64(4 &* (index & 15))) & 15 &+ carry
            carry = (digit &+ 8) &>> 4
            digits[index] = Int8(truncatingIfNeeded: digit &- carry &<< 4)
        }
        var sum = EdwardsPoint.identity
        for index in 0..<32 {
            // Unsafe: window `index` of 32.
            sum = unsafe sum.adding(select(windows + index &* 96, digit: digits[2 &* index &+ 1])).extended
        }
        for _ in 0..<4 {
            sum = EdwardsPoint.doubled(sum.x, sum.y, sum.z).extended
        }
        for index in 0..<32 {
            // Unsafe: as above.
            sum = unsafe sum.adding(select(windows + index &* 96, digit: digits[2 &* index])).extended
        }
        return sum
    }

    /// `digit` (−8…8) times the window at `window`, reading all 8 entries under masks. 0 is the identity: 1, 1, 0.
    @unsafe @inline(__always)
    static func select(_ window: UnsafePointer<UInt64>, digit: Int8) -> AffineCachedPoint {
        let value = Int64(digit)
        let negative = UInt64(bitPattern: value &>> 63)
        let magnitude = (UInt64(bitPattern: value) ^ negative) &- negative
        // Unsafe: the window's 8 entries of 12 limbs, as six vectors each.
        let raw = unsafe UnsafeRawPointer(window)
        let target = SIMD2<UInt64>(repeating: magnitude), one = SIMD2<UInt64>(repeating: 1), allOnes = SIMD2<UInt64>(repeating: ~0)
        var index = SIMD2<UInt64>.zero
        var v0 = SIMD2<UInt64>.zero, v1 = v0, v2 = v0, v3 = v0, v4 = v0, v5 = v0
        for entry in 0..<8 {
            index &+= one
            let mask = SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== target)
            let base = entry &* 96
            v0 |= unsafe raw.loadUnaligned(fromByteOffset: base, as: SIMD2<UInt64>.self) & mask
            v1 |= unsafe raw.loadUnaligned(fromByteOffset: base &+ 16, as: SIMD2<UInt64>.self) & mask
            v2 |= unsafe raw.loadUnaligned(fromByteOffset: base &+ 32, as: SIMD2<UInt64>.self) & mask
            v3 |= unsafe raw.loadUnaligned(fromByteOffset: base &+ 48, as: SIMD2<UInt64>.self) & mask
            v4 |= unsafe raw.loadUnaligned(fromByteOffset: base &+ 64, as: SIMD2<UInt64>.self) & mask
            v5 |= unsafe raw.loadUnaligned(fromByteOffset: base &+ 80, as: SIMD2<UInt64>.self) & mask
        }
        let isIdentity = zeroMask(magnitude) & 1
        let sum = Curve25519Field(v0[0] | isIdentity, v0[1], v1[0], v1[1])
        let difference = Curve25519Field(v2[0] | isIdentity, v2[1], v3[0], v3[1])
        let t2d = Curve25519Field(v4[0], v4[1], v5[0], v5[1])
        return AffineCachedPoint(sum: .select(sum, difference, mask: negative), difference: .select(difference, sum, mask: negative),
                                 t2d: .select(t2d, .zero - t2d, mask: negative))
    }
}

// MARK: - The tables

/// The base point's tables, made from the arithmetic above (variable-time: the points are public): what Ed25519Tables.swift
/// holds, and what the tests check that file against.
package enum Ed25519Tables {
    /// The base point: y = 4/5, x even.
    static var base: EdwardsPoint {
        EdwardsPoint(encoding: [0x6666_6666_6666_6658, 0x6666_6666_6666_6666, 0x6666_6666_6666_6666, 0x6666_6666_6666_6666])!
    }

    /// Appends `point`'s entry: y + x, y − x, 2dxy.
    static func append(_ point: EdwardsPoint, to table: inout [UInt64]) {
        let inverse = point.z.inverted
        let x = point.x * inverse, y = point.y * inverse
        for value in [y + x, y - x, x * y * .edwardsTwiceD] {
            let words = value.canonicalWords
            for index in 0..<4 {
                table.append(words[index])
            }
        }
    }

    /// B, 3B, …, 127B.
    package static var oddMultiples: [UInt64] {
        var table: [UInt64] = []
        var multiple = base
        let twice = EdwardsPoint.doubled(multiple.x, multiple.y, multiple.z).extended.cached
        for _ in 0..<64 {
            append(multiple, to: &table)
            multiple = multiple.adding(twice, isNegative: false).extended
        }
        return table
    }

    /// j·256ⁱ·B for i in 0..<32 and j in 1...8.
    package static var windows: [UInt64] {
        var table: [UInt64] = []
        var weight = base
        for _ in 0..<32 {
            let step = weight.cached
            var multiple = weight
            for _ in 0..<8 {
                append(multiple, to: &table)
                multiple = multiple.adding(step, isNegative: false).extended
            }
            for _ in 0..<8 {
                weight = EdwardsPoint.doubled(weight.x, weight.y, weight.z).extended
            }
        }
        return table
    }

    /// The tables Ed25519Tables.swift holds.
    package static var literalOddMultiples: [UInt64] { ed25519BaseOddMultiples }
    /// ``literalOddMultiples``' companion for signing.
    package static var literalWindows: [UInt64] { ed25519BaseWindows }
}
