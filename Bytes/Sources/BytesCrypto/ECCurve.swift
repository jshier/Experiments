internal import Bytes

// The NIST prime curves P-256 (secp256r1) and P-384 (secp384r1), y² = x³ − 3x + b over the integers mod p, both of
// prime order n (no cofactor): any point on the curve other than the identity generates the whole group, so
// checking that a public key is on the curve is all the validation it needs.
//
// Points are Jacobian (X : Y : Z), x = X/Z², y = Y/Z³, for both kinds of scalar multiplication:
// - Constant time, a variable point (ECDH): signed 5-bit Booth windows (digits −16…16, five doublings and one
//   addition a window) over a table of 1P…16P, entries read under masks, and the addition formula's possible special
//   cases (an accumulator still at the identity, a zero digit, an addition that is a doubling) resolved by selection
//   rather than branches (`JacobianPoint.multiply`).
// - Constant time, the generator (signing, key generation, public keys): P-256's comb, 37 signed 7-bit windows over
//   literal tables of 64 affine entries each, every entry of a window scanned under a mask (`multiplyGenerator`,
//   `combSelect`); P-384, which has no comb, uses `multiply`.
// - Verification, where everything is public: width-w NAFs of both scalars (digits below 2ʷ, BoringSSL's convention),
//   a static table of G's odd multiples (affine, for mixed additions), and formulas that branch on their special
//   cases.
// (The first version used Renes, Costello, and Batina's complete projective formulas, branch-free by construction:
// doubling costs 8 multiplications and 3 squarings there against Jacobian's 3 and 5. Jacobian coordinates with the
// special cases masked removed 28% of ECDH's instructions: Benchmarks/RESULTS-ecc.md, "What worked".)

// MARK: - Moduli

/// P-256's field prime, p = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1.
package enum P256FieldModulus: MontgomeryModulus {
    package static var modulus: InlineArray<6, UInt64> {
        @inline(__always) get { [0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_FFFF_FFFF, 0, 0xFFFF_FFFF_0000_0001, 0, 0] }
    }

    package static var negativeInverse: UInt64 { @inline(__always) get { 1 } }
    package static var rSquared: InlineArray<6, UInt64> {
        @inline(__always) get { [0x0000_0000_0000_0003, 0xFFFF_FFFB_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFE, 0x0000_0004_FFFF_FFFD, 0, 0] }
    }

    package static var one: InlineArray<6, UInt64> {
        @inline(__always) get { [0x0000_0000_0000_0001, 0xFFFF_FFFF_0000_0000, 0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_FFFF_FFFE, 0, 0] }
    }

    package static var inversionExponent: InlineArray<6, UInt64> {
        @inline(__always) get { [0xFFFF_FFFF_FFFF_FFFD, 0x0000_0000_FFFF_FFFF, 0, 0xFFFF_FFFF_0000_0001, 0, 0] }
    }
}

/// P-256's group order n.
package enum P256OrderModulus: MontgomeryModulus {
    package static var modulus: InlineArray<6, UInt64> {
        @inline(__always) get { [0xF3B9_CAC2_FC63_2551, 0xBCE6_FAAD_A717_9E84, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000, 0, 0] }
    }

    package static var negativeInverse: UInt64 { @inline(__always) get { 0xCCD1_C8AA_EE00_BC4F } }
    package static var rSquared: InlineArray<6, UInt64> {
        @inline(__always) get { [0x8324_4C95_BE79_EEA2, 0x4699_799C_49BD_6FA6, 0x2845_B239_2B6B_EC59, 0x66E1_2D94_F3D9_5620, 0, 0] }
    }

    package static var one: InlineArray<6, UInt64> {
        @inline(__always) get { [0x0C46_353D_039C_DAAF, 0x4319_0552_58E8_617B, 0, 0x0000_0000_FFFF_FFFF, 0, 0] }
    }

    package static var inversionExponent: InlineArray<6, UInt64> {
        @inline(__always) get { [0xF3B9_CAC2_FC63_254F, 0xBCE6_FAAD_A717_9E84, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000, 0, 0] }
    }
}

/// P-384's field prime, p = 2³⁸⁴ − 2¹²⁸ − 2⁹⁶ + 2³² − 1.
package enum P384FieldModulus: MontgomeryModulus {
    package static var modulus: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0x0000_0000_FFFF_FFFF, 0xFFFF_FFFF_0000_0000, 0xFFFF_FFFF_FFFF_FFFE,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF]
        }
    }

    package static var negativeInverse: UInt64 { @inline(__always) get { 0x0000_0001_0000_0001 } }
    package static var rSquared: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0xFFFF_FFFE_0000_0001, 0x0000_0002_0000_0000, 0xFFFF_FFFE_0000_0000,
             0x0000_0002_0000_0000, 0x0000_0000_0000_0001, 0]
        }
    }

    package static var one: InlineArray<6, UInt64> {
        @inline(__always) get { [0xFFFF_FFFF_0000_0001, 0x0000_0000_FFFF_FFFF, 0x0000_0000_0000_0001, 0, 0, 0] }
    }

    package static var inversionExponent: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0x0000_0000_FFFF_FFFD, 0xFFFF_FFFF_0000_0000, 0xFFFF_FFFF_FFFF_FFFE,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF]
        }
    }
}

/// P-384's group order n.
package enum P384OrderModulus: MontgomeryModulus {
    package static var modulus: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0xECEC_196A_CCC5_2973, 0x581A_0DB2_48B0_A77A, 0xC763_4D81_F437_2DDF,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF]
        }
    }

    package static var negativeInverse: UInt64 { @inline(__always) get { 0x6ED4_6089_E88F_DC45 } }
    package static var rSquared: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0x2D31_9B24_19B4_09A9, 0xFF3D_81E5_DF1A_A419, 0xBC3E_483A_FCB8_2947,
             0xD40D_4917_4AAB_1CC5, 0x3FB0_5B7A_2826_6895, 0x0C84_EE01_2B39_BF21]
        }
    }

    package static var one: InlineArray<6, UInt64> {
        @inline(__always) get { [0x1313_E695_333A_D68D, 0xA7E5_F24D_B74F_5885, 0x389C_B27E_0BC8_D220, 0, 0, 0] }
    }

    package static var inversionExponent: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0xECEC_196A_CCC5_2971, 0x581A_0DB2_48B0_A77A, 0xC763_4D81_F437_2DDF,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF]
        }
    }
}

// MARK: - Curves

/// A curve's field: modular arithmetic and halving, which the doubling uses (8Y⁴ as (2Y)⁴ / 2).
protocol CurveField: ModularArithmetic {
    /// self / 2: constant-time.
    var halved: Self { get }
}

extension Residue: CurveField {
    /// self / 2: m added where self is odd (an odd modulus makes the sum even), then shifted right with the carry
    /// as the top bit. Constant time: the parity selects by mask.
    var halved: Self {
        @inline(__always) get {
            let mask = 0 &- (words[0] & 1)
            var sum = words
            var carry: UInt64 = 0
            for index in 0..<limbs {
                (sum[index], carry) = addWithCarry(words[index], M.modulus[index] & mask, carry)
            }
            var result = sum
            for index in 0..<limbs {
                let above = index &+ 1 < limbs ? sum[index &+ 1] : carry
                result[index] = sum[index] &>> 1 | above &<< 63
            }
            return Self(montgomeryWords: result)
        }
    }
}

/// A short Weierstrass curve with a = −3 and prime order: what the point arithmetic needs to know of one.
protocol PrimeCurve: Sendable {
    /// Integers mod p.
    associatedtype Field: CurveField
    /// Integers mod n.
    associatedtype Scalar: ModularArithmetic
    /// ECDSA's hash for the curve: SHA-256 for P-256, SHA-384 for P-384.
    associatedtype Hash: HashFunction

    /// The curve's b, in Montgomery form.
    static var b: Field { get }
    /// The generator's coordinates.
    static var generator: AffinePoint<Self> { get }
    /// (p + 1) / 4: a square root is a power (both primes are 3 mod 4).
    static var squareRootExponent: InlineArray<6, UInt64> { get }
    /// n's limbs (for ECDSA's x mod n).
    static var order: InlineArray<6, UInt64> { get }
    /// The curve's object identifier, as keys name it.
    static var objectIdentifier: ASN1ObjectIdentifier { get }
    /// G, 3G, 5G, …, 127G in affine coordinates (Montgomery form, x's limbs then y's), for verification's width-7 NAF
    /// of u₁: literal data (ECGeneratorTables.swift), not computed on first use (a lazy global read in every
    /// verification).
    static var generatorOddMultiples: [UInt64] { get }
    /// The generator's fixed-base comb (``JacobianPoint/multiplyGenerator(by:)``): for each 7-bit window i, 1·2⁷ⁱG …
    /// 64·2⁷ⁱG in affine coordinates, as ``generatorOddMultiples`` lays them out; empty where a curve has none (the
    /// ladder then).
    static var generatorComb: [UInt64] { get }
}

extension PrimeCurve {
    /// The size of a coordinate or scalar in bytes.
    @inline(__always) static var byteCount: Int { Field.byteCount }
}

/// P-256 (secp256r1, prime256v1).
package enum P256Curve: PrimeCurve {
    package typealias Field = P256Field
    package typealias Scalar = P256Scalar
    typealias Hash = SHA256

    static var b: Field {
        @inline(__always) get { Field(montgomery: [0xD89C_DF62_29C4_BDDF, 0xACF0_05CD_7884_3090, 0xE5A2_20AB_F721_2ED6, 0xDC30_061D_0487_4834, 0, 0]) }
    }

    static var generator: AffinePoint<Self> {
        @inline(__always) get {
            AffinePoint(
                x: Field(montgomery: [0x79E7_30D4_18A9_143C, 0x75BA_95FC_5FED_B601, 0x79FB_732B_7762_2510, 0x1890_5F76_A537_55C6, 0, 0]),
                y: Field(montgomery: [0xDDF2_5357_CE95_560A, 0x8B4A_B8E4_BA19_E45C, 0xD2E8_8688_DD21_F325, 0x8571_FF18_2588_5D85, 0, 0])
            )
        }
    }

    static var squareRootExponent: InlineArray<6, UInt64> {
        @inline(__always) get { [0, 0x0000_0000_4000_0000, 0x4000_0000_0000_0000, 0x3FFF_FFFF_C000_0000, 0, 0] }
    }

    static var order: InlineArray<6, UInt64> { @inline(__always) get { P256OrderModulus.modulus } }
    static var objectIdentifier: ASN1ObjectIdentifier { .prime256v1 }
    package static var generatorOddMultiples: [UInt64] { p256GeneratorOddMultiples }
    package static var generatorComb: [UInt64] { p256GeneratorComb }
}

/// P-384 (secp384r1).
package enum P384Curve: PrimeCurve {
    package typealias Field = Residue<6, P384FieldModulus>
    package typealias Scalar = Residue<6, P384OrderModulus>
    typealias Hash = SHA384

    static var b: Field {
        @inline(__always) get {
            Field(montgomery: [0x0811_8871_9D41_2DCC, 0xF729_ADD8_7A4C_32EC, 0x77F2_209B_1920_022E,
                               0xE337_4BEE_9493_8AE2, 0xB62B_21F4_1F02_2094, 0xCD08_114B_604F_BFF9])
        }
    }

    static var generator: AffinePoint<Self> {
        @inline(__always) get {
            AffinePoint(
                x: Field(montgomery: [0x3DD0_7566_49C0_B528, 0x20E3_78E2_A0D6_CE38, 0x879C_3AFC_541B_4D6E,
                                      0x6454_8684_59A3_0EFF, 0x812F_F723_614E_DE2B, 0x4D3A_ADC2_299E_1513]),
                y: Field(montgomery: [0x2304_3DAD_4B03_A4FE, 0xA1BF_A8BF_7BB4_A9AC, 0x8BAD_E756_2E83_B050,
                                      0xC6C3_5219_68F4_FFD9, 0xDD80_0226_3969_A840, 0x2B78_ABC2_5A15_C5E9])
            )
        }
    }

    static var squareRootExponent: InlineArray<6, UInt64> {
        @inline(__always) get {
            [0x0000_0000_4000_0000, 0xBFFF_FFFF_C000_0000, 0xFFFF_FFFF_FFFF_FFFF,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0x3FFF_FFFF_FFFF_FFFF]
        }
    }

    static var order: InlineArray<6, UInt64> { @inline(__always) get { P384OrderModulus.modulus } }
    static var objectIdentifier: ASN1ObjectIdentifier { .secp384r1 }
    package static var generatorOddMultiples: [UInt64] { p384GeneratorOddMultiples }
    package static var generatorComb: [UInt64] { [] }
}

// MARK: - Affine points

/// A point (x, y) on the curve, never the identity, coordinates in Montgomery form.
struct AffinePoint<C: PrimeCurve>: Sendable, BitwiseCopyable {
    var x: C.Field
    var y: C.Field

    @inline(__always)
    init(x: C.Field, y: C.Field) {
        self.x = x
        self.y = y
    }

    /// x³ − 3x + b: y², for a point on the curve.
    @inline(__always)
    static func rightHandSide(_ x: C.Field) -> C.Field {
        let three = C.Field.one.doubled + .one
        return (x.squared - three) * x + C.b
    }

    /// The point (x, y), or `nil` if it isn't on the curve.
    init?(validatingX x: C.Field, y: C.Field) {
        guard y.squared.equalMask(Self.rightHandSide(x)) != 0 else { return nil }
        self.init(x: x, y: y)
    }

    /// The point with coordinate x and y of the given parity, or `nil` if x³ − 3x + b isn't a square.
    init?(x: C.Field, yIsOdd: Bool) {
        let ySquared = Self.rightHandSide(x)
        let root = ySquared.power(C.squareRootExponent)
        guard root.squared.equalMask(ySquared) != 0 else { return nil }
        // A root of 0 (y = 0) has no odd form: −0 = 0, and the parity check below then fails, as it should.
        let y = root.isOdd == yIsOdd ? root : root.negated
        guard y.isOdd == yIsOdd else { return nil }
        self.init(x: x, y: y)
    }

    /// Parses X9.63's (SEC 1, 2.3.4) uncompressed form, 04 ‖ x ‖ y, or the compressed form, 02 or 03 (y's parity)
    /// ‖ x, and checks the point is on the curve. The identity's encoding (a single 00) is rejected.
    init(x963 bytes: RawSpan) throws(BytesError) {
        let count = C.byteCount
        guard bytes.byteCount > 0 else { throw .insufficientData }
        let prefix = bytes.byte(at: 0)
        switch prefix {
        case 0x04:
            guard bytes.byteCount == 1 &+ 2 &* count,
                  let x = C.Field(bigEndian: bytes.extracting(1..<(1 &+ count))),
                  let y = C.Field(bigEndian: bytes.extracting((1 &+ count)..<(1 &+ 2 &* count))),
                  let point = AffinePoint(validatingX: x, y: y)
            else { throw .invalidValue }
            self = point
        case 0x02, 0x03:
            guard bytes.byteCount == 1 &+ count,
                  let x = C.Field(bigEndian: bytes.extracting(1..<(1 &+ count))),
                  let point = AffinePoint(x: x, yIsOdd: prefix == 0x03)
            else { throw .invalidValue }
            self = point
        default:
            throw .invalidValue
        }
    }

    /// Writes 04 ‖ x ‖ y at the start of `output`: 1 + 2 × ``PrimeCurve/byteCount`` bytes.
    func writeX963(to output: inout MutableRawSpan) {
        output.storeBytes(of: 0x04, toByteOffset: 0, as: UInt8.self)
        x.write(bigEndianTo: &output, at: 1)
        y.write(bigEndianTo: &output, at: 1 &+ C.byteCount)
    }

    /// Writes 02 or 03 ‖ x at the start of `output`: 1 + ``PrimeCurve/byteCount`` bytes.
    func writeCompressed(to output: inout MutableRawSpan) {
        output.storeBytes(of: y.isOdd ? 0x03 : 0x02, toByteOffset: 0, as: UInt8.self)
        x.write(bigEndianTo: &output, at: 1)
    }
}

// MARK: - Jacobian points

/// A point (X : Y : Z) with x = X/Z² and y = Y/Z³; Z = 0 is the identity. `+` and `adding(_:)` branch on their
/// special cases (the identity, equal points), so they are for public values only (verification);
/// ``multiply(_:by:)`` uses `doubled` and `addingDistinct(_:)`, which don't branch, with selections around them.
struct JacobianPoint<C: PrimeCurve>: Sendable {
    var x: C.Field
    var y: C.Field
    var z: C.Field

    @inline(__always)
    init(x: C.Field, y: C.Field, z: C.Field) {
        self.x = x
        self.y = y
        self.z = z
    }

    @inline(__always)
    init(_ point: AffinePoint<C>) {
        self.init(x: point.x, y: point.y, z: .one)
    }

    static var identity: Self { @inline(__always) get { Self(x: .one, y: .one, z: .zero) } }

    var isIdentity: Bool { @inline(__always) get { z.zeroMask != 0 } }

    /// −P.
    var negated: Self { @inline(__always) get { Self(x: x, y: y.negated, z: z) } }

    /// 2P for a = −3, in BoringSSL's operations (4 multiplications, 4 squarings, ten additions, subtractions, and
    /// halvings): dbl-2001-b (3M + 5S) spent 16, and was 6% slower a doubling (390 against 367 cycles in a probe;
    /// the products are as fast alone, the additions between them are what cost). A prime-order curve has no point with y = 0,
    /// and the identity's Z stays 0, so there is no special case.
    ///
    /// Out of line, as ``addingDistinct(_:)``: inlined into ``multiply(_:by:)``'s ladder, the field arithmetic's
    /// `InlineArray` index checks stayed calls (5,383 of them, the ladder past the inliner's budget), and ECDH took
    /// 2.4× the instructions it had.
    var doubled: Self {
        @inline(never) get {
            // The products in independent pairs, next to each other in program order, so that two dependency chains are
            // in flight: 367 → 335 cycles a doubling in a probe, the instructions the same (2026-12-24). 8Y⁴ =
            // (4Y²)² / 2; Z₃ = 2YZ.
            let twoY = y.doubled
            let delta = z.squared
            let fourGamma = twoY.squared
            let product = (x - delta) * (x + delta)
            let fourBeta = x * fourGamma
            let alpha = product.doubled + product
            let z3 = twoY * z
            let alphaSquared = alpha.squared
            let x3 = alphaSquared - fourBeta.doubled
            let alphaTerm = alpha * (fourBeta - x3)
            let sixteenY4 = fourGamma.squared
            let y3 = alphaTerm - sixteenY4.halved
            return Self(x: x3, y: y3, z: z3)
        }
    }

    /// P + Q for P ≠ ±Q, neither the identity: "add-1998-cmo-2" (12M + 4S, seven additions and subtractions) without
    /// its special cases, so without branches. add-2007-bl (11M + 5S) spent 13 additions and was 8% slower.
    /// (The result is garbage with Z = 0 otherwise.) Out of line: see ``doubled``.
    @inline(__always)
    func addingDistinct(_ q: Self) -> Self { addingReportingDoubling(q).sum }

    /// ``addingDistinct(_:)``, and all ones in `doubling` when P = Q (neither the identity), where the sum is garbage
    /// and 2P is wanted (P = −Q gives Z = 0: the identity, correctly). Without branches.
    @inline(never)
    func addingReportingDoubling(_ q: Self) -> (sum: Self, doubling: UInt64) {
        // In independent pairs, as in ``doubled``: 608 → 566 cycles in a probe.
        let z1z1 = z.squared
        let z2z2 = q.z.squared
        let u1 = x * z2z2
        let u2 = q.x * z1z1
        let t1 = q.z * z2z2
        let t2 = z * z1z1
        let s1 = y * t1
        let s2 = q.y * t2
        let h = u2 - u1
        let r = s2 - s1
        let z1z2 = z * q.z
        let hh = h.squared
        let hhh = h * hh
        let v = u1 * hh
        let z3 = z1z2 * h
        let rr = r.squared
        let x3 = rr - hhh - v.doubled
        let rTerm = r * (v - x3)
        let s1hhh = s1 * hhh
        let y3 = rTerm - s1hhh
        return (Self(x: x3, y: y3, z: z3), h.zeroMask & r.zeroMask)
    }

    /// `b` where `mask` is all ones, `a` where it's 0: constant-time.
    @inline(__always)
    static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(x: .select(a.x, b.x, mask: mask), y: .select(a.y, b.y, mask: mask), z: .select(a.z, b.z, mask: mask))
    }

    /// k·P in constant time: signed 5-bit windows from the top (Booth's recoding, BoringSSL's `booth_recode_w5`: digits
    /// −16…16), each window's multiple |d|·P read from the table of 1P…16P by visiting every entry under a mask and
    /// negated under a mask, and the additions' special cases chosen with masks too. The same instructions run for
    /// every k: five doublings and one addition per window, 52 windows for P-256 (77 for P-384). (Unsigned 4-bit
    /// windows took 64 additions for P-256: 12 more, about 5% of an ECDH's products.)
    ///
    /// The special cases: an accumulator still at the identity (leading zero windows: the entry is the sum), a zero
    /// digit (the accumulator stays), and, in the last window only, the accumulator equal to the entry (the doubling).
    /// Before window j's addition the accumulator is 32k'·P, k' the signed digits above; for every window but the
    /// last, |32k'| < 2^(bits − 3) is far below n and the entry's |d| ≤ 16, so 32k' = ±d (mod n) only for k' = 0. In
    /// the last window 32k' = k − d: equal to the entry when k ≡ 2d, which for d < 0 means k = n − 2m with the last
    /// digit d = −m (1 ≤ m ≤ 16). A negative last digit is t − 32 for k's low five bits t, and t = (n − 2m) mod 32 =
    /// 32 − m means m ≡ n (mod 32): 17 for P-256's n (low byte 0x51), 19 for P-384's (0x73), both outside 1…16, so it
    /// can't happen for either curve. The doubling is still computed and selected there (one doubling an ECDH, 0.2%),
    /// so the ladder stays right for any order; the tests can't reach it. Opposite points need k ≡ 0. (They'd give Z = 0 from the formula: the
    /// identity, correctly.) Doubling needs no case: the identity's Z stays 0.
    ///
    /// - Parameter scalar: k's limbs, least significant first: below n, the curve's order.
    static func multiply(_ point: AffinePoint<C>, by scalar: InlineArray<6, UInt64>) -> Self {
        var table = InlineArray<17, Self>(repeating: .identity)
        table[1] = Self(point)
        for index in 2...16 {
            // Small multiples of a point of prime order n are distinct and never the identity.
            table[index] = index & 1 == 0 ? table[index &>> 1].doubled : table[index &- 1].addingDistinct(table[1])
        }
        var accumulator = Self.identity
        let windows = (C.byteCount &* 8 &+ 5) / 5
        for window in (0..<windows).reversed() {
            if window != windows &- 1 {
                accumulator = accumulator.doubled.doubled.doubled.doubled.doubled
            }
            // Bits 5·window − 1 … 5·window + 4 (bit −1 is 0); a value v of the 6 bits gives digit ⌈v/2⌉ for v < 32
            // and −⌈(63 − v)/2⌉ above.
            let bits = windowBits(scalar, window: window)
            let sign = ~((bits &>> 5) &- 1)
            var digit = (64 &- bits &- 1) & sign | bits & ~sign
            digit = (digit &>> 1) &+ (digit & 1)
            // (A NEON scan of the table, as `combSelect`'s, made no difference: 479.4 K instructions an ECDH against
            // 478.4 K, cycles within the noise, 2026-12-23.)
            var entry = Self.identity
            for index in 1...16 {
                entry = select(entry, table[index], mask: zeroMask(UInt64(index) ^ digit))
            }
            entry = Self(x: entry.x, y: C.Field.select(entry.y, entry.y.negated, mask: 0 &- (sign & 1)), z: entry.z)
            let (sum, doubling) = accumulator.addingReportingDoubling(entry)
            var result = sum
            if window == 0 {
                result = select(sum, accumulator.doubled, mask: doubling)
            }
            result = select(result, entry, mask: accumulator.z.zeroMask)
            accumulator = select(result, accumulator, mask: zeroMask(digit))
        }
        return accumulator
    }

    /// The 5-bit window `window`'s 6 bits of `scalar`: bits 5·window − 1 through 5·window + 4 (bits past the scalar's
    /// six limbs are 0).
    @inline(__always)
    static func windowBits(_ scalar: InlineArray<6, UInt64>, window: Int) -> UInt64 {
        let start = 5 &* window &- 1
        if start < 0 { return (scalar[0] &<< 1) & 0x3F }
        let limb = start &>> 6, shift = start & 63
        guard limb < 6 else { return 0 }
        var value = scalar[limb] &>> UInt64(shift)
        if shift > 58, limb &+ 1 < 6 { value |= scalar[limb &+ 1] &<< UInt64(64 &- shift) }
        return value & 0x3F
    }

    /// The affine x coordinate, X/Z², with a constant-time inversion. (0 for the identity.)
    var affineX: C.Field {
        x * z.inverted.squared
    }

    /// The affine point, or `nil` for the identity. Constant-time apart from that answer.
    var affine: AffinePoint<C>? {
        let inverse = z.inverted
        guard z.zeroMask == 0 else { return nil }
        let inverseSquared = inverse.squared
        return AffinePoint(x: x * inverseSquared, y: y * inverseSquared * inverse)
    }

    /// P + Q: "add-1998-cmo-2" (12M + 4S) with its products in independent pairs, as in ``addingReportingDoubling(_:)``,
    /// doubling when P = Q.
    static func +(p: Self, q: Self) -> Self {
        if p.isIdentity { return q }
        if q.isIdentity { return p }
        let z1z1 = p.z.squared
        let z2z2 = q.z.squared
        let u1 = p.x * z2z2
        let u2 = q.x * z1z1
        let t1 = q.z * z2z2
        let t2 = p.z * z1z1
        let s1 = p.y * t1
        let s2 = q.y * t2
        let h = u2 - u1
        let r = s2 - s1
        if h.zeroMask != 0 {
            return r.zeroMask != 0 ? p.doubled : .identity
        }
        let z1z2 = p.z * q.z
        let hh = h.squared
        let hhh = h * hh
        let v = u1 * hh
        let z3 = z1z2 * h
        let rr = r.squared
        let x3 = rr - hhh - v.doubled
        let rTerm = r * (v - x3)
        let s1hhh = s1 * hhh
        return Self(x: x3, y: rTerm - s1hhh, z: z3)
    }

    /// P + Q with Q affine: ``addingAffine(x:y:)``'s formula (8M + 3S, products in independent pairs), doubling when
    /// P = Q. Verification's additions: madd-2007-bl (7M + 4S) cost more cycles.
    func adding(_ q: AffinePoint<C>) -> Self {
        if isIdentity { return Self(q) }
        let z1z1 = z.squared
        let u2 = q.x * z1z1
        let t2 = z * z1z1
        let h = u2 - x
        let s2 = q.y * t2
        let r = s2 - y
        if h.zeroMask != 0 {
            return r.zeroMask != 0 ? doubled : .identity
        }
        let hh = h.squared
        let z3 = z * h
        let hhh = h * hh
        let v = x * hh
        let rr = r.squared
        let x3 = rr - hhh - v.doubled
        let rTerm = r * (v - x3)
        let yhhh = y * hhh
        return Self(x: x3, y: rTerm - yhhh, z: z3)
    }

    /// P, (1 + step)P, (1 + 2·step)P, … (`count` of them) in affine coordinates, with one inversion for all
    /// (Montgomery's trick): the odd multiples with `step` 2, all of them with 1. For making tables (variable-time).
    static func multiples(of point: AffinePoint<C>, count: Int, step: Int) -> [AffinePoint<C>] {
        var multiples = [Self(point)]
        multiples.reserveCapacity(count)
        let increment = step == 2 ? Self(point).doubled : Self(point)
        for index in 1..<count {
            multiples.append(multiples[index &- 1] + increment)
        }
        // prefix[i] = Z₀⋯Zᵢ; then walk back with the inverse of the whole product.
        var prefix = [C.Field](repeating: .one, count: count)
        var running = C.Field.one
        for index in 0..<count {
            running = running * multiples[index].z
            prefix[index] = running
        }
        var inverse = running.inverted
        var result = [AffinePoint<C>](repeating: point, count: count)
        for index in (0..<count).reversed() {
            let zInverse = index > 0 ? inverse * prefix[index &- 1] : inverse
            inverse = inverse * multiples[index].z
            let zInverseSquared = zInverse.squared
            result[index] = AffinePoint(x: multiples[index].x * zInverseSquared, y: multiples[index].y * zInverseSquared * zInverse)
        }
        return result
    }
}

// MARK: - The generator's fixed-base comb

extension JacobianPoint {
    /// The comb's windows: 7 bits each, signed (Booth's recoding), covering the scalar's bits and one more: 37 for
    /// P-256, 55 for P-384.
    static var combWindows: Int { @inline(__always) get { (C.byteCount &* 8 &+ 7) / 7 } }
    /// Each window's table: 1, 2, …, 64 times its weight 2⁷ⁱG.
    static var combEntries: Int { @inline(__always) get { 64 } }

    /// k·G in constant time, for k below n (private keys, nonces): with the curve's comb (``PrimeCurve/generatorComb``),
    /// one mixed addition per window and no doublings; without one, ``multiply(_:by:)``.
    ///
    /// Each window's signed digit d (|d| ≤ 64; Booth's recoding of bits 7i − 1 … 7i + 6, BoringSSL's `booth_recode_w7`)
    /// selects |d|·2⁷ⁱG by visiting all 64 entries under a mask, negates it under a mask when d < 0, and adds it with the
    /// branch-free formula. Its special cases, chosen with masks: an accumulator still at the identity (the entry is the
    /// sum), a zero digit (the accumulator stays), and, in the last window only, the accumulator equal to the entry (the
    /// doubling). Before the last window the sum of the windows so far, below 64/127 · 2⁷ⁱ in magnitude, is less than
    /// any entry |d|·2⁷ⁱ ≥ 2⁷ⁱ, and their sum or difference is below 65 · 2⁷ⁱ < n (the window below the last: 7i ≤ 245
    /// for P-256, 371 for P-384), so neither equal nor opposite points meet there. In the last window they'd meet for
    /// k ≡ 2·d·2⁷ⁱ (d that window's digit); for P-256 no such k has d as its top digit (an exhaustive check in review
    /// found none for d = 1…64), so the doubling computed and selected there is defensive (one doubling a call), kept
    /// so the comb stays right for any curve's tables.
    /// (Opposite points give Z = 0 from the formula: the identity, correctly.)
    ///
    /// - Parameter scalar: k's limbs, least significant first: below n.
    static func multiplyGenerator(by scalar: InlineArray<6, UInt64>) -> Self {
        let table = C.generatorComb
        guard !table.isEmpty else { return multiply(C.generator, by: scalar) }
        // The pointer reads below assume the whole comb: a curve whose table is short would read past it.
        precondition(table.count == combWindows &* combEntries &* 2 &* C.Field.limbCount, "The comb table has the wrong size")
        // Unsafe: the comb's literal storage, read inside the closure only (see `combMultiply`).
        return table.withUnsafeBufferPointer { buffer in
            unsafe combMultiply(buffer.baseAddress!, by: scalar)
        }
    }

    /// ``multiplyGenerator(by:)`` with the comb at `table`: ``combWindows`` × ``combEntries`` entries of 2 ×
    /// `limbCount` limbs.
    @unsafe
    static func combMultiply(_ table: UnsafePointer<UInt64>, by scalar: InlineArray<6, UInt64>) -> Self {
        let limbs = C.Field.limbCount
        let stride = 2 &* limbs
        let windows = combWindows
        var accumulator = Self.identity
        for window in 0..<windows {
            // Bits 7i − 1 … 7i + 6 (bit −1 is 0): the window and the top bit of the one below.
            let bits = combBits(scalar, window: window)
            // Booth's recoding: a value v of the 8 bits gives digit ⌈v/2⌉ for v < 128 and −⌈(255 − v)/2⌉ above.
            let sign = ~((bits &>> 7) &- 1)
            var digit = (256 &- bits &- 1) & sign | bits & ~sign
            digit = (digit &>> 1) &+ (digit & 1)
            let negative = 0 &- (sign & 1)
            // Unsafe: the window's 64 entries, inside the table (see `combEntries`).
            let (x, y) = unsafe combSelect(table + window &* combEntries &* stride, digit: digit)
            let entryY = C.Field.select(y, y.negated, mask: negative)
            let (sum, doubling) = accumulator.addingAffine(x: x, y: entryY)
            var result = sum
            if window == windows &- 1 {
                result = select(sum, accumulator.doubled, mask: doubling)
            }
            result = select(result, Self(x: x, y: entryY, z: .one), mask: accumulator.z.zeroMask)
            accumulator = select(result, accumulator, mask: zeroMask(digit))
        }
        return accumulator
    }

    /// The comb window `window`'s 8 bits of `scalar`: bits 7·window − 1 through 7·window + 6.
    @inline(__always)
    static func combBits(_ scalar: InlineArray<6, UInt64>, window: Int) -> UInt64 {
        let start = 7 &* window &- 1
        if start < 0 { return (scalar[0] &<< 1) & 0xFF }
        let limb = start &>> 6, shift = start & 63
        var value = scalar[limb] &>> UInt64(shift)
        if shift > 56, limb &+ 1 < 6 { value |= scalar[limb &+ 1] &<< UInt64(64 &- shift) }
        return value & 0xFF
    }

    /// The entry `digit` (1…64; 0 selects nothing: zeros) of the window at `entries`, visiting all 64 under masks: each
    /// entry's 2 × `limbs` limbs read as 128-bit vectors and ANDed with the mask into the accumulator (NEON loads,
    /// `and`, `orr`; selecting limb by limb through the field type took twice the instructions).
    @unsafe @inline(never)
    static func combSelect(_ entries: UnsafePointer<UInt64>, digit: UInt64) -> (C.Field, C.Field) {
        let limbs = C.Field.limbCount // a constant in each specialization
        // Up to 12 limbs (P-384's x and y): six vectors.
        var sum = InlineArray<6, SIMD2<UInt64>>(repeating: .zero)
        let vectors = limbs // 2 × limbs limbs, two to a vector
        // Unsafe: the window's 64 entries of 2 × `limbs` limbs, read as raw memory within them.
        let raw = unsafe UnsafeRawPointer(entries)
        // The mask from a vector compare (`cmeq`, constant time) of a running index with the digit.
        let target = SIMD2<UInt64>(repeating: digit), one = SIMD2<UInt64>(repeating: 1)
        let allOnes = SIMD2<UInt64>(repeating: ~0)
        var index = SIMD2<UInt64>.zero
        for entry in 0..<64 {
            index &+= one
            let mask = SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== target)
            let base = entry &* vectors &* 16
            for vector in 0..<vectors {
                sum[vector] |= unsafe raw.loadUnaligned(fromByteOffset: base &+ vector &* 16, as: SIMD2<UInt64>.self) & mask
            }
        }
        var selected = InlineArray<12, UInt64>(repeating: 0)
        for vector in 0..<vectors {
            selected[2 &* vector] = sum[vector][0]
            selected[2 &* vector &+ 1] = sum[vector][1]
        }
        // Unsafe: the selected limbs, x's then y's, read inside the closure.
        return selected.span.withUnsafeBufferPointer { buffer in
            (unsafe C.Field(montgomeryLimbs: buffer.baseAddress!), unsafe C.Field(montgomeryLimbs: buffer.baseAddress! + limbs))
        }
    }

    /// P + (x, y) with the second point affine: add-1998-cmo-2 with Z₂ = 1 (8 multiplications, 3 squarings, seven additions and
    /// subtractions; madd-2007-bl's 7M + 4S spent 14) without branches, and
    /// all ones where the points are equal (the formula's result is then wrong: the caller doubles instead). For P the
    /// identity the result is garbage; for opposite points it's the identity (Z = 0).
    @inline(never)
    func addingAffine(x x2: C.Field, y y2: C.Field) -> (Self, doubling: UInt64) {
        // In independent pairs, as in ``doubled``.
        let z1z1 = z.squared
        let u2 = x2 * z1z1
        let t2 = z * z1z1
        let h = u2 - x
        let s2 = y2 * t2
        let hh = h.squared
        let r = s2 - y
        let hhh = h * hh
        let v = x * hh
        let z3 = z * h
        let rr = r.squared
        let x3 = rr - hhh - v.doubled
        let rTerm = r * (v - x3)
        let yhhh = y * hhh
        let y3 = rTerm - yhhh
        return (Self(x: x3, y: y3, z: z3), h.zeroMask & r.zeroMask)
    }
}

/// The curves' precomputed tables, made from their arithmetic (variable-time: the points are public): what
/// `CryptoTables` writes out as ECGeneratorTables.swift, and what the tests check that file against.
package enum ECGeneratorTables {
    /// The comb of ``JacobianPoint/multiplyGenerator(by:)``: window by window, 1·2⁷ⁱG … 64·2⁷ⁱG, x's limbs then y's.
    static func comb<C: PrimeCurve>(_: C.Type) -> [UInt64] {
        typealias Point = JacobianPoint<C>
        var table: [UInt64] = []
        table.reserveCapacity(Point.combWindows &* Point.combEntries &* 2 &* C.Field.limbCount)
        var base = Point(C.generator)
        for _ in 0..<Point.combWindows {
            for point in Point.multiples(of: base.affine!, count: Point.combEntries, step: 1) {
                point.x.appendMontgomeryLimbs(to: &table)
                point.y.appendMontgomeryLimbs(to: &table)
            }
            for _ in 0..<7 {
                base = base.doubled
            }
        }
        return table
    }

    /// G, 3G, …, 127G, x's limbs then y's: verification's table.
    static func oddMultiples<C: PrimeCurve>(_: C.Type) -> [UInt64] {
        var table: [UInt64] = []
        for point in JacobianPoint<C>.multiples(of: C.generator, count: 64, step: 2) {
            point.x.appendMontgomeryLimbs(to: &table)
            point.y.appendMontgomeryLimbs(to: &table)
        }
        return table
    }

    /// The tables, by name, as ECGeneratorTables.swift holds them.
    package static var all: [(name: String, values: [UInt64])] {
        [
            ("p256GeneratorComb", comb(P256Curve.self)),
            ("p256GeneratorOddMultiples", oddMultiples(P256Curve.self)),
            ("p384GeneratorOddMultiples", oddMultiples(P384Curve.self)),
        ]
    }

    /// The tables ECGeneratorTables.swift holds, by name (for the tests' comparison).
    package static var literal: [(name: String, values: [UInt64])] {
        [
            ("p256GeneratorComb", p256GeneratorComb),
            ("p256GeneratorOddMultiples", p256GeneratorOddMultiples),
            ("p384GeneratorOddMultiples", p384GeneratorOddMultiples),
        ]
    }
}

/// The width-w NAF of a scalar (`bits` bits at most): digits in (−2ʷ, 2ʷ), each odd or 0, `bits` + 1 of them, least
/// significant first. (BoringSSL's `ec_compute_wNAF`, with its modification that keeps the top digits positive so
/// no digit goes past `bits`.)
func nonAdjacentForm(_ scalar: InlineArray<6, UInt64>, bits: Int, width w: Int) -> InlineArray<385, Int8> {
    var digits = InlineArray<385, Int8>(repeating: 0)
    let bit = 1 &<< w, nextBit = bit &<< 1, mask = nextBit &- 1
    func bitAt(_ index: Int) -> Int {
        index < bits ? Int(truncatingIfNeeded: (scalar[index &>> 6] &>> UInt64(index & 63)) & 1) : 0
    }
    var window = Int(truncatingIfNeeded: scalar[0]) & mask
    for index in 0...bits {
        var digit = 0
        if window & 1 != 0 {
            if window & bit != 0 {
                digit = index &+ w &+ 1 >= bits ? window & (mask &>> 1) : window &- nextBit
            } else {
                digit = window
            }
            window &-= digit
        }
        digits[index] = Int8(truncatingIfNeeded: digit)
        window &>>= 1
        window &+= bit &* bitAt(index &+ w &+ 1)
    }
    return digits
}
