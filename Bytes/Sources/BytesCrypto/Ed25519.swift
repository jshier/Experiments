public import Bytes

// Ed25519 (RFC 8032): signatures on edwards25519, −x² + y² = 1 + dx²y² over Curve25519's field, with SHA-512.
//
// Points are in extended coordinates (Hisil, Wong, Carter, Dawson 2008), whose addition formula is complete on this
// curve (−1 is a square, d isn't): the identity, equal, and opposite points, and points of small order, need no special
// case.
//
// - Verification handles nothing secret: width-w NAFs of both scalars over one chain of doublings, 8 odd multiples of
//   the key's point made per signature, 64 of the base point's from a table.
// - Signing and making a key are constant-time in the seed and all that comes from it: a signed multi-comb of 256 digits, all +1 or −1, each block's
//   entries all read under masks, an entry's sign applied by masks, complete additions, field and scalar arithmetic without branches, and a
//   constant-time safegcd inversion (fixed rounds; SafeGCD.swift).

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
    ///
    /// Copies share one allocation, cleared when the last goes.
    public struct PrivateKey: Sendable {
        /// What's secret of a key.
        struct Secret: BitwiseCopyable {
            /// The seed as four little-endian words.
            let seed: InlineArray<4, UInt64>
            /// The secret scalar: the first half of the seed's SHA-512, clamped, mod L.
            let scalar: Scalar
            /// The second half, which nonces are made from.
            let prefix: InlineArray<4, UInt64>
        }

        let secret: SecretBox<Secret>
        /// The public key.
        public let publicKey: PublicKey

        /// A random key from the system's secure generator.
        public init() {
            self = erasingDeadStack {
                var generator = SystemRandomNumberGenerator()
                var bytes = InlineArray<32, UInt8>(repeating: 0)
                randomFill(&bytes, count: 32, using: &generator)
                return Self(seed: bytes.span.bytes)
            }
        }

        /// A key from its 32-byte seed (RFC 8032's private key, and CryptoKit's `rawRepresentation`). Any 32 bytes are
        /// one.
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 32 else { throw .invalidValue }
            self = erasingDeadStack { Self(seed: rawRepresentation) }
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

        /// The key of a seed of 32 bytes. What this leaves on the stack is its caller's to clear.
        private init(seed bytes: RawSpan) {
            // All of it with data-independent timing: the scalar's reduction as well as aB.
            (secret, publicKey) = withDataIndependentTiming {
                var hash = SHA512()
                hash.update(bytes)
                let expanded = hash.finalize()
                let scalar = Scalar(reducing: X25519.clamped(X25519.words(expanded.span.bytes.extracting(0..<32))))
                let point = Ed25519.multiplyBase(by: scalar.canonicalWords)
                let (x, words) = point.encoding
                let secret = Secret(seed: X25519.words(bytes), scalar: scalar, prefix: X25519.words(expanded.span.bytes.extracting(32..<64)))
                return (SecretBox(secret), PublicKey(words: words, x: x))
            }
        }

        /// The key's 32-byte seed: the caller's to clear (``secureZero(_:)-([UInt8])``).
        public var rawRepresentation: [UInt8] { withRawRepresentation { [UInt8](copying: $0) } }

        /// Calls `body` with ``rawRepresentation``'s bytes in a buffer cleared afterwards: the seed without a copy in an
        /// array that outlives its use. Keep it in ``SecretBytes`` to hold it for long.
        ///
        /// - Parameter body: What reads the seed (32 bytes); the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = X25519.bytes(secret.value.seed)
            defer { secureZero(&bytes) }
            return try body(bytes.span.bytes)
        }

        /// The signature of `message` (RFC 8032, 5.1.6): deterministic, the nonce made from the key and the message.
        /// Constant-time in the key. Allocates nothing.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature, R ‖ S.
        public func signature(for message: RawSpan) -> InlineArray<64, UInt8> {
            erasingDeadStack { withDataIndependentTiming { signed(message) } }
        }

        /// The signature. What this leaves on the stack is its caller's to clear.
        private func signed(_ message: RawSpan) -> InlineArray<64, UInt8> {
            var hash = SHA512()
            hash.update(X25519.bytes(secret.value.prefix).span.bytes)
            hash.update(message)
            let nonce = Scalar(reducing: hash.finalize())
            let r = Ed25519.multiplyBase(by: nonce.canonicalWords).encoding.words
            let k = Ed25519.challenge(r: r, publicKey: publicKey.words, message: message)
            let s = (nonce + k * secret.value.scalar).canonicalWords
            return inlineBytes { output in
                for index in 0..<4 {
                    output.storeBytes(of: r[index].littleEndian, toByteOffset: 8 &* index, as: UInt64.self)
                    output.storeBytes(of: s[index].littleEndian, toByteOffset: 32 &+ 8 &* index, as: UInt64.self)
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

    /// 1/d.
    static var inverseEdwardsD: Self {
        @inline(__always) get { Self(0x25E0_F276_CDC9_F843, 0x0B5D_D698_4279_542E, 0x2B16_2114_CDB9_CF66, 0x4090_7ED2_14D5_CE43) }
    }

    /// Four limbs, two to a vector.
    @inline(__always)
    init(_ low: SIMD2<UInt64>, _ high: SIMD2<UInt64>) {
        self.init(low[0], low[1], high[0], high[1])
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

    @inline(__always)
    init(x: Curve25519Field, y: Curve25519Field, z: Curve25519Field, t: Curve25519Field) {
        self.x = x
        self.y = y
        self.z = z
        self.t = t
    }

    /// An entry of the tables as a point: (2x : 2y : 2 : 2xy).
    @inline(__always)
    init(_ entry: AffineCachedPoint) {
        self.init(x: (entry.sum - entry.difference).tightened, y: (entry.sum + entry.difference).tightened, z: Curve25519Field(2, 0, 0, 0),
                  t: entry.t2d * .inverseEdwardsD)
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

    /// [k]B for k below the order L, constant-time.
    static func multiplyBase(by k: InlineArray<6, UInt64>) -> EdwardsPoint {
        let table = ed25519BaseComb
        precondition(table.count == combShape.allEntries * 12, "The base point's comb has the wrong size")
        // Unsafe: the table's storage, read inside the closure only, its size checked.
        return table.withUnsafeBufferPointer { unsafe multiplyBase(by: k, comb: $0.baseAddress!) }
    }

    /// 256 digits: 51 additions and 3 doublings; 200 entries, 19 KB. (The 64 signed radix-16 digits before it took 64 additions, 4 doublings, and 24 KB.
    /// Six teeth, 31 KB, took 3% fewer cycles.)
    static var combShape: SignedCombShape { @inline(__always) get { SignedCombShape(teeth: 5, spacing: 4, blocks: 13, topTeeth: 4) } }

    /// ``multiplyBase(by:)`` with the comb at `comb`: a signed multi-comb, as the NIST curves' (`JacobianPoint.signedCombMultiply`), on a curve whose
    /// addition formula has no special cases.
    ///
    /// An odd number below 2²⁵⁶ has 256 binary digits that are all +1 or −1: digit i is +1 where bit i of (k + 2²⁵⁶ − 1) / 2 is set. [L]B is the
    /// identity, so an even k becomes k + L, which is odd.
    ///
    /// Each entry is read before the addition of the one before it, not when it's needed: the reading, some fifty cycles from digit to limbs on the
    /// vector units, then runs beside that addition (which fills the core's window of instructions: unasked, it began the reading only at its end).
    @unsafe @inline(never)
    static func multiplyBase(by k: InlineArray<6, UInt64>, comb: UnsafePointer<UInt64>) -> EdwardsPoint {
        let shape = combShape
        let order = Ed25519OrderModulus.modulus
        let isEven = (k[0] & 1) &- 1
        var carry: UInt64 = 0
        let k0 = P256Field.adc(k[0], order[0] & isEven, &carry), k1 = P256Field.adc(k[1], order[1] & isEven, &carry)
        let k2 = P256Field.adc(k[2], order[2] & isEven, &carry), k3 = P256Field.adc(k[3], order[3] & isEven, &carry)
        let digits: InlineArray<4, UInt64> = [k0 &>> 1 | k1 &<< 63, k1 &>> 1 | k2 &<< 63, k2 &>> 1 | k3 &<< 63, k3 &>> 1 | 1 &<< 63]

        // The passes from the top one, the blocks too: a pass has every fourth digit.
        let top = shape.blocks &- 1
        var row = everyFourthBit(of: digits, from: UInt64(shape.spacing &- 1))
        // Unsafe (here and below): block `index` of the shape's, inside the table.
        var sum = EdwardsPoint(unsafe combEntry(comb, block: top, row: row))
        var entry = unsafe combEntry(comb, block: top &- 1, row: row)
        // (Counted down to 0 by hand: ranges reversed left a `b.lo`, which the gate against branches on a carry forbids.)
        var pass = shape.spacing &- 1, block = top &- 1
        while true {
            while block != 0 {
                block &-= 1
                let next = unsafe combEntry(comb, block: block, row: row)
                sum = sum.adding(entry).extended
                entry = next
            }
            if pass == 0 { break }
            pass &-= 1
            block = top
            row = everyFourthBit(of: digits, from: UInt64(pass))
            let next = unsafe combEntry(comb, block: top, row: row)
            sum = sum.adding(entry).extended
            entry = next
            sum = EdwardsPoint.doubled(sum.x, sum.y, sum.z).extended
        }
        return sum.adding(entry).extended
    }

    /// Bits `first`, `first` + 4, `first` + 8, … of four words, side by side.
    @inline(__always)
    static func everyFourthBit(of words: InlineArray<4, UInt64>, from first: UInt64) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<4 {
            var bits = (words[index] &>> first) & 0x1111_1111_1111_1111
            bits = (bits | bits &>> 3) & 0x0303_0303_0303_0303
            bits = (bits | bits &>> 6) & 0x000F_000F_000F_000F
            bits = (bits | bits &>> 12) & 0x0000_00FF_0000_00FF
            bits = (bits | bits &>> 24) & 0xFFFF
            result |= bits &<< UInt64(16 &* index)
        }
        return result
    }

    /// The entry that a pass adds from block `block`, by `row`, the pass' digits: every entry of the block read under masks, and negated where the top
    /// tooth's digit is −1.
    @unsafe @inline(__always)
    static func combEntry(_ comb: UnsafePointer<UInt64>, block: Int, row: UInt64) -> AffineCachedPoint {
        let shape = combShape
        let top = UInt64(shape.teeth(ofBlock: block) &- 1), count = shape.entries(ofBlock: block)
        let bits = row &>> UInt64(block &* shape.teeth)
        let negative = (bits &>> top & 1) &- 1
        // Unsafe: the block's entries of 12 limbs, six vectors, inside the table that the caller promises.
        let v: InlineArray<6, SIMD2<UInt64>> = unsafe maskedEntry(comb + block &* shape.entries &* 12, count: count,
                                                                  digit: ((bits ^ negative) & UInt64(count &- 1)) &+ 1, used: 6)
        // −(x, y) is (−x, y): y + x and y − x trade places, and 2dxy is negated as ~t − 37, which is −t mod 2²⁵⁶ − 38. The lowest limb takes the 37
        // without a borrow: no entry's is above 2⁶⁴ − 38 (the tests check them all).
        let turned = optimizerBarrier(SIMD2<UInt64>(repeating: negative)), kept = ~turned
        let t0 = (v[4] ^ turned) &- (turned & SIMD2(37, 0)), t1 = v[5] ^ turned
        return AffineCachedPoint(sum: Curve25519Field(v[0] & kept | v[2] & turned, v[1] & kept | v[3] & turned),
                                 difference: Curve25519Field(v[2] & kept | v[0] & turned, v[3] & kept | v[1] & turned), t2d: Curve25519Field(t0, t1))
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

    /// The signed comb of ``Ed25519/multiplyBase(by:comb:)``.
    package static var comb: [UInt64] {
        var table: [UInt64] = []
        let points = Ed25519.combShape.points(
            from: base, adding: { $0.adding($1.cached, isNegative: false).extended }, doubling: { EdwardsPoint.doubled($0.x, $0.y, $0.z).extended },
            negating: { EdwardsPoint(x: $0.x.negated, y: $0.y, z: $0.z, t: $0.t.negated) }
        )
        for point in points {
            append(point, to: &table)
        }
        return table
    }

    /// [k]B, encoded, by the comb and by verification's combination of digits, for k below L, little-endian words: for the tests.
    package static func checkComb(_ k: InlineArray<4, UInt64>) -> (comb: InlineArray<4, UInt64>, reference: InlineArray<4, UInt64>) {
        let scalar: InlineArray<6, UInt64> = [k[0], k[1], k[2], k[3], 0, 0]
        let key = Ed25519.PublicKey(words: base.encoding.words, x: base.x)
        return (Ed25519.multiplyBase(by: scalar).encoding.words, Ed25519.combination(s: scalar, k: [0, 0, 0, 0, 0, 0], negated: key))
    }

    /// The tables Ed25519Tables.swift holds.
    package static var literalOddMultiples: [UInt64] { ed25519BaseOddMultiples }
    /// ``literalOddMultiples``' companion for signing.
    package static var literalComb: [UInt64] { ed25519BaseComb }
}
