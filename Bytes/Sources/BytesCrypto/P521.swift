public import Bytes

// P-521 (secp521r1): y² = x³ − 3x + b over the integers mod p = 2⁵²¹ − 1, of prime order n. Its own types rather than
// the generic `PrimeCurve` code of NISTCurves.swift and ECKeys.swift, whose scalars and coordinates are at most six
// 64-bit limbs (384 bits); the formulas, the constant-time ladder, and the signed multi-comb are the same as theirs.
//
// - Key generation, public keys and signing's k·G: a signed multi-comb over a table of 48 KB (`P521Point.multiplyGenerator`).
// - ECDH: signed 5-bit Booth windows (105 of them) over a table of 1P…16P, affine, read under masks, the special cases
//   chosen by masks (`P521Point.multiply`). n ≡ 9 mod 32, so unlike P-256 and P-384 the last window's addition can be a
//   doubling (k ≡ 2d for its digit d): the doubling is computed and selected there.
// - Verification, public: NAFs of u₁ (width 7) and u₂ (width 4) over affine odd multiples of G, from a static table, and of
//   Q, formulas that branch.
// - ECDSA with RFC 6979's nonces (HMAC_DRBG over the message's hash, SHA-512 for the curve), hedged with random data
//   by default.

// MARK: - Points

/// A point (X : Y : Z), x = X/Z², y = Y/Z³; Z = 0 is the identity.
package struct P521Point: Sendable, BitwiseCopyable {
    typealias Field = P521Field

    var x: Field
    var y: Field
    var z: Field

    @inline(__always)
    init(x: Field, y: Field, z: Field) {
        self.x = x
        self.y = y
        self.z = z
    }

    static var identity: Self { Self(x: .one, y: .one, z: .zero) }

    /// The generator.
    static var generator: (x: Field, y: Field) {
        // Gx and Gy (SEC 2, 2.6.1), big-endian words.
        let gx: InlineArray<9, UInt64> = [
            0xF97E_7E31_C2E5_BD66, 0x3348_B3C1_856A_429B, 0xFE1D_C127_A2FF_A8DE, 0xA14B_5E77_EFE7_5928, 0xF828_AF60_6B4D_3DBA,
            0x9C64_8139_053F_B521, 0x9E3E_CB66_2395_B442, 0x858E_06B7_0404_E9CD, 0x0000_0000_0000_00C6,
        ]
        let gy: InlineArray<9, UInt64> = [
            0x88BE_9476_9FD1_6650, 0x353C_7086_A272_C240, 0xC550_B901_3FAD_0761, 0x97EE_7299_5EF4_2640, 0x17AF_BD17_273E_662C,
            0x98F5_4449_579B_4468, 0x5C8A_5FB4_2C7D_1BD9, 0x3929_6A78_9A3B_C004, 0x0000_0000_0000_0118,
        ]
        return (Field(limbs: P521Words.split(gx)), Field(limbs: P521Words.split(gy)))
    }

    /// b (SEC 2, 2.6.1).
    static var b: Field {
        let words: InlineArray<9, UInt64> = [
            0xEF45_1FD4_6B50_3F00, 0x3573_DF88_3D2C_34F1, 0x1652_C0BD_3BB1_BF07, 0x5619_3951_EC7E_937B, 0xB8B4_8991_8EF1_09E1,
            0xA2DA_725B_99B3_15F3, 0x929A_21A0_B685_40EE, 0x953E_B961_8E1C_9A1F, 0x0000_0000_0000_0051,
        ]
        return Field(limbs: P521Words.split(words))
    }

    /// x³ − 3x + b.
    static func rightHandSide(_ x: Field) -> Field {
        let three = Field.one.doubled + .one
        return (x.squared - three) * x + b
    }

    var isIdentity: Bool { z.zeroMask != 0 }

    var negated: Self { Self(x: x, y: y.negated, z: z) }

    /// 2P: "dbl-2001-b" for a = −3. No special case (no point has y = 0; the identity's Z stays 0).
    var doubled: Self {
        @inline(never) get {
            let delta = z.squared
            let gamma = y.squared
            let beta = x * gamma
            let product = (x - delta) * (x + delta)
            let alpha = product.doubled + product
            let fourBeta = beta.doubled.doubled
            let x3 = alpha.squared - fourBeta.doubled
            let z3 = (y + z).squared - gamma - delta
            let y3 = alpha * (fourBeta - x3) - gamma.squared.doubled.doubled.doubled
            return Self(x: x3, y: y3, z: z3)
        }
    }

    /// P + Q by "add-2007-bl" without branches, and all ones in `doubling` when P = Q (neither the identity), where
    /// the sum is garbage. P = −Q gives Z = 0, the identity.
    @inline(never)
    func addingReportingDoubling(_ q: Self) -> (sum: Self, doubling: UInt64) {
        let z1z1 = z.squared
        let z2z2 = q.z.squared
        let u1 = x * z2z2
        let u2 = q.x * z1z1
        let s1 = y * q.z * z2z2
        let s2 = q.y * z * z1z1
        let h = u2 - u1
        let r = (s2 - s1).doubled
        let i = h.doubled.squared
        let j = h * i
        let v = u1 * i
        let x3 = r.squared - j - v.doubled
        let y3 = r * (v - x3) - (s1 * j).doubled
        let z3 = ((z + q.z).squared - z1z1 - z2z2) * h
        return (Self(x: x3, y: y3, z: z3), h.zeroMask & r.zeroMask)
    }

    @inline(__always)
    static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(x: .select(a.x, b.x, mask: mask), y: .select(a.y, b.y, mask: mask), z: .select(a.z, b.z, mask: mask))
    }

    /// P + Q for public points: branches on the identity and on equal points.
    static func +(p: Self, q: Self) -> Self {
        if p.isIdentity { return q }
        if q.isIdentity { return p }
        let (sum, doubling) = p.addingReportingDoubling(q)
        return doubling != 0 ? p.doubled : sum
    }

    /// A point that isn't the identity, by its coordinates.
    struct Affine: Sendable, BitwiseCopyable {
        var x, y: Field
    }

    /// P + (x, y) with the second point affine: `JacobianPoint.addingAffine`'s formula (8 multiplications, 3 squarings), without
    /// branches, and all ones where the points are equal (the result is then wrong). For P the identity the result is garbage; for
    /// opposite points it's the identity (Z = 0).
    @inline(never)
    func addingAffine(_ q: Affine) -> (sum: Self, doubling: UInt64) {
        let z1z1 = z.squared
        let h = q.x * z1z1 - x
        let r = q.y * (z * z1z1) - y
        let hh = h.squared
        let hhh = h * hh
        let v = x * hh
        let x3 = r.squared - hhh - v.doubled
        let y3 = r * (v - x3) - y * hhh
        return (Self(x: x3, y: y3, z: z * h), h.zeroMask & r.zeroMask)
    }

    /// P + Q for public points, Q affine: branches on the identity and on equal points.
    func adding(_ q: Affine) -> Self {
        if isIdentity { return Self(x: q.x, y: q.y, z: .one) }
        let (sum, doubling) = addingAffine(q)
        return doubling != 0 ? doubled : sum
    }

    /// The points in affine coordinates, by Montgomery's trick with one variable-time inversion: for public points, none of
    /// them the identity.
    @inline(never)
    static func affine<let count: Int>(_ points: InlineArray<count, Self>) -> InlineArray<count, Affine> {
        // products[i] = Z₀⋯Zᵢ; then back with the inverse of the whole product.
        var products = InlineArray<count, Field>(repeating: points[0].z)
        for index in 1..<count {
            products[index] = products[index &- 1] * points[index].z
        }
        var inverse = products[count &- 1].invertedVariableTime
        var result = InlineArray<count, Affine>(repeating: Affine(x: points[0].x, y: points[0].y))
        for index in (0..<count).reversed() {
            let zInverse = index > 0 ? inverse * products[index &- 1] : inverse
            inverse = inverse * points[index].z
            let zInverseSquared = zInverse.squared
            result[index] = Affine(x: points[index].x * zInverseSquared, y: points[index].y * zInverseSquared * zInverse)
        }
        return result
    }

    /// The 6 bits 5·window − 1 … 5·window + 4 of a scalar of nine limbs (bit −1 is 0).
    @inline(__always)
    static func windowBits(_ scalar: InlineArray<9, UInt64>, window: Int) -> UInt64 {
        let start = 5 &* window &- 1
        if start < 0 { return (scalar[0] &<< 1) & 0x3F }
        let limb = start &>> 6, shift = start & 63
        guard limb < 9 else { return 0 }
        var value = scalar[limb] &>> UInt64(shift)
        if shift > 58, limb &+ 1 < 9 { value |= scalar[limb &+ 1] &<< UInt64(64 &- shift) }
        return value & 0x3F
    }

    /// Entry `digit` (1…count) of the affine points at `entries`, eighteen limbs each: `maskedEntry`, in constant time.
    @unsafe @inline(__always)
    private static func select(_ entries: UnsafePointer<UInt64>, count: Int, digit: UInt64) -> Affine {
        // Unsafe: the caller's `count` entries.
        let v: InlineArray<9, SIMD2<UInt64>> = unsafe maskedEntry(entries, count: count, digit: digit, used: 9)
        return Affine(x: Field(limbs: [v[0][0], v[0][1], v[1][0], v[1][1], v[2][0], v[2][1], v[3][0], v[3][1], v[4][0]]),
                      y: Field(limbs: [v[4][1], v[5][0], v[5][1], v[6][0], v[6][1], v[7][0], v[7][1], v[8][0], v[8][1]]))
    }

    /// ``select(_:count:digit:)`` for the ladder's sixteen multiples and for a block of the comb.
    @unsafe @inline(never)
    static func tableSelect(_ entries: UnsafePointer<UInt64>, count: Int, digit: UInt64) -> Affine {
        // Unsafe: the caller's `count` entries.
        unsafe select(entries, count: count, digit: digit)
    }

    /// k·P in constant time, for k below n (canonical words): as `JacobianPoint.multiply` (ECCurve.swift), 105 windows of five
    /// doublings and one mixed addition. P is public, k isn't.
    static func multiply(x px: Field, y py: Field, by scalar: InlineArray<9, UInt64>) -> Self {
        var multiples = InlineArray<16, Self>(repeating: Self(x: px, y: py, z: .one))
        for index in 1..<16 {
            // Entry i is (i + 1)P: small multiples of a point of prime order are distinct and never the identity.
            multiples[index] = index & 1 == 1 ? multiples[index &>> 1].doubled : multiples[index &- 1].addingAffine(Affine(x: px, y: py)).sum
        }
        let table = affine(multiples)
        var accumulator = Self.identity
        let windows = 105
        for window in (0..<windows).reversed() {
            if window != windows &- 1 {
                accumulator = accumulator.doubled.doubled.doubled.doubled.doubled
            }
            let bits = windowBits(scalar, window: window)
            let sign = ~((bits &>> 5) &- 1)
            var digit = (64 &- bits &- 1) & sign | bits & ~sign
            digit = (digit &>> 1) &+ (digit & 1)
            // Unsafe: the table's sixteen points of eighteen limbs, nothing between them (`Affine` holds two arrays of nine).
            var entry = table.span.withUnsafeBytes { bytes in
                unsafe tableSelect(bytes.baseAddress!.assumingMemoryBound(to: UInt64.self), count: 16, digit: digit)
            }
            entry.y = Field.select(entry.y, entry.y.negated, mask: 0 &- (sign & 1))
            let (sum, doubling) = accumulator.addingAffine(entry)
            var result = sum
            if window == 0 {
                // Reachable for P-521 (n ≡ 9 mod 32): the accumulator equal to the entry.
                result = select(sum, accumulator.doubled, mask: doubling)
            }
            result = select(result, Self(x: entry.x, y: entry.y, z: .one), mask: accumulator.z.zeroMask)
            accumulator = select(result, accumulator, mask: zeroMask(digit))
        }
        return accumulator
    }

    /// The generator's comb: 520 digits, one fewer than n has bits; 88 additions and 7 doublings; 336 entries, 48 KB.
    static var comb: SignedCombShape { @inline(__always) get { SignedCombShape(teeth: 6, spacing: 8, blocks: 11, topTeeth: 5) } }

    /// k·G in constant time, for k below n.
    static func multiplyGenerator(by scalar: InlineArray<9, UInt64>) -> Self {
        precondition(p521GeneratorComb.count == comb.allEntries &* 18, "The comb table has the wrong size")
        // Unsafe: the comb's literal storage, read inside the closure only, and as large as its shape says.
        return p521GeneratorComb.withUnsafeBufferPointer { unsafe signedCombMultiply($0.baseAddress!, by: scalar).product }
    }

    /// k·G by the signed multi-comb of `JacobianPoint.signedCombMultiply`, which says how it works, and why no addition meets equal or opposite points, or
    /// the identity: every sum of the 520 digits' powers is below 2⁵²⁰ < n.
    ///
    /// - Returns: k·G, and all ones if any addition met equal points, which no scalar should do (for the tests).
    @unsafe
    static func signedCombMultiply(_ table: UnsafePointer<UInt64>, by scalar: InlineArray<9, UInt64>) -> (product: Self, metEqualPoints: UInt64) {
        let shape = comb
        let (digits, wasEven, negative) = shape.digits(of: scalar, order: P521Scalar.modulus)
        var accumulator = Self.identity
        var equal: UInt64 = 0
        for pass in (0..<shape.spacing).reversed() {
            if pass != shape.spacing &- 1 { accumulator = accumulator.doubled }
            for index in (0..<shape.blocks).reversed() {
                let (digit, turned) = shape.entry(of: digits, block: index, pass: pass)
                // Unsafe: block `index`'s entries, inside the table.
                var entry = unsafe tableSelect(table + index &* shape.entries &* 18, count: shape.entries(ofBlock: index), digit: digit)
                entry.y = Field.select(entry.y, entry.y.negated, mask: turned)
                if pass == shape.spacing &- 1, index == shape.blocks &- 1 {
                    accumulator = Self(x: entry.x, y: entry.y, z: .one)
                } else {
                    let (sum, met) = accumulator.addingAffine(entry)
                    accumulator = sum
                    equal |= met
                }
            }
        }
        let g = generator
        let (less, met) = accumulator.addingAffine(Affine(x: g.x, y: g.y.negated))
        accumulator = select(accumulator, less, mask: wasEven)
        equal |= met & wasEven
        accumulator.y = Field.select(accumulator.y, accumulator.y.negated, mask: negative)
        return (accumulator, equal)
    }

    /// The affine coordinates, or nil for the identity (constant-time but for that answer).
    var affine: (x: Field, y: Field)? {
        let inverse = z.inverted
        guard z.zeroMask == 0 else { return nil }
        let inverseSquared = inverse.squared
        return (x * inverseSquared, y * inverseSquared * inverse)
    }

    /// u₁G + u₂Q for verification (public values), by Shamir's trick: the NAF of u₁, of width 7, over the static table of G, 3G, …,
    /// 127G, and that of u₂, of width 4, over Q, 3Q, …, 15Q, made here.
    static func linearCombination(u1: InlineArray<9, UInt64>, u2: InlineArray<9, UInt64>, qx: Field, qy: Field) -> Self {
        let gDigits: InlineArray<522, Int8> = nonAdjacentForm(u1, bits: 521, width: 7)
        let qDigits: InlineArray<522, Int8> = nonAdjacentForm(u2, bits: 521, width: 4)
        var multiples = InlineArray<8, Self>(repeating: Self(x: qx, y: qy, z: .one))
        let twice = multiples[0].doubled
        for index in 1..<8 {
            multiples[index] = multiples[index &- 1] + twice
        }
        // (Small odd multiples of a point of prime order are never the identity.)
        let qTable = affine(multiples)
        precondition(p521GeneratorOddMultiples.count == 64 &* 18, "The odd-multiples table has the wrong size")
        // Unsafe: G's odd multiples (literal data), read inside the closure, at indices below 64 (the NAF's digits are odd and below 2⁷ in
        // magnitude).
        return p521GeneratorOddMultiples.withUnsafeBufferPointer { gTable in
            var accumulator = Self.identity
            for index in (0..<522).reversed() {
                if !accumulator.isIdentity { accumulator = accumulator.doubled }
                let g = Int(gDigits[index]), q = Int(qDigits[index])
                if g != 0 {
                    var entry = unsafe Affine(limbs: gTable.baseAddress! + ((g < 0 ? 0 &- g : g) &>> 1) &* 18)
                    if g < 0 { entry.y = entry.y.negated }
                    accumulator = accumulator.adding(entry)
                }
                if q != 0 {
                    var entry = qTable[(q < 0 ? 0 &- q : q) &>> 1]
                    if q < 0 { entry.y = entry.y.negated }
                    accumulator = accumulator.adding(entry)
                }
            }
            return accumulator
        }
    }
}

extension P521Point.Affine {
    /// From eighteen limbs of a table, x's then y's.
    @unsafe @inline(__always)
    init(limbs l: UnsafePointer<UInt64>) {
        // Unsafe: the caller's eighteen limbs.
        x = unsafe P521Field(limbs: [l[0], l[1], l[2], l[3], l[4], l[5], l[6], l[7], l[8]])
        y = unsafe P521Field(limbs: [l[9], l[10], l[11], l[12], l[13], l[14], l[15], l[16], l[17]])
    }
}

// MARK: - The generator's tables, as `CryptoTables` writes them out

extension P521Point {
    /// Limbs below p, x's then y's.
    private static func append(_ point: Self, to table: inout [UInt64]) {
        let (x, y) = point.affine!
        for coordinate in [x, y] {
            let limbs = coordinate.canonicalLimbs
            for index in 0..<9 {
                table.append(limbs[index])
            }
        }
    }

    /// The comb: block by block, as `ECGeneratorTables.comb`.
    static func generatorCombTable() -> [UInt64] {
        var table: [UInt64] = []
        for point in comb.points(from: Self(x: generator.x, y: generator.y, z: .one), adding: +, doubling: \.doubled, negating: \.negated) {
            append(point, to: &table)
        }
        return table
    }

    /// G, 3G, …, 127G.
    static func generatorOddMultiplesTable() -> [UInt64] {
        var point = Self(x: generator.x, y: generator.y, z: .one)
        let twice = point.doubled
        var table: [UInt64] = []
        for _ in 0..<64 {
            append(point, to: &table)
            point = point + twice
        }
        return table
    }

    /// k·G by the comb and by the ladder, each in X9.63 form (`nil`: the identity), for k below n, big-endian, and whether an addition of the
    /// comb's met equal points: for the tests, k = 0 included.
    package static func checkComb(scalar: RawSpan) -> (comb: [UInt8]?, ladder: [UInt8]?, metEqualPoints: Bool) {
        func encoded(_ point: Self) -> [UInt8]? {
            guard let (x, y) = point.affine else { return nil }
            var bytes = [UInt8](repeating: 4, count: 133)
            var output = bytes.mutableBytes
            x.write(bigEndianTo: &output, at: 1)
            y.write(bigEndianTo: &output, at: 67)
            return bytes
        }
        let k = P521Scalar(bigEndian: scalar)!.canonicalWords
        // Unsafe: the comb's literal storage.
        let comb = p521GeneratorComb.withUnsafeBufferPointer { unsafe signedCombMultiply($0.baseAddress!, by: k) }
        return (encoded(comb.product), encoded(multiply(x: generator.x, y: generator.y, by: k)), comb.metEqualPoints != 0)
    }
}

// MARK: - Encodings

/// P-521's encodings and the steps keys share.
enum P521Encoding {
    static var byteCount: Int { 66 }

    /// X9.63's uncompressed (04 ‖ x ‖ y, 133 bytes) or compressed (02/03 ‖ x, 67 bytes) point, checked on the curve.
    static func point(x963 bytes: RawSpan) throws(BytesError) -> (x: P521Field, y: P521Field) {
        guard bytes.byteCount > 0 else { throw .insufficientData }
        let prefix = bytes.byte(at: 0)
        switch prefix {
        case 0x04:
            guard bytes.byteCount == 133, let x = P521Field(bigEndian: bytes.extracting(1..<67)),
                  let y = P521Field(bigEndian: bytes.extracting(67..<133)),
                  y.squared.equalMask(P521Point.rightHandSide(x)) != 0 else { throw .invalidValue }
            return (x, y)
        case 0x02, 0x03:
            guard bytes.byteCount == 67, let x = P521Field(bigEndian: bytes.extracting(1..<67)) else { throw .invalidValue }
            let ySquared = P521Point.rightHandSide(x)
            let root = ySquared.squareRootCandidate
            guard root.squared.equalMask(ySquared) != 0 else { throw .invalidValue }
            let wantOdd = prefix == 0x03
            let y = root.isOdd == wantOdd ? root : root.negated
            guard y.isOdd == wantOdd else { throw .invalidValue }
            return (x, y)
        default:
            throw .invalidValue
        }
    }

    /// SubjectPublicKeyInfo: SEQUENCE { SEQUENCE { id-ecPublicKey, secp521r1 }, BIT STRING point }.
    static func point(subjectPublicKeyInfo der: RawSpan) throws(BytesError) -> (x: P521Field, y: P521Field) {
        try parseDER(der, .sequence) { info throws(BytesError) in
            try readECAlgorithm(&info, curve: .secp521r1)
            return try point(x963: info.readASN1BitString())
        }
    }

    /// bits2int(digest) mod n (RFC 6979, 2.3.2): the digest's leftmost 521 bits; shorter digests are their value.
    static func digestScalar(_ digest: RawSpan) -> P521Scalar {
        var padded = InlineArray<66, UInt8>(repeating: 0)
        let take = min(digest.byteCount, 66)
        for index in 0..<take {
            padded[66 &- take &+ index] = digest.byte(at: index)
        }
        var words = P521Words.read(padded.span.bytes)
        if digest.byteCount >= 66 {
            // 528 bits taken: drop the 7 lowest.
            for index in 0..<8 {
                words[index] = words[index] &>> 7 | words[index &+ 1] &<< 57
            }
            words[8] &>>= 7
        }
        return P521Scalar(reducing: words)
    }

    /// A scalar in [1, n − 1] from a big-endian magnitude of at most 66 significant bytes.
    static func signatureScalar(_ magnitude: RawSpan) throws(BytesError) -> P521Scalar {
        var padded = InlineArray<66, UInt8>(repeating: 0)
        do {
            var raw = padded.mutableBytes
            try leftPad(magnitude, to: 66, into: &raw)
        }
        guard let value = P521Scalar(bigEndian: padded.span.bytes), value.zeroMask == 0 else { throw .invalidValue }
        return value
    }
}

// MARK: - The public types

/// P-521 (secp521r1): ECDH and ECDSA with SHA-512.
///
/// ```swift
/// let key = P521.PrivateKey()
/// let secret = try key.sharedSecret(with: P521.PublicKey(x963Representation: peer))   // 66 bytes
/// let signature = key.signature(for: message)                                          // SHA-512, hedged RFC 6979
/// ```
///
/// What touches a private key runs in constant time (the scalar multiplication, the inversions, RFC 6979's HMAC);
/// verification handles public values only and branches on them.
public enum P521 {
    /// A public key: a point on the curve, never the identity.
    public struct PublicKey: Sendable, BitwiseCopyable, Equatable {
        let x: P521Field
        let y: P521Field

        init(x: P521Field, y: P521Field) {
            self.x = x
            self.y = y
        }

        /// A key from X9.63's uncompressed form, 04 ‖ x ‖ y (133 bytes), or the compressed one, 02 or 03 ‖ x (67).
        ///
        /// - Parameter x963Representation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, a coordinate of p or more, or a point not on
        ///   the curve.
        public init(x963Representation: RawSpan) throws(BytesError) {
            (x, y) = try P521Encoding.point(x963: x963Representation)
        }

        /// A key from a DER SubjectPublicKeyInfo naming P-521 (either point form): a certificate's key.
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm or curve, or an invalid point.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            (x, y) = try P521Encoding.point(subjectPublicKeyInfo: derRepresentation)
        }

        /// A key from PEM: a "PUBLIC KEY" block.
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            let der = try PEM.decode(pemRepresentation, label: "PUBLIC KEY")
            try self.init(derRepresentation: der.span.bytes)
        }

        /// 04 ‖ x ‖ y without allocating: 133 bytes.
        public var x963Bytes: InlineArray<133, UInt8> {
            inlineBytes { output in
                output.storeBytes(of: 0x04, toByteOffset: 0, as: UInt8.self)
                x.write(bigEndianTo: &output, at: 1)
                y.write(bigEndianTo: &output, at: 67)
            }
        }

        /// 04 ‖ x ‖ y: 133 bytes.
        public var x963Representation: [UInt8] {
            let bytes = x963Bytes
            return (0..<133).map { bytes[$0] }
        }

        /// 02 or 03 ‖ x: 67 bytes.
        public var compressedRepresentation: [UInt8] {
            let bytes: InlineArray<67, UInt8> = inlineBytes { output in
                output.storeBytes(of: y.isOdd ? 0x03 : 0x02, toByteOffset: 0, as: UInt8.self)
                x.write(bigEndianTo: &output, at: 1)
            }
            return (0..<67).map { bytes[$0] }
        }

        /// SubjectPublicKeyInfo DER, the point uncompressed.
        public var derRepresentation: [UInt8] {
            let point = x963Representation
            let bound = point.count &+ 1 &+ 2 &* ASN1ObjectIdentifier.maximumByteCount &+ 5 &* DERWriter.headerBound
            return DERWriter.encode(maximumByteCount: bound) { writer throws(BytesError) in
                try writer.writeASN1(.sequence) { info throws(BytesError) in
                    try info.writeASN1(.sequence) { algorithm throws(BytesError) in
                        try algorithm.writeASN1(.ecPublicKey)
                        try algorithm.writeASN1(.secp521r1)
                    }
                    try info.writeASN1BitString(point.span.bytes)
                }
            }
        }

        /// A "PUBLIC KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = derRepresentation
            return PEM.encode(der.span.bytes, label: "PUBLIC KEY")
        }

        /// Whether two keys are the same point.
        public static func ==(a: Self, b: Self) -> Bool { a.x.equalMask(b.x) != 0 && a.y.equalMask(b.y) != 0 }

        /// Whether `signature` is this key's ECDSA signature of a message with digest `digest` (of any hash: its
        /// leftmost 521 bits are used).
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - digest: The message's digest.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, digest: RawSpan) -> Bool {
            let e = P521Encoding.digestScalar(digest)
            let w = signature.s.invertedVariableTime // s is public.
            let u1 = (e * w).canonicalWords, u2 = (signature.r * w).canonicalWords
            let sum = P521Point.linearCombination(u1: u1, u2: u2, qx: x, qy: y)
            guard let point = sum.affine else { return false }
            // x mod n: x is below p < 2n.
            let reduced = P521Scalar(reducing: P521Words.join(point.x.canonicalLimbs))
            return reduced.equalMask(signature.r) != 0
        }

        /// Whether `signature` is this key's ECDSA signature of `message`, hashed with SHA-512.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - message: The signed message.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, for message: RawSpan) -> Bool {
            var hash = SHA512()
            hash.update(message)
            let digest = hash.finalize()
            return isValidSignature(signature, digest: digest.span.bytes)
        }
    }

    /// An ECDSA signature (r, s), both in [1, n − 1].
    public struct Signature: Sendable, Equatable {
        let r: P521Scalar
        let s: P521Scalar

        init(r: P521Scalar, s: P521Scalar) {
            self.r = r
            self.s = s
        }

        /// A signature from DER: an ECDSA-Sig-Value, strictly encoded.
        ///
        /// - Parameters:
        ///   - derRepresentation: The DER.
        ///   - allowingZeroPadding: Whether zero bytes may follow the sequence.
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, or r or s out of range.
        public init(derRepresentation: RawSpan, allowingZeroPadding: Bool = false) throws(BytesError) {
            var outer = AlignedBytesReader(derRepresentation)
            (r, s) = try outer.readASN1(.sequence) { values throws(BytesError) in
                try (P521Encoding.signatureScalar(values.readASN1UnsignedInteger()), P521Encoding.signatureScalar(values.readASN1UnsignedInteger()))
            }
            if allowingZeroPadding {
                let rest = outer.remainingBytes
                for index in 0..<rest.byteCount where rest.byte(at: index) != 0 {
                    throw .trailingData
                }
            } else {
                try outer.expectEnd()
            }
        }

        /// A signature from r ‖ s, 66 bytes each.
        ///
        /// - Parameter rawRepresentation: 132 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or r or s out of range.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 132 else { throw .invalidValue }
            r = try P521Encoding.signatureScalar(rawRepresentation.extracting(0..<66))
            s = try P521Encoding.signatureScalar(rawRepresentation.extracting(66..<132))
        }

        /// r ‖ s without allocating: 132 bytes.
        public var rawBytes: InlineArray<132, UInt8> {
            inlineBytes { output in
                r.write(bigEndianTo: &output, at: 0)
                s.write(bigEndianTo: &output, at: 66)
            }
        }

        /// r ‖ s: 132 bytes.
        public var rawRepresentation: [UInt8] {
            let bytes = rawBytes
            return (0..<132).map { bytes[$0] }
        }

        /// The ECDSA-Sig-Value DER.
        public var derRepresentation: [UInt8] {
            let values = rawRepresentation
            let r = values.span.bytes.extracting(0..<66), s = values.span.bytes.extracting(66..<132)
            let contents = DERWriter.unsignedIntegerByteCount(r) &+ DERWriter.unsignedIntegerByteCount(s)
            return DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
                try writer.writeASN1Header(.sequence, length: contents)
                try writer.writeASN1UnsignedInteger(r)
                try writer.writeASN1UnsignedInteger(s)
            }
        }

        /// Whether two signatures have the same r and s.
        public static func ==(a: Self, b: Self) -> Bool { a.r.equalMask(b.r) != 0 && a.s.equalMask(b.s) != 0 }
    }

    /// A private key d in [1, n − 1], with its public key dG.
    public struct PrivateKey: ECPrivateKeyContainer, Sendable, BitwiseCopyable {
        /// d, canonical words.
        let scalar: InlineArray<9, UInt64>
        /// dG.
        public let publicKey: PublicKey

        /// Clears d (and the public key with it) with a store the optimizer keeps: once the key is of no use any more. It can't be used afterwards; copies
        /// of it aren't reached, so don't make any. What an operation with the key leaves on the stack is cleared by the operation.
        public mutating func wipe() { secureZero(&self) }

        /// A random key from the system's secure generator.
        public init() {
            self = erasingDeadStack {
                var generator = SystemRandomNumberGenerator()
                return Self(using: &generator)
            }
        }

        static var curveIdentifier: ASN1ObjectIdentifier { .secp521r1 }
        static var scalarByteCount: Int { 66 }
        static var scalarTopByteMask: UInt8 { 1 }
        var x963PublicKey: [UInt8] { publicKey.x963Representation }

        /// A key from d, big-endian, 66 bytes.
        ///
        /// - Parameter bytes: 66 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or d of 0 or n or more.
        public init(rawRepresentation bytes: RawSpan) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in try Self(scalar: bytes) }
        }

        init(scalar bytes: RawSpan) throws(BytesError) {
            let (scalar, point) = try withDataIndependentTiming { () throws(BytesError) -> (InlineArray<9, UInt64>, (x: P521Field, y: P521Field)) in
                guard bytes.byteCount == 66, let value = P521Scalar(bigEndian: bytes), value.zeroMask == 0 else { throw .invalidValue }
                let scalar = value.canonicalWords
                guard let point = P521Point.multiplyGenerator(by: scalar).affine else { throw .invalidValue }
                return (scalar, point)
            }
            self.scalar = scalar
            publicKey = PublicKey(x: point.x, y: point.y)
        }

        /// A key from X9.63's private form: 04 ‖ x ‖ y ‖ d (199 bytes), the point d's.
        ///
        /// - Parameter x963Representation: 199 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, d out of range, or a point that isn't dG.
        public init(x963Representation: RawSpan) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in try Self(x963: x963Representation) }
        }

        /// A key from DER: SEC 1's ECPrivateKey or PKCS #8's PrivateKeyInfo.
        ///
        /// - Parameter der: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another curve, d out of range, or a mismatched public key.
        public init(derRepresentation der: RawSpan) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in try Self(der: der) }
        }

        /// A key from PEM: an "EC PRIVATE KEY" or a "PRIVATE KEY" block.
        ///
        /// - Parameter pem: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation pem: String) throws(BytesError) {
            self = try erasingDeadStack { () throws(BytesError) in try Self(pem: pem) }
        }

        /// Throws unless `encoded` (an X9.63 point) is this key's public key.
        func checkPublicKey(_ encoded: RawSpan) throws(BytesError) {
            guard try PublicKey(x963Representation: encoded) == publicKey else { throw .invalidValue }
        }

        /// d, big-endian: 66 bytes: the caller's to clear (``secureZero(_:)-([UInt8])``).
        public var rawRepresentation: [UInt8] { raw }

        /// Calls `body` with d (66 bytes, big-endian) in a buffer cleared afterwards.
        ///
        /// - Parameter body: What reads d; the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R { try withRaw(body) }

        func withRaw<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = InlineArray<66, UInt8>(repeating: 0)
            var output = bytes.mutableBytes
            P521Words.write(scalar, to: &output, at: 0)
            defer { secureZero(&output) }
            return try body(output.bytes)
        }

        /// SEC 1's ECPrivateKey DER, with the named curve and the public key: the caller's to clear.
        public var derRepresentation: [UInt8] { erasingDeadStack { sec1 } }

        /// An "EC PRIVATE KEY" PEM block of ``derRepresentation``. A `String`: nothing can clear it.
        public var pemRepresentation: String { erasingDeadStack { pem } }

        /// ECDH: the x coordinate of d·Q. Constant-time in d. Allocates nothing.
        ///
        /// - Parameter publicKey: The other party's key.
        /// - Returns: The shared secret: 66 bytes, big-endian, the caller's to clear.
        public func sharedSecret(with publicKey: PublicKey) -> InlineArray<66, UInt8> {
            erasingDeadStack { product(with: publicKey) }
        }

        private func product(with publicKey: PublicKey) -> InlineArray<66, UInt8> {
            var secret = InlineArray<66, UInt8>(repeating: 0)
            var bytes = secret.mutableBytes
            withDataIndependentTiming {
                // Q is on the curve (prime order) and d in [1, n − 1]: dQ isn't the identity.
                let product = P521Point.multiply(x: publicKey.x, y: publicKey.y, by: scalar)
                (product.x * product.z.inverted.squared).write(bigEndianTo: &bytes, at: 0)
            }
            return secret
        }

        /// ECDSA signature of `message`, hashed with SHA-512, with a hedged nonce (RFC 6979's with 32 random bytes
        /// mixed in). Constant-time in the key and nonce.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature.
        public func signature(for message: RawSpan) -> Signature {
            let random = ECPrivateKeyCore<P384Curve>.freshAdditionalData
            return signature(for: message, additionalData: random.span.bytes)
        }

        /// ECDSA signature of `message`, hashed with SHA-512, with RFC 6979's nonce and `additionalData` mixed in
        /// (empty: RFC 6979's deterministic signature).
        ///
        /// - Parameters:
        ///   - message: The message.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature(for message: RawSpan, additionalData: RawSpan) -> Signature {
            var hash = SHA512()
            hash.update(message)
            let digest = hash.finalize()
            return signature(digest: digest.span.bytes, hashedWith: SHA512.self, additionalData: additionalData)
        }

        /// ECDSA signature of a digest made with hash `H` (its leftmost 521 bits signed), the nonce RFC 6979's over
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

        private func signed<H: HashFunction>(digest: RawSpan, hashedWith _: H.Type, additionalData: RawSpan) -> Signature {
            let e = P521Encoding.digestScalar(digest)
            return withDataIndependentTiming {
                var nonces = withRaw { x in DeterministicNonces<P521Scalar, H, 66>(privateKey: x, digest: e, additionalData: additionalData) }
                defer { nonces.wipe() }
                while true {
                    if let signature = signatureSteps(e: e, nonce: nonces.next()) { return signature }
                }
            }
        }

        /// The signature of a digest with a given nonce k (66 bytes, big-endian): for known-answer tests and timing
        /// checks only.
        ///
        /// - Throws: `BytesError.invalidValue` for a nonce of another length, 0, or n or more.
        package func signature(digest: RawSpan, nonce: RawSpan) throws(BytesError) -> Signature {
            guard let k = P521Scalar(bigEndian: nonce), k.zeroMask == 0,
                  let signature = withDataIndependentTiming({ signatureSteps(e: P521Encoding.digestScalar(digest), nonce: k) })
            else { throw .invalidValue }
            return signature
        }

        /// r = x(kG) mod n, s = k⁻¹(e + rd); nil if either is 0.
        func signatureSteps(e: P521Scalar, nonce k: P521Scalar) -> Signature? {
            let point = P521Point.multiplyGenerator(by: k.canonicalWords)
            let x = point.x * point.z.inverted.squared
            let r = P521Scalar(reducing: P521Words.join(x.canonicalLimbs))
            let d = P521Scalar(canonicalWords: scalar)!
            let s = k.inverted * (e + r * d)
            guard r.zeroMask == 0, s.zeroMask == 0 else { return nil }
            return Signature(r: r, s: s)
        }
    }
}

extension P521Scalar: NonceScalar {
    package static var byteCount: Int { 66 }

    /// bits2int: the first 521 bits.
    package init?(nonceCandidate bytes: RawSpan) {
        var words = P521Words.read(bytes)
        for index in 0..<8 {
            words[index] = words[index] &>> 7 | words[index &+ 1] &<< 57
        }
        words[8] &>>= 7
        self.init(canonicalWords: words)
    }
}
