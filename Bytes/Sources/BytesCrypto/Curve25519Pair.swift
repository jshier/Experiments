#if HardwareCrypto && arch(arm64) && !Portable
import Bytes
internal import CBytesCrypto

// Two elements of Curve25519's field in the vector registers, for X25519's ladder (X25519Lanes.swift), which has the vector units work on one of its points while the
// multipliers of the general registers work on the other.
//
// An element is ten limbs of 26 and 25 bits in turn (limb i counts 2^⌈25.5 i⌉), so that products of limbs, and sums of ten of them, fit in 64 bits. The two
// elements' limbs are side by side: a vector of four has limb 2k of both and then limb 2k + 1 of both, and one `smlal` makes a product for each.
//
// Limbs are signed. How large they may be, in bits (even limbs; odd ones are one bit less unless it says so), E for "and up to 2¹² more":
//
// - A product or a square gives limbs of 26 E. A square's and `Curve25519Multiplier`'s aren't negative; a product's may be, down to −2¹².
// - A product takes a first factor of 27 E and a second of 26, whose odd limbs may have 26 too.
// - A square takes 26 E, so a sum of two elements has p taken off first (`sumAndDifference`).
//
// Factors of 19 or 38 (what wraps past 2²⁵⁵ counts 19 times) are on a factor of 26 bits, which leaves 30.25 of a signed word's 31. The largest column is below 2⁶¹.

/// Ten limbs of two elements of Curve25519's field: [first's 2k, second's 2k, first's 2k + 1, second's 2k + 1] in `vk`. Everything here is constant-time.
package struct Curve25519Pair {
    var v0, v1, v2, v3, v4: SIMD4<Int32>

    /// The ten sums of products that two elements' limbs make, before any carry: limb i of both in `i`.
    typealias Columns = (
        SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>
    )
    typealias Limbs = (SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>)

    @inline(__always)
    init(_ v0: SIMD4<Int32>, _ v1: SIMD4<Int32>, _ v2: SIMD4<Int32>, _ v3: SIMD4<Int32>, _ v4: SIMD4<Int32>) {
        self.v0 = v0
        self.v1 = v1
        self.v2 = v2
        self.v3 = v3
        self.v4 = v4
    }

    /// Two elements from limbs of 51 bits and one more; the second's may be negative.
    @inline(__always)
    init(_ first: Curve25519Limbs51, _ second: Curve25519Limbs51) {
        @inline(__always) func split(_ a: UInt64, _ b: UInt64) -> SIMD4<Int32> {
            let both = bytes_in_register_s64(SIMD2(Int64(bitPattern: a), Int64(bitPattern: b)))
            return bytes_in_register_s32(bytes_uzp1_s64_words(bytes_in_register_s64(both & SIMD2(repeating: 1 &<< 26 - 1)), bytes_in_register_s64(both &>> 26)))
        }
        self.init(split(first.l0, second.l0), split(first.l1, second.l1), split(first.l2, second.l2), split(first.l3, second.l3), split(first.l4, second.l4))
    }

    /// Two elements from their ten limbs each, within the bounds above.
    package init(limbs first: InlineArray<10, Int32>, _ second: InlineArray<10, Int32>) {
        @inline(__always) func pair(_ k: Int) -> SIMD4<Int32> { SIMD4(first[2 &* k], second[2 &* k], first[2 &* k &+ 1], second[2 &* k &+ 1]) }
        self.init(pair(0), pair(1), pair(2), pair(3), pair(4))
    }

    /// The limbs of the first element (0) or the second (1).
    package func limbs(_ element: Int) -> InlineArray<10, Int32> {
        [v0[element], v0[element &+ 2], v1[element], v1[element &+ 2], v2[element], v2[element &+ 2], v3[element], v3[element &+ 2], v4[element], v4[element &+ 2]]
    }

    // MARK: Products

    /// Both products, f's elements times g's.
    package static func *(f: Self, g: Self) -> Self {
        let product = Product(f, g)
        let first = product.columns0358, second = product.columns1469, third = product.columns27
        return Self(reducing: (first.0, second.0, third.0, first.1, second.1, first.2, second.2, third.1, first.3, second.3))
    }

    /// A product's columns, in three parts: the four that the carries start from, the next four, and the last two. The ladder has other work between them.
    struct Product {
        /// f, and f with its odd limbs in the low halves: an even limb of f meets an odd one of g only if one of them moves.
        var f, swapped: Limbs
        /// 2 f, for products of two odd limbs: each of them counts half a bit more than its place.
        let doubled: Limbs
        /// g, and 19 g.
        let g, g19: Limbs

        @inline(__always)
        init(_ f: Curve25519Pair, _ g: Curve25519Pair) {
            self.f = (f.v0, f.v1, f.v2, f.v3, f.v4)
            swapped = (
                bytes_in_register_s32(bytes_ext_halves(f.v0)), bytes_in_register_s32(bytes_ext_halves(f.v1)), bytes_in_register_s32(bytes_ext_halves(f.v2)),
                bytes_in_register_s32(bytes_ext_halves(f.v3)), bytes_in_register_s32(bytes_ext_halves(f.v4))
            )
            doubled = (
                bytes_in_register_s32(f.v0 &+ f.v0), bytes_in_register_s32(f.v1 &+ f.v1), bytes_in_register_s32(f.v2 &+ f.v2), bytes_in_register_s32(f.v3 &+ f.v3),
                bytes_in_register_s32(f.v4 &+ f.v4)
            )
            self.g = (g.v0, g.v1, g.v2, g.v3, g.v4)
            let nineteen = SIMD4<Int32>(repeating: 19)
            g19 = (
                bytes_in_register_s32(g.v0 &* nineteen), bytes_in_register_s32(g.v1 &* nineteen), bytes_in_register_s32(g.v2 &* nineteen),
                bytes_in_register_s32(g.v3 &* nineteen), bytes_in_register_s32(g.v4 &* nineteen)
            )
        }

        /// The sum of x's low halves times a…e's, and of x's high halves times theirs. Each is a chain of its own, and stays one: LLVM would
        /// rather begin with the carry from the column before, and have every column wait for the last.
        @inline(__always)
        static func low(_ x: Limbs, _ a: SIMD4<Int32>, _ b: SIMD4<Int32>, _ c: SIMD4<Int32>, _ d: SIMD4<Int32>, _ e: SIMD4<Int32>) -> SIMD2<Int64> {
            bytes_in_register_s64(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smull_s32(x.0, a), x.1, b), x.2, c), x.3, d), x.4, e))
        }

        @inline(__always)
        static func high(_ x: Limbs, _ a: SIMD4<Int32>, _ b: SIMD4<Int32>, _ c: SIMD4<Int32>, _ d: SIMD4<Int32>, _ e: SIMD4<Int32>) -> SIMD2<Int64> {
            bytes_in_register_s64(
                bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(bytes_smull2_s32(x.0, a), x.1, b), x.2, c), x.3, d), x.4, e)
            )
        }

        // An even column has the products of even limbs and, twice, those of odd ones; an odd column has those of one
        // of each. What wraps takes g's limb from 19 g.

        @inline(__always)
        var columns0358: (SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>) {
            (Self.low(f, g.0, g19.4, g19.3, g19.2, g19.1) &+ Self.high(doubled, g19.4, g19.3, g19.2, g19.1, g19.0),
             Self.low(swapped, g.1, g.0, g19.4, g19.3, g19.2) &+ Self.high(swapped, g.1, g.0, g19.4, g19.3, g19.2),
             Self.low(swapped, g.2, g.1, g.0, g19.4, g19.3) &+ Self.high(swapped, g.2, g.1, g.0, g19.4, g19.3),
             Self.low(f, g.4, g.3, g.2, g.1, g.0) &+ Self.high(doubled, g.3, g.2, g.1, g.0, g19.4))
        }

        @inline(__always)
        var columns1469: (SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>) {
            (Self.low(swapped, g.0, g19.4, g19.3, g19.2, g19.1) &+ Self.high(swapped, g.0, g19.4, g19.3, g19.2, g19.1),
             Self.low(f, g.2, g.1, g.0, g19.4, g19.3) &+ Self.high(doubled, g.1, g.0, g19.4, g19.3, g19.2),
             Self.low(f, g.3, g.2, g.1, g.0, g19.4) &+ Self.high(doubled, g.2, g.1, g.0, g19.4, g19.3),
             Self.low(swapped, g.4, g.3, g.2, g.1, g.0) &+ Self.high(swapped, g.4, g.3, g.2, g.1, g.0))
        }

        @inline(__always)
        var columns27: (SIMD2<Int64>, SIMD2<Int64>) {
            (Self.low(f, g.1, g.0, g19.4, g19.3, g19.2) &+ Self.high(doubled, g.0, g19.4, g19.3, g19.2, g19.1),
             Self.low(swapped, g.3, g.2, g.1, g.0, g19.4) &+ Self.high(swapped, g.3, g.2, g.1, g.0, g19.4))
        }
    }

    /// Both squares.
    package var squared: Self { Self(reducing: squareColumns) }

    /// The squares' columns: 55 products and not 100. They start from a multiple of p that lets no carry into a limb that keeps it be negative.
    @inline(__always)
    var squareColumns: Columns {
        let f0 = v0, f1 = v1, f2 = v2, f3 = v3, f4 = v4
        // 19 f for what wraps, 38 f for odd limbs: a product of two different ones comes twice, and one of two odd ones twice again.
        let wrapping = SIMD4<Int32>(19, 19, 38, 38)
        let w1 = bytes_in_register_s32(f1 &* wrapping), w2 = bytes_in_register_s32(f2 &* wrapping)
        let w3 = bytes_in_register_s32(f3 &* wrapping), w4 = bytes_in_register_s32(f4 &* wrapping)
        let d0 = bytes_in_register_s32(f0 &+ f0), d1 = bytes_in_register_s32(f1 &+ f1), d2 = bytes_in_register_s32(f2 &+ f2)
        let d3 = bytes_in_register_s32(f3 &+ f3), d4 = bytes_in_register_s32(f4 &+ f4)
        let s0 = bytes_in_register_s32(bytes_ext_halves(f0)), s1 = bytes_in_register_s32(bytes_ext_halves(f1)), s2 = bytes_in_register_s32(bytes_ext_halves(f2))
        let s3 = bytes_in_register_s32(bytes_ext_halves(f3)), s4 = bytes_in_register_s32(bytes_ext_halves(f4))
        // 2³⁴ carried from columns 2, 4, and 7 and taken off the next; 2³⁰ from column 9, which comes back to column 0 as 19 times that.
        let carried: Int64 = 1 &<< 34, wrapped: Int64 = 1 &<< 30
        var z0 = bytes_smlal_s32(SIMD2(repeating: -19 &* wrapped), f0, f0)
        z0 = bytes_smlal_s32(bytes_smlal_s32(z0, d1, w4), d2, w3)
        z0 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z0, d0, w4), d1, w3), f2, w2)
        var z4 = bytes_smlal_s32(SIMD2(repeating: carried &<< 26), d0, f2)
        z4 = bytes_smlal_s32(bytes_smlal_s32(z4, f1, f1), d3, w4)
        z4 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z4, d0, d1), d2, w4), f3, w3)
        var z1 = bytes_smlal2_s32(bytes_smull2_s32(s0, d0), s1, w4)
        z1 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z1, s2, w3), s3, w2), s4, w1)
        var z5 = bytes_smlal2_s32(bytes_smlal2_s32(SIMD2(repeating: -carried), s0, d2), s1, d1)
        z5 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z5, s2, d0), s3, w4), s4, w3)
        var z2 = bytes_smlal_s32(SIMD2(repeating: carried &<< 26), d0, f1)
        z2 = bytes_smlal_s32(bytes_smlal_s32(z2, d2, w4), f3, w3)
        z2 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z2, f0, d0), d1, w4), d2, w3)
        var z6 = bytes_smlal_s32(bytes_smlal_s32(bytes_smull_s32(d0, f3), d1, f2), f4, w4)
        z6 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z6, d0, d2), f1, d1), d3, w4)
        var z3 = bytes_smlal2_s32(bytes_smlal2_s32(SIMD2(repeating: -carried), s0, d1), s1, d0)
        z3 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z3, s2, w4), s3, w3), s4, w2)
        var z7 = bytes_smlal2_s32(bytes_smlal2_s32(SIMD2(repeating: carried &<< 25), s0, d3), s1, d2)
        z7 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z7, s2, d1), s3, d0), s4, w4)
        var z8 = bytes_smlal_s32(SIMD2(repeating: -carried), d0, f4)
        z8 = bytes_smlal_s32(bytes_smlal_s32(z8, d1, f3), f2, f2)
        z8 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z8, d0, d3), d1, d2), f4, w4)
        var z9 = bytes_smlal2_s32(bytes_smlal2_s32(SIMD2(repeating: wrapped &<< 25), s0, d4), s1, d3)
        z9 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(z9, s2, d2), s3, d1), s4, d0)
        return (z0, z1, z2, z3, z4, z5, z6, z7, z8, z9)
    }

    // MARK: Carries

    /// The elements that columns below 2⁶¹ (column 9 below 2⁵⁶) stand for, in limbs of 26 and 25 bits again. Limbs 1, 4, 6, and 9 keep a last carry of at most 2¹².
    ///
    /// Four chains of carries run side by side, from columns 0, 3, 5, and 8 into the column where the next began, whose first carry has gone by then: 13 steps
    /// in a depth of five, where one chain would be eleven deep.
    @inline(__always)
    init(reducing z: Columns) {
        // (Each column whole before its carries: see `Product.low`.)
        var z0 = bytes_in_register_s64(z.0), z1 = bytes_in_register_s64(z.1), z2 = bytes_in_register_s64(z.2), z3 = bytes_in_register_s64(z.3)
        var z4 = bytes_in_register_s64(z.4), z5 = bytes_in_register_s64(z.5), z6 = bytes_in_register_s64(z.6), z7 = bytes_in_register_s64(z.7)
        var z8 = bytes_in_register_s64(z.8), z9 = bytes_in_register_s64(z.9)
        let mask26 = SIMD2<Int64>(repeating: 1 &<< 26 - 1), mask25 = SIMD2<Int64>(repeating: 1 &<< 25 - 1)
        z1 = z1 &+ (z0 &>> 26)
        z4 = z4 &+ (z3 &>> 25)
        z6 = z6 &+ (z5 &>> 25)
        z9 = z9 &+ (z8 &>> 26)
        z2 = z2 &+ (z1 &>> 25)
        z5 = (z5 & mask25) &+ (z4 &>> 26)
        z7 = z7 &+ (z6 &>> 26)
        // Column 9's carry is below 2³¹, so 32 bits of it are all.
        z0 = bytes_smlal_s32_halves(z0 & mask26, bytes_shrn_25(z9), SIMD2(repeating: 19))
        z3 = (z3 & mask25) &+ (z2 &>> 26)
        z8 = (z8 & mask26) &+ (z7 &>> 25)
        z6 = (z6 & mask26) &+ (z5 &>> 25)
        z1 = (z1 & mask25) &+ (z0 &>> 26)
        z4 = (z4 & mask26) &+ (z3 &>> 25)
        z9 = (z9 & mask25) &+ (z8 &>> 26)
        let first = SIMD4<Int32>(1 &<< 26 - 1, 1 &<< 26 - 1, -1, -1), second = SIMD4<Int32>(-1, -1, 1 &<< 25 - 1, 1 &<< 25 - 1)
        @inline(__always) func packed(_ even: SIMD2<Int64>, _ odd: SIMD2<Int64>, _ mask: SIMD4<Int32>) -> SIMD4<Int32> {
            bytes_in_register_s32(bytes_in_register_s32(bytes_uzp1_s64_words(even, odd)) & mask)
        }
        self.init(packed(z0, z1, first), packed(z2, z3, first & second), packed(z4, z5, second), packed(z6, z7, second), packed(z8, z9, first))
    }

    /// For a product [x, y]: [x + y − p, x − y].
    @inline(__always)
    var sumAndDifference: Self {
        let signs = SIMD4<Int32>(1, -1, 1, -1)
        @inline(__always) func both(_ v: SIMD4<Int32>, _ p: SIMD4<Int32>) -> SIMD4<Int32> {
            bytes_mla_s32(bytes_trn1_s32(v, v) &- p, bytes_trn2_s32(v, v), signs)
        }
        let p0 = SIMD4<Int32>(1 &<< 26 - 19, 0, 1 &<< 25 - 1, 0), p = SIMD4<Int32>(1 &<< 26 - 1, 0, 1 &<< 25 - 1, 0)
        return Self(both(v0, p0), both(v1, p), both(v2, p), both(v3, p), both(v4, p))
    }

    /// The first element's limbs joined to 51 bits.
    @inline(__always)
    var firstLimbs51: Curve25519Limbs51 {
        @inline(__always) func joined(_ v: SIMD4<Int32>) -> UInt64 { UInt64(bitPattern: bytes_saddw_s32(bytes_sshll2_26(v), v)[0]) }
        return Curve25519Limbs51(joined(v0), joined(v1), joined(v2), joined(v3), joined(v4))
    }
}

/// A factor that many products share, with the multiples of its limbs that they take.
package struct Curve25519Multiplier {
    /// [u₂ₖ, u₂ₖ₊₁, 2 u₂ₖ₋₁, u₂ₖ] in `uk` (u₋₁ is 19 u₉), and 19 times that in `wk`.
    let u0, u1, u2, u3, u4, w1, w2, w3, w4: SIMD4<Int32>

    /// Two neighbouring limbs of one element in each: limb 2k and limb 2k + 1 in `k`.
    typealias Limbs = (SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>)

    /// For u below 2²⁵⁵.
    package init(_ u: Curve25519Field) {
        let limbs = Curve25519Limbs51(u), pair = Curve25519Pair(limbs, limbs)
        @inline(__always) func row(_ v: SIMD4<Int32>, _ before: SIMD4<Int32>, _ k: Int32) -> SIMD4<Int32> { SIMD4(v[0], v[2], k &* before[2], v[0]) }
        u0 = row(pair.v0, pair.v4, 38)
        u1 = row(pair.v1, pair.v0, 2)
        u2 = row(pair.v2, pair.v1, 2)
        u3 = row(pair.v3, pair.v2, 2)
        u4 = row(pair.v4, pair.v3, 2)
        let nineteen = SIMD4<Int32>(repeating: 19)
        w1 = u1 &* nineteen
        w2 = u2 &* nineteen
        w3 = u3 &* nineteen
        w4 = u4 &* nineteen
    }

    /// u times the second element of `pair`, which isn't negative: ten limbs, the even ones in the first lanes.
    package func timesSecond(of pair: Curve25519Pair) -> InlineArray<10, Int64> {
        let z = Self.carried(Self.carried(columns(pair)))
        return [z.0[0], z.0[1], z.1[0], z.1[1], z.2[0], z.2[1], z.3[0], z.3[1], z.4[0], z.4[1]]
    }

    /// The columns of u times the second element of `t`.
    @inline(__always)
    func columns(_ t: Curve25519Pair) -> Limbs {
        // t's even limbs times the first two of a row, its odd ones times the last two: a chain of each.
        @inline(__always) func sum(_ a: SIMD4<Int32>, _ b: SIMD4<Int32>, _ c: SIMD4<Int32>, _ d: SIMD4<Int32>, _ e: SIMD4<Int32>) -> SIMD2<Int64> {
            let even = bytes_smlal_s32_by1(bytes_smlal_s32_by1(bytes_smlal_s32_by1(bytes_smlal_s32_by1(bytes_smull_s32_by1(a, t.v0), b, t.v1), c, t.v2), d, t.v3), e, t.v4)
            let odd = bytes_smlal2_s32_by3(
                bytes_smlal2_s32_by3(bytes_smlal2_s32_by3(bytes_smlal2_s32_by3(bytes_smull2_s32_by3(a, t.v0), b, t.v1), c, t.v2), d, t.v3), e, t.v4
            )
            return bytes_in_register_s64(even) &+ bytes_in_register_s64(odd)
        }
        return (sum(u0, w4, w3, w2, w1), sum(u1, u0, w4, w3, w2), sum(u2, u1, u0, w4, w3), sum(u3, u2, u1, u0, w4), sum(u4, u3, u2, u1, u0))
    }

    /// Every limb's carry into the next at once. After the first time limbs are below 2³⁴ + 2²⁶, after the second below 2²⁶ + 2¹³ (even) and 2²⁵ + 2¹⁰ (odd).
    @inline(__always)
    static func carried(_ z: Limbs) -> Limbs {
        let right = SIMD2<Int64>(-26, -25), mask = SIMD2<Int64>(1 &<< 26 - 1, 1 &<< 25 - 1)
        // (Each sum whole before its carry, as in `Curve25519Pair.init(reducing:)`.)
        let z0 = bytes_in_register_s64(z.0), z1 = bytes_in_register_s64(z.1), z2 = bytes_in_register_s64(z.2)
        let z3 = bytes_in_register_s64(z.3), z4 = bytes_in_register_s64(z.4)
        let c0 = bytes_in_register_s64(bytes_sshl_s64(z0, right)), c1 = bytes_in_register_s64(bytes_sshl_s64(z1, right))
        let c2 = bytes_in_register_s64(bytes_sshl_s64(z2, right)), c3 = bytes_in_register_s64(bytes_sshl_s64(z3, right))
        let c4 = bytes_in_register_s64(bytes_sshl_s64(z4, right))
        let wrapped = bytes_smlal_s32_by2(z0 & mask, SIMD4(19, 0, 0, 0), bytes_s64_as_words(c4)) // Limb 9's carry, below 2³¹.
        return (wrapped &+ bytes_ext_s64(.zero, c0), (z1 & mask) &+ bytes_ext_s64(c0, c1), (z2 & mask) &+ bytes_ext_s64(c1, c2),
                (z3 & mask) &+ bytes_ext_s64(c2, c3), (z4 & mask) &+ bytes_ext_s64(c3, c4))
    }
}

/// An element in five limbs of 51 bits in the general registers, each with room above: sums and differences carry nothing.
struct Curve25519Limbs51 {
    var l0, l1, l2, l3, l4: UInt64

    @inline(__always)
    init(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64, _ l4: UInt64) {
        self.l0 = l0
        self.l1 = l1
        self.l2 = l2
        self.l3 = l3
        self.l4 = l4
    }

    /// Limbs of 51 bits from a tight value: the last at most 2⁵¹.
    @inline(__always)
    init(_ value: Curve25519Field) {
        let mask: UInt64 = 1 &<< 51 - 1
        self.init(value.w0 & mask, (value.w0 &>> 51 | value.w1 &<< 13) & mask, (value.w1 &>> 38 | value.w2 &<< 26) & mask,
                  (value.w2 &>> 25 | value.w3 &<< 39) & mask, value.w3 &>> 12)
    }

    @inline(__always)
    static func +(a: Self, b: Self) -> Self { Self(a.l0 &+ b.l0, a.l1 &+ b.l1, a.l2 &+ b.l2, a.l3 &+ b.l3, a.l4 &+ b.l4) }

    /// a − b, whose limbs may be negative (as two's complements).
    @inline(__always)
    static func -(a: Self, b: Self) -> Self { Self(a.l0 &- b.l0, a.l1 &- b.l1, a.l2 &- b.l2, a.l3 &- b.l3, a.l4 &- b.l4) }

    /// 2p more: what was a difference of two values with limbs below 2⁵² − 38 has no negative limb then.
    @inline(__always)
    var plus2p: Self { Self(l0 &+ (1 &<< 52 - 38), l1 &+ (1 &<< 52 - 2), l2 &+ (1 &<< 52 - 2), l3 &+ (1 &<< 52 - 2), l4 &+ (1 &<< 52 - 2)) }

    /// a where `mask` is 0, b where it's all ones.
    @inline(__always)
    static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(a.l0 ^ (a.l0 ^ b.l0) & mask, a.l1 ^ (a.l1 ^ b.l1) & mask, a.l2 ^ (a.l2 ^ b.l2) & mask, a.l3 ^ (a.l3 ^ b.l3) & mask, a.l4 ^ (a.l4 ^ b.l4) & mask)
    }

    /// The value in four limbs of 64 bits (loose), for limbs below 2⁵³ that aren't negative.
    @inline(__always)
    var field: Curve25519Field {
        // Bit 255 and up, at most 3, count 19 at the bottom. What's left of the top limb has room for the last carry.
        let low = l0 &+ (l4 &>> 51) &* 19, top = l4 & (1 &<< 51 - 1)
        var carry: UInt64 = 0
        return Curve25519Field(P256Field.adc(low, l1 &<< 51, &carry), P256Field.adc(l1 &>> 13, l2 &<< 38, &carry), P256Field.adc(l2 &>> 26, l3 &<< 25, &carry),
                               P256Field.adc(l3 &>> 39, top &<< 12, &carry))
    }
}
#endif
