internal import Bytes

// The NIST prime curves P-256 (secp256r1) and P-384 (secp384r1), y² = x³ − 3x + b over the integers mod p, both of
// prime order n (no cofactor): any point on the curve other than the identity generates the whole group, so
// checking that a public key is on the curve is all the validation it needs.
//
// Points are Jacobian (X : Y : Z), x = X/Z², y = Y/Z³, for both kinds of scalar multiplication:
// - Constant time, a variable point (ECDH): signed 5-bit Booth windows (digits −16…16, five doublings and one
//   addition a window) over a table of 1P…16P in affine coordinates, entries read under masks, and the addition formula's possible special
//   cases (an accumulator still at the identity, a zero digit, an addition that is a doubling) resolved by selection
//   rather than branches (`JacobianPoint.multiply`).
// - Constant time, the generator (signing, key generation, public keys): a signed multi-comb over literal tables (P-256: 11 of up to 32 affine entries,
//   21 KB; P-384: 16, 48 KB), read four times over with three doublings between, every entry of a table scanned under a mask (`signedCombMultiply`,
//   `SignedCombShape`); P-521 has the same (P521.swift).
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

    /// The curve's b, in the form the field stores.
    static var b: Field { get }
    /// The generator's coordinates.
    static var generator: AffinePoint<Self> { get }
    /// (p + 1) / 4: a square root is a power (both primes are 3 mod 4).
    static var squareRootExponent: InlineArray<6, UInt64> { get }
    /// n's limbs (for ECDSA's x mod n).
    static var order: InlineArray<6, UInt64> { get }
    /// The curve's object identifier, as keys name it.
    static var objectIdentifier: ASN1ObjectIdentifier { get }
    /// G, 3G, 5G, …, 127G in affine coordinates (as the field stores them, x's limbs then y's), for verification's width-7 NAF
    /// of u₁: literal data (ECGeneratorTables.swift), not computed on first use (a lazy global read in every
    /// verification).
    static var generatorOddMultiples: [UInt64] { get }
    /// The generator's signed multi-comb (``JacobianPoint/signedCombMultiply(_:by:)``): ``combShape``'s entries in affine coordinates, as
    /// ``generatorOddMultiples`` lays them out.
    static var generatorComb: [UInt64] { get }
    static var combShape: SignedCombShape { get }
}

/// A signed multi-comb: `blocks` blocks of `teeth` teeth, the top one of `topTeeth`, and `spacing` binary digits a tooth. Block j's tooth u holds
/// the digits spacing·(teeth·j + u) + v, one for each pass v.
struct SignedCombShape: Sendable {
    let teeth, spacing, blocks, topTeeth: Int

    @inline(__always)
    init(teeth: Int, spacing: Int, blocks: Int, topTeeth: Int) {
        self.teeth = teeth
        self.spacing = spacing
        self.blocks = blocks
        self.topTeeth = topTeeth
    }

    /// The digits, D: as many as the order has bits, or one fewer (``JacobianPoint/signedCombMultiply(_:by:)``).
    var digits: Int { @inline(__always) get { spacing &* (teeth &* (blocks &- 1) &+ topTeeth) } }
    @inline(__always)
    func teeth(ofBlock block: Int) -> Int { block == blocks &- 1 ? topTeeth : teeth }
    /// A block's entries: its top tooth is always +1, the entry negated where the digit is −1.
    @inline(__always)
    func entries(ofBlock block: Int) -> Int { 1 &<< (teeth(ofBlock: block) &- 1) }
    /// The entries of every block but the top one, and of all of them.
    var entries: Int { @inline(__always) get { 1 &<< (teeth &- 1) } }
    var allEntries: Int { @inline(__always) get { (blocks &- 1) &* entries &+ entries(ofBlock: blocks &- 1) } }
    /// The digit of block `block`'s tooth `tooth` in pass `pass`.
    @inline(__always)
    func position(block: Int, tooth: Int, pass: Int) -> Int { spacing &* (teeth &* block &+ tooth) &+ pass }

    /// `signedCombDigits(_:order:)` with this shape's top digit.
    @inline(__always)
    func digits<let words: Int>(
        of scalar: InlineArray<words, UInt64>, order: InlineArray<words, UInt64>
    ) -> (digits: InlineArray<9, UInt64>, wasEven: UInt64, negative: UInt64) {
        var result = signedCombDigits(scalar, order: order)
        result.digits[(digits &- 1) &>> 6] |= 1 &<< UInt64((digits &- 1) & 63)
        return result
    }

    /// The entry of block `block` that pass `pass` adds, counted from 1, and all ones where it's to be negated: the teeth's digits, the lowest
    /// first, all turned where the top one is −1.
    @inline(__always)
    func entry(of digits: InlineArray<9, UInt64>, block: Int, pass: Int) -> (digit: UInt64, turned: UInt64) {
        let teeth = teeth(ofBlock: block)
        var bits: UInt64 = 0
        if spacing == 4, self.teeth <= 6 {
            // The block's digits as one word, of which every fourth bit is the pass': moved together in pairs, then the pairs. (Which bits is public.)
            let first = position(block: block, tooth: 0, pass: pass), word = first &>> 6, shift = UInt64(first & 63)
            bits = digits[word] &>> shift
            if shift > 40, word < 8 { bits |= digits[word &+ 1] &<< (64 &- shift) }
            bits &= 0x11_1111
            bits = (bits | bits &>> 3) & 0x3_0303
            bits = (bits | bits &>> 6 | bits &>> 12) & (1 &<< UInt64(teeth) &- 1)
        } else {
            for tooth in 0..<teeth {
                let position = position(block: block, tooth: tooth, pass: pass)
                bits |= (digits[position &>> 6] &>> UInt64(position & 63) & 1) &<< UInt64(tooth)
            }
        }
        let turned = (bits &>> UInt64(teeth &- 1)) &- 1
        return (((bits ^ turned) & (1 &<< UInt64(teeth &- 1) &- 1)) &+ 1, turned)
    }

    /// The table's points, from the generator and its group's operations: block by block, entry m's tooth u added where m's bit u is set, else
    /// subtracted, the top tooth always added.
    func points<Point>(from generator: Point, adding: (Point, Point) -> Point, doubling: (Point) -> Point, negating: (Point) -> Point) -> [Point] {
        var points: [Point] = []
        points.reserveCapacity(allEntries)
        var power = generator
        for block in 0..<blocks {
            let teeth = teeth(ofBlock: block)
            var places: [Point] = []
            for _ in 0..<teeth {
                places.append(power)
                for _ in 0..<spacing {
                    power = doubling(power)
                }
            }
            // Entry 0: the top tooth less the others. Setting bit u adds twice tooth u.
            var block = [places[teeth &- 1]]
            for tooth in 0..<(teeth &- 1) {
                block[0] = adding(block[0], negating(places[tooth]))
            }
            for tooth in 0..<(teeth &- 1) {
                let twice = doubling(places[tooth])
                for index in 0..<(1 &<< tooth) {
                    block.append(adding(block[index], twice))
                }
            }
            points += block
        }
        return points
    }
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
    /// 256 digits: 43 additions and 3 doublings; 328 entries, 21 KB. (37 windows of 7 bits, 151 KB, took as long and 2% fewer instructions.)
    static var combShape: SignedCombShape { @inline(__always) get { SignedCombShape(teeth: 6, spacing: 4, blocks: 11, topTeeth: 4) } }
}

/// P-384 (secp384r1).
package enum P384Curve: PrimeCurve {
    package typealias Field = P384Field
    package typealias Scalar = P384Scalar
    typealias Hash = SHA384

    static var b: Field {
        @inline(__always) get {
            Field(words: [0x2A85_C8ED_D3EC_2AEF, 0xC656_398D_8A2E_D19D, 0x0314_088F_5013_875A,
                          0x181D_9C6E_FE81_4112, 0x988E_056B_E3F8_2D19, 0xB331_2FA7_E23E_E7E4])
        }
    }

    static var generator: AffinePoint<Self> {
        @inline(__always) get {
            AffinePoint(
                x: Field(words: [0x3A54_5E38_7276_0AB7, 0x5502_F25D_BF55_296C, 0x59F7_41E0_8254_2A38,
                                 0x6E1D_3B62_8BA7_9B98, 0x8EB1_C71E_F320_AD74, 0xAA87_CA22_BE8B_0537]),
                y: Field(words: [0x7A43_1D7C_90EA_0E5F, 0x0A60_B1CE_1D7E_819D, 0xE9DA_3113_B5F0_B8C0,
                                 0xF8F4_1DBD_289A_147C, 0x5D9E_98BF_9292_DC29, 0x3617_DE4A_9626_2C6F])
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
    package static var generatorComb: [UInt64] { p384GeneratorComb }
    static var combShape: SignedCombShape { @inline(__always) get { SignedCombShape(teeth: 6, spacing: 4, blocks: 16, topTeeth: 6) } }
}

// MARK: - Affine points

/// A point (x, y) on the curve, never the identity.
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
/// ``multiply(_:by:)`` uses `doubled(times:)` and `addingAffine(_:)`, which don't branch on them, with selections around them.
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
    /// Out of line, as ``addingAffine(_:)``: inlined into ``multiply(_:by:)``'s ladder, the field arithmetic's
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

    /// 2ⁿP, for n doublings in a row: Cohen, Miyaji, and Ono's modified Jacobian coordinates, which keep W = −3Z⁴ too.
    ///
    /// 4 multiplications and 4 squarings a doubling as in ``doubled``, but three deep and not four: 3X² + W is ready after one squaring, where 3(X − Z²)(X + Z²)
    /// takes a squaring and a multiplication, and W' = 16Y⁴·W waits for nothing. W costs two squarings at the start, and the last doubling has no use for
    /// a new one. (Five in a row, P-256, M3 Ultra: 1,325 → 1,244 cycles.) No special case, as there.
    @inline(never)
    func doubled(times count: Int) -> Self {
        var x = x, y = y, z = z
        let z4 = z.squared.squared
        var w = (z4.doubled + z4).negated
        for index in 0..<count {
            let twoY = y.doubled
            let xx = x.squared
            let fourGamma = twoY.squared
            let alpha = xx.doubled + (xx + w)
            let fourBeta = x * fourGamma
            let alphaSquared = alpha.squared
            let sixteenY4 = fourGamma.squared
            z = twoY * z
            x = alphaSquared - fourBeta.doubled
            let alphaTerm = alpha * (fourBeta - x)
            if index != count &- 1 { w = w * sixteenY4 }
            y = alphaTerm - sixteenY4.halved
        }
        return Self(x: x, y: y, z: z)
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
        let table = affineMultiples(of: point)
        var accumulator = Self.identity
        let windows = (C.byteCount &* 8 &+ 5) / 5
        for window in (0..<windows).reversed() {
            // Bits 5·window − 1 … 5·window + 4 (bit −1 is 0); a value v of the 6 bits gives digit ⌈v/2⌉ for v < 32
            // and −⌈(63 − v)/2⌉ above.
            let bits = windowBits(scalar, window: window)
            let sign = ~((bits &>> 5) &- 1)
            var digit = (64 &- bits &- 1) & sign | bits & ~sign
            digit = (digit &>> 1) &+ (digit & 1)
            // Read before the doublings, not after them, so that nothing waits for it.
            let (x, y) = table.span.withUnsafeBytes { bytes in
                // Unsafe: the 16 points' limbs, x's then y's each, read inside the closure.
                unsafe combSelect(bytes.baseAddress!.assumingMemoryBound(to: UInt64.self), count: 16, digit: digit)
            }
            let entry = Self(x: x, y: C.Field.select(y, y.negated, mask: 0 &- (sign & 1)), z: .one)
            if window != windows &- 1 {
                accumulator = accumulator.doubled(times: 5)
            }
            let (sum, doubling) = accumulator.addingAffine(x: x, y: entry.y)
            var result = sum
            if window == 0 {
                result = select(sum, accumulator.doubled, mask: doubling)
            }
            result = select(result, entry, mask: accumulator.z.zeroMask)
            accumulator = select(result, accumulator, mask: zeroMask(digit))
        }
        return accumulator
    }

    /// P, 2P, …, 16P in affine coordinates, with one inversion for all (Montgomery's trick): the ladder's additions are then mixed,
    /// 8M + 3S against 12M + 4S. The point is the other party's public key, so the inversion may take variable time; the scalar
    /// isn't used here. (Small multiples of a point of prime order n are distinct and never the identity.)
    @inline(never)
    static func affineMultiples(of point: AffinePoint<C>) -> InlineArray<16, AffinePoint<C>> {
        var multiples = InlineArray<16, Self>(repeating: Self(point))
        for index in 1..<16 {
            // Entry i is (i + 1)P.
            multiples[index] = index & 1 == 1 ? multiples[index &>> 1].doubled : multiples[index &- 1].addingAffine(x: point.x, y: point.y).0
        }
        // products[i] = Z₁⋯Zᵢ (Z₀ is 1); then back with the inverse of the whole product.
        var products = InlineArray<16, C.Field>(repeating: multiples[1].z)
        for index in 2..<16 {
            products[index] = ECVerification<C>.product(products[index &- 1], multiples[index].z)
        }
        var inverse = products[15].invertedVariableTime
        var table = InlineArray<16, AffinePoint<C>>(repeating: point)
        for index in (1..<16).reversed() {
            let zInverse = index > 1 ? ECVerification<C>.product(inverse, products[index &- 1]) : inverse
            inverse = ECVerification<C>.product(inverse, multiples[index].z)
            table[index] = ECVerification<C>.affine(multiples[index], zInverse: zInverse)
        }
        return table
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

    /// P + Q: "add-1998-cmo-2" (12M + 4S) with its products in independent pairs, as in ``doubled``,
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
        return affine(multiples)
    }

    /// Points, none the identity, in affine coordinates, with one inversion for all (Montgomery's trick).
    static func affine(_ points: [Self]) -> [AffinePoint<C>] {
        let count = points.count
        // prefix[i] = Z₀⋯Zᵢ; then walk back with the inverse of the whole product.
        var prefix = [C.Field](repeating: .one, count: count)
        var running = C.Field.one
        for index in 0..<count {
            running = running * points[index].z
            prefix[index] = running
        }
        var inverse = running.inverted
        var result = [AffinePoint<C>](repeating: C.generator, count: count)
        for index in (0..<count).reversed() {
            let zInverse = index > 0 ? inverse * prefix[index &- 1] : inverse
            inverse = inverse * points[index].z
            let zInverseSquared = zInverse.squared
            result[index] = AffinePoint(x: points[index].x * zInverseSquared, y: points[index].y * zInverseSquared * zInverse)
        }
        return result
    }
}

// MARK: - The generator's comb

extension JacobianPoint {
    /// k·G in constant time, for k below n (private keys, nonces), with the curve's comb.
    ///
    /// - Parameter scalar: k's limbs, least significant first: below n.
    static func multiplyGenerator(by scalar: InlineArray<6, UInt64>) -> Self {
        // The pointer reads below assume the whole comb: a curve whose table is short would read past it.
        precondition(C.generatorComb.count == C.combShape.allEntries &* 2 &* C.Field.limbCount, "The comb table has the wrong size")
        // Unsafe: the comb's literal storage, read inside the closure only, and as large as the shape says.
        return C.generatorComb.withUnsafeBufferPointer { buffer in
            unsafe signedCombMultiply(buffer.baseAddress!, by: scalar).product
        }
    }

    /// Entry `digit` (1…count) of the `count` at `entries`, a block of the comb, visiting all of them under masks: each entry's 2 × `limbs`
    /// limbs read as 128-bit vectors (`maskedEntry`; selecting limb by limb through the field type took twice the instructions).
    @unsafe @inline(never)
    static func combSelect(_ entries: UnsafePointer<UInt64>, count: Int, digit: UInt64) -> (C.Field, C.Field) {
        let limbs = C.Field.limbCount // a constant in each specialization
        // Up to 12 limbs (P-384's x and y): six vectors. As many are used as a coordinate has limbs: 2 × limbs, two to a vector.
        // Unsafe: the caller's `count` entries of 2 × `limbs` limbs.
        let sum: InlineArray<6, SIMD2<UInt64>> = unsafe maskedEntry(entries, count: count, digit: digit, used: limbs)
        var selected = InlineArray<12, UInt64>(repeating: 0)
        for vector in 0..<limbs {
            selected[2 &* vector] = sum[vector][0]
            selected[2 &* vector &+ 1] = sum[vector][1]
        }
        // Unsafe: the selected limbs, x's then y's, read inside the closure.
        return selected.span.withUnsafeBufferPointer { buffer in
            (unsafe C.Field(storedLimbs: buffer.baseAddress!), unsafe C.Field(storedLimbs: buffer.baseAddress! + limbs))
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

// MARK: - The signed multi-comb

extension JacobianPoint {
    /// k·G in constant time by a signed multi-comb (Mike Hamburg, "Fast and compact elliptic-curve cryptography", 3.3), for
    /// k below n. (Windows of 7 bits, an addition each and no doublings, take tables of 151 KB for P-256 and 338 KB for P-384.)
    ///
    /// An odd number below 2ᴰ has D binary digits that are all +1 or −1: digit i is +1 where bit i of (k + 2ᴰ − 1) / 2 is
    /// set. No digit is 0, so no entry needs a selection to leave the sum as it is, and a block's entries, sums of ±2ᵖG over
    /// its teeth's positions p, are needed only with the top tooth's sign +. The passes v go from the top, each doubling the
    /// sum and adding one entry a block, the top block first: spacing − 1 doublings, spacing × blocks − 1 additions.
    ///
    /// **No addition meets equal or opposite points, or the identity**, where the formula would be wrong. k is folded
    /// first: k′ is k or n − k, whichever is at most (n − 1) / 2 (the result negated), and then odd: k′ or k′ + 1 (G
    /// subtracted at the end). Take the sum so far as A·G and the entry as B·G, with integers A and B. Each is a signed sum
    /// of distinct powers of 2, over positions that the other hasn't (counted from pass v). So A, B, A + B, and A − B are signed sums
    /// of one or more distinct powers of 2, which are never 0. And their magnitudes are below n, so they aren't 0 mod n either.
    ///
    /// With one digit fewer than n has bits (P-521: D = 520, 2⁵²⁰ < n) that's all: every such sum is below 2ᴰ < n. With as many (P-256 and P-384:
    /// 2ᴰ⁻¹ < n < 2ᴰ, and k′ is below 2ᴰ⁻¹):
    /// - In a pass v ≥ 1 the powers are at most 2ᴰ⁻¹⁻ᵛ, so any such sum is below 2ᴰ⁻¹ < n.
    /// - In the last pass, the top two digits, D − 1 and D − 2, are already in A (spacing > 2). They are + and −: k′ or
    ///   k′ + 1 is an odd number below 2ᴰ⁻¹, and with both + the sum would be at least 2ᴰ⁻¹ + 1. So A ± B is
    ///   2ᴰ⁻¹ − 2ᴰ⁻² and distinct lower powers with any signs: between 0 and 2ᴰ⁻¹.
    ///
    /// The final subtraction: A is k′ + 1, between 1 and (n + 1) / 2, so A·G ≠ −G; it is G for k = 0
    /// alone, where the formula gives Z = 0, the identity, correctly.
    ///
    /// - Parameter scalar: k's limbs, least significant first: below n.
    /// - Returns: k·G, and what no scalar should set: all ones if any addition met equal points (for the tests).
    @unsafe
    static func signedCombMultiply(
        _ table: UnsafePointer<UInt64>, by scalar: InlineArray<6, UInt64>
    ) -> (product: Self, metEqualPoints: UInt64) {
        let shape = C.combShape
        let (digits, wasEven, negative) = shape.digits(of: scalar, order: C.order)
        var accumulator = Self.identity
        var equal: UInt64 = 0
        for pass in (0..<shape.spacing).reversed() {
            if pass != shape.spacing &- 1 { accumulator = accumulator.doubled }
            for index in (0..<shape.blocks).reversed() {
                // Unsafe: block `index`, inside the table.
                let entry = unsafe combEntry(table, digits, block: index, pass: pass)
                if pass == shape.spacing &- 1, index == shape.blocks &- 1 {
                    accumulator = Self(entry)
                } else {
                    let (sum, met) = accumulator.addingAffine(x: entry.x, y: entry.y)
                    accumulator = sum
                    equal |= met
                }
            }
        }
        let (less, met) = accumulator.addingAffine(x: C.generator.x, y: C.generator.y.negated)
        accumulator = select(accumulator, less, mask: wasEven)
        equal |= met & wasEven
        accumulator.y = C.Field.select(accumulator.y, accumulator.y.negated, mask: negative)
        return (accumulator, equal)
    }
}

extension JacobianPoint {
    /// What pass `pass` adds from block `block` of the comb at `table`: the entry, all of the block's read under masks, negated where the top tooth's
    /// digit is −1.
    @unsafe @inline(__always)
    static func combEntry(_ table: UnsafePointer<UInt64>, _ digits: InlineArray<9, UInt64>, block: Int, pass: Int) -> AffinePoint<C> {
        let shape = C.combShape
        let (digit, turned) = shape.entry(of: digits, block: block, pass: pass)
        // Unsafe: block `block`'s entries, inside the table, as the caller promises.
        let (x, y) = unsafe combSelect(table + block &* shape.entries &* 2 &* C.Field.limbCount, count: shape.entries(ofBlock: block), digit: digit)
        return AffinePoint(x: x, y: C.Field.select(y, y.negated, mask: turned))
    }
}

/// The ±1 digits of k, below the odd order n, folded and made odd (bit i set: digit i is +1; the top one, always +, is left to
/// ``SignedCombShape/digits(of:order:)``), and masks: whether 1 was added to
/// make it odd, and whether the product has to be negated: ``JacobianPoint/signedCombMultiply(_:by:)``. Constant time; out of line, so that a gate
/// can check it has no branch: LLVM has turned comparisons like this one into early exits (``borrowOut(_:_:_:)``).
@inline(never)
func signedCombDigits<let words: Int>(
    _ scalar: InlineArray<words, UInt64>, order n: InlineArray<words, UInt64>
) -> (digits: InlineArray<9, UInt64>, wasEven: UInt64, negative: UInt64) {
    // n − k, and whether k is above (n − 1) / 2, which is n ≫ 1.
    var opposite = scalar
    var borrow: UInt64 = 0, above: UInt64 = 0
    for index in 0..<words {
        (opposite[index], borrow) = subtractWithBorrow(n[index], scalar[index], borrow)
    }
    for index in 0..<words {
        let half = n[index] &>> 1 | (index &+ 1 < words ? n[index &+ 1] &<< 63 : 0)
        above = borrowOut(half, scalar[index], above)
    }
    let negative = 0 &- above
    var folded = scalar
    for index in 0..<words {
        folded[index] = scalar[index] & ~negative | opposite[index] & negative
    }
    // For an odd k′, (k′ + 2ᴰ − 1) / 2 is k′ ≫ 1 with bit D − 1 set; k′ + 1 for an even one shifts to the same bits.
    let wasEven = (folded[0] & 1) &- 1
    var digits: InlineArray<9, UInt64> = [0, 0, 0, 0, 0, 0, 0, 0, 0]
    for index in 0..<words {
        digits[index] = folded[index] &>> 1 | (index &+ 1 < words ? folded[index &+ 1] &<< 63 : 0)
    }
    return (digits, wasEven, negative)
}

/// Entry `digit` (1…count) of the `count` at `entries`, `used` vectors each, in constant time: every entry is read, and selected under a mask.
/// (Zero for a digit of 0.)
@unsafe @inline(__always)
func maskedEntry<let vectors: Int>(
    _ entries: UnsafePointer<UInt64>, count: Int, digit: UInt64, used: Int
) -> InlineArray<vectors, SIMD2<UInt64>> {
    var sum = InlineArray<vectors, SIMD2<UInt64>>(repeating: .zero)
    // Unsafe: the caller's `count` entries of `used` × 16 bytes, read as raw memory within them.
    let raw = unsafe UnsafeRawPointer(entries)
    // The mask from a vector compare (`cmeq`, constant time) of a running index with the digit.
    let target = SIMD2<UInt64>(repeating: digit), one = SIMD2<UInt64>(repeating: 1)
    let allOnes = SIMD2<UInt64>(repeating: ~0)
    var index = SIMD2<UInt64>.zero
    for entry in 0..<count {
        index &+= one
        // (Hidden from LLVM, which otherwise selects each limb by itself, through general registers, instead of with a `bit` a vector.)
        let mask = optimizerBarrier(SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== target))
        let base = entry &* used &* 16
        for vector in 0..<used {
            let limbs = unsafe raw.loadUnaligned(fromByteOffset: base &+ vector &* 16, as: SIMD2<UInt64>.self)
            #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
            sum[vector] = sum[vector] & ~mask | limbs & mask
            #else
            // Where the barrier hides nothing, the form that LLVM leaves in vectors: every entry but one adds nothing.
            sum[vector] |= limbs & mask
            #endif
        }
    }
    return sum
}

/// The curves' precomputed tables, made from their arithmetic (variable-time: the points are public): what
/// `CryptoTables` writes out as ECGeneratorTables.swift, and what the tests check that file against.
package enum ECGeneratorTables {
    /// The signed comb of ``JacobianPoint/signedCombMultiply(_:by:)``, x's limbs then y's for each of the shape's points.
    static func comb<C: PrimeCurve>(_: C.Type) -> [UInt64] {
        typealias Point = JacobianPoint<C>
        let points = C.combShape.points(from: Point(C.generator), adding: +, doubling: \.doubled, negating: \.negated)
        var table: [UInt64] = []
        table.reserveCapacity(points.count &* 2 &* C.Field.limbCount)
        for point in Point.affine(points) {
            point.x.appendStoredLimbs(to: &table)
            point.y.appendStoredLimbs(to: &table)
        }
        return table
    }

    /// G, 3G, …, 127G, x's limbs then y's: verification's table.
    static func oddMultiples<C: PrimeCurve>(_: C.Type) -> [UInt64] {
        var table: [UInt64] = []
        for point in JacobianPoint<C>.multiples(of: C.generator, count: 64, step: 2) {
            point.x.appendStoredLimbs(to: &table)
            point.y.appendStoredLimbs(to: &table)
        }
        return table
    }

    /// k·G by the curve's comb and by the ladder, each in X9.63 form (`nil`: the identity), for k below n, big-endian, and whether an
    /// addition of the comb's met equal points, which its formula can't add: for the tests, k = 0 included, which keys refuse.
    package static func checkP256Comb(scalar: RawSpan) -> (comb: [UInt8]?, ladder: [UInt8]?, metEqualPoints: Bool) { checkComb(P256Curve.self, scalar: scalar) }
    package static func checkP384Comb(scalar: RawSpan) -> (comb: [UInt8]?, ladder: [UInt8]?, metEqualPoints: Bool) { checkComb(P384Curve.self, scalar: scalar) }

    private static func checkComb<C: PrimeCurve>(_: C.Type, scalar: RawSpan) -> (comb: [UInt8]?, ladder: [UInt8]?, metEqualPoints: Bool) {
        typealias Point = JacobianPoint<C>
        func encoded(_ point: Point) -> [UInt8]? {
            guard let affine = point.affine else { return nil }
            var bytes = [UInt8](repeating: 0, count: 1 + 2 * C.byteCount)
            var output = bytes.mutableBytes
            affine.writeX963(to: &output)
            return bytes
        }
        let k = C.Scalar(bigEndian: scalar)!.canonicalWords
        let comb = C.generatorComb.withUnsafeBufferPointer { buffer in
            // Unsafe: the comb's literal storage, as large as its shape says (`multiplyGenerator` checks it).
            unsafe Point.signedCombMultiply(buffer.baseAddress!, by: k)
        }
        return (encoded(comb.product), encoded(.multiply(C.generator, by: k)), comb.metEqualPoints != 0)
    }

    /// The tables, by name, as ECGeneratorTables.swift holds them.
    package static var all: [(name: String, values: [UInt64])] {
        [
            ("p256GeneratorComb", comb(P256Curve.self)),
            ("p256GeneratorOddMultiples", oddMultiples(P256Curve.self)),
            ("p384GeneratorComb", comb(P384Curve.self)),
            ("p384GeneratorOddMultiples", oddMultiples(P384Curve.self)),
            ("p521GeneratorComb", P521Point.generatorCombTable()),
            ("p521GeneratorOddMultiples", P521Point.generatorOddMultiplesTable()),
        ]
    }

    /// The tables ECGeneratorTables.swift holds, by name (for the tests' comparison).
    package static var literal: [(name: String, values: [UInt64])] {
        [
            ("p256GeneratorComb", p256GeneratorComb),
            ("p256GeneratorOddMultiples", p256GeneratorOddMultiples),
            ("p384GeneratorComb", p384GeneratorComb),
            ("p384GeneratorOddMultiples", p384GeneratorOddMultiples),
            ("p521GeneratorComb", p521GeneratorComb),
            ("p521GeneratorOddMultiples", p521GeneratorOddMultiples),
        ]
    }
}

/// The width-w NAF of a scalar (`bits` bits at most): digits in (−2ʷ, 2ʷ), each odd or 0, `bits` + 1 of them (`count` is at least that), least
/// significant first. (BoringSSL's `ec_compute_wNAF`, with its modification that keeps the top digits positive so
/// no digit goes past `bits`.)
func nonAdjacentForm<let words: Int, let count: Int>(_ scalar: InlineArray<words, UInt64>, bits: Int, width w: Int) -> InlineArray<count, Int8> {
    var digits = InlineArray<count, Int8>(repeating: 0)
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
