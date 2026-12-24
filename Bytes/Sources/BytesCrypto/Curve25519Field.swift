internal import Bytes

// Curve25519's field, integers mod p = 2²⁵⁵ − 19, in four 64-bit limbs: `WideProduct`'s 512-bit products, folded twice
// (2²⁵⁶ = 38, then 2²⁵⁵ = 19) instead of P-256's Montgomery rounds. No Montgomery form: a value's limbs are the value,
// not always reduced.
//
// Four limbs against five of 51 bits (M3 Ultra, 2026-12-23, a whole X25519 in one probe): 243.8 K instructions and 65.7 K
// cycles against 325 K and 75.5 K. Five limbs add without carries, but a product is 25 `mul`/`umulh` pairs against 16 and
// the four of the fold, and the core's two multipliers are what a ladder step waits for.
//
// How far a value may be from reduced, which decides where carries can be dropped:
//
// - A product, square, or `adding(_:times:)` gives a *tight* value, below 2²⁵⁵ + 2²⁴: the second fold leaves 255 bits
//   plus 19 times what was above them.
// - A sum or difference of two tight values is *loose*: any four limbs. Products, squares, and `canonicalWords` take
//   loose values; sums and differences take tight ones only.

/// An element of Curve25519's field: four limbs, least significant first, congruent to the value mod 2²⁵⁵ − 19.
/// Everything here is constant-time.
package struct Curve25519Field: Sendable {
    var w0, w1, w2, w3: UInt64

    @inline(__always)
    init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    /// The value of `words`, the least significant first. Tight below 2²⁵⁵ (what RFC 7748 leaves of a coordinate once
    /// its top bit is masked), else loose.
    @inline(__always)
    package init(words: InlineArray<4, UInt64>) {
        self.init(words[0], words[1], words[2], words[3])
    }

    package static var zero: Self { @inline(__always) get { Self(0, 0, 0, 0) } }
    package static var one: Self { @inline(__always) get { Self(1, 0, 0, 0) } }

    /// a + b, for tight a and b.
    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var carry: UInt64 = 0
        let s0 = P256Field.adc(a.w0, b.w0, &carry), s1 = P256Field.adc(a.w1, b.w1, &carry)
        let s2 = P256Field.adc(a.w2, b.w2, &carry), s3 = P256Field.adc(a.w3, b.w3, &carry)
        // The sum is below 2²⁵⁶ + 2²⁵, so where it carries, the limbs hold less than 2²⁵: 38 more stays in the lowest.
        return Self(s0 &+ (38 & (0 &- carry)), s1, s2, s3)
    }

    /// a − b, for tight a and b.
    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var borrow: UInt64 = 0
        let d0 = P256Field.sbb(a.w0, b.w0, &borrow), d1 = P256Field.sbb(a.w1, b.w1, &borrow)
        let d2 = P256Field.sbb(a.w2, b.w2, &borrow), d3 = P256Field.sbb(a.w3, b.w3, &borrow)
        // Where it borrowed, the limbs hold 2²⁵⁶ too much, which is 38: taken off again. They're above 2²⁵⁴ then, so
        // this can't borrow past the top limb.
        let excess = 38 & (0 &- borrow)
        borrow = 0
        return Self(P256Field.sbb(d0, excess, &borrow), P256Field.sbb(d1, 0, &borrow), P256Field.sbb(d2, 0, &borrow),
                    P256Field.sbb(d3, 0, &borrow))
    }

    /// ab, tight, for any a and b.
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self {
        reduce(WideProduct.multiply(a.w0, a.w1, a.w2, a.w3, b.w0, b.w1, b.w2, b.w3))
    }

    /// self², tight, for any value.
    package var squared: Self { @inline(__always) get { Self.reduce(WideProduct.square(w0, w1, w2, w3)) } }

    /// self + k·b, tight, for any self and b and k below 2¹⁷ (a24 = 121,665 in the ladder).
    @inline(__always)
    package func adding(_ b: Self, times k: UInt64) -> Self {
        Self.fold(w0, w1, w2, w3, adding: b.w0, b.w1, b.w2, b.w3, times: k)
    }

    /// The eight limbs of `z` mod p, tight: the high four times 38 added to the low four.
    @inline(__always)
    static func reduce(_ z: WideProduct.Limbs) -> Self {
        fold(z.0, z.1, z.2, z.3, adding: z.4, z.5, z.6, z.7, times: 38)
    }

    /// (x₀…x₃) + k·(y₀…y₃) mod p, tight, for k below 2¹⁷: five limbs, r₄ at most k, then everything from bit 255 up
    /// (below 2k + 2) times 19 added at the bottom.
    @inline(__always)
    static func fold(
        _ x0: UInt64, _ x1: UInt64, _ x2: UInt64, _ x3: UInt64,
        adding y0: UInt64, _ y1: UInt64, _ y2: UInt64, _ y3: UInt64, times k: UInt64
    ) -> Self {
        let (h0, l0) = y0.multipliedFullWidth(by: k)
        let (h1, l1) = y1.multipliedFullWidth(by: k)
        let (h2, l2) = y2.multipliedFullWidth(by: k)
        let (h3, l3) = y3.multipliedFullWidth(by: k)
        var carry: UInt64 = 0
        let r0 = P256Field.adc(x0, l0, &carry)
        var r1 = P256Field.adc(x1, l1, &carry), r2 = P256Field.adc(x2, l2, &carry), r3 = P256Field.adc(x3, l3, &carry)
        var r4 = h3 &+ carry
        carry = 0
        r1 = P256Field.adc(r1, h0, &carry)
        r2 = P256Field.adc(r2, h1, &carry)
        r3 = P256Field.adc(r3, h2, &carry)
        r4 = r4 &+ carry
        return foldTop(r0, r1, r2, r3, r4)
    }

    /// Five limbs (r₄ below 2¹⁸) mod p, tight: bit 255 and up times 19, added at the bottom.
    @inline(__always)
    static func foldTop(_ r0: UInt64, _ r1: UInt64, _ r2: UInt64, _ r3: UInt64, _ r4: UInt64) -> Self {
        let top = r4 &<< 1 | r3 &>> 63
        var carry: UInt64 = 0
        return Self(P256Field.adc(r0, top &* 19, &carry), P256Field.adc(r1, 0, &carry), P256Field.adc(r2, 0, &carry),
                    P256Field.adc(r3 & (.max &>> 1), 0, &carry))
    }

    /// a where `mask` is 0, b where it's all ones.
    @inline(__always)
    static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(a.w0 ^ (a.w0 ^ b.w0) & mask, a.w1 ^ (a.w1 ^ b.w1) & mask, a.w2 ^ (a.w2 ^ b.w2) & mask, a.w3 ^ (a.w3 ^ b.w3) & mask)
    }

    /// self^(2^count): `count` squarings.
    @inline(__always)
    func squared(times count: Int) -> Self {
        var value = self
        for _ in 0..<count {
            value = value.squared
        }
        return value
    }

    /// self^(p − 2) = self^(2²⁵⁵ − 21), the inverse (0 for 0), by the usual addition chain: 254 squarings and 11
    /// products. xₖ is self^(2ᵏ − 1). (Replaced by ``inverted``'s safegcd; kept for the tests' differential.)
    package var invertedByFermat: Self {
        let (x250, eleventh) = raisedTo2250Minus1
        return x250.squared(times: 5) * eleventh // 2²⁵⁵ − 32 + 11
    }

    /// self^(2²⁵⁰ − 1), and self¹¹ on the way: the chain Fermat's inverse (self^(p − 2)) and Ed25519's square root
    /// (self^(2²⁵² − 3)) share.
    var raisedTo2250Minus1: (power: Self, eleventh: Self) {
        let square = squared
        let ninth = square.squared(times: 2) * self
        let eleventh = ninth * square
        let x5 = eleventh.squared * ninth // 22 + 9 = 31
        let x10 = x5.squared(times: 5) * x5
        let x20 = x10.squared(times: 10) * x10
        let x40 = x20.squared(times: 20) * x20
        let x50 = x40.squared(times: 10) * x10
        let x100 = x50.squared(times: 50) * x50
        let x200 = x100.squared(times: 100) * x100
        return (x200.squared(times: 50) * x50, eleventh)
    }

    /// self⁻¹ (0 for 0), tight, by Bernstein–Yang's safegcd (SafeGCD.swift) of the canonical value. Constant time.
    package var inverted: Self {
        let words = canonicalWords
        let inverse = SafeGCD<Curve25519FieldInversion>.invert(SignedLimbs62(words[0], words[1], words[2], words[3])).words
        return Self(inverse.0, inverse.1, inverse.2, inverse.3)
    }

    /// The value's limbs in [0, p), least significant first, for any value.
    package var canonicalWords: InlineArray<4, UInt64> {
        // Below 2²⁵⁵ + 19 after one fold of bit 255: at most one p too many.
        let value = Self.foldTop(w0, w1, w2, w3, 0)
        // value + 19 reaches 2²⁵⁵ exactly when value is p or more, and is value − p above that bit.
        var carry: UInt64 = 0
        let t0 = P256Field.adc(value.w0, 19, &carry), t1 = P256Field.adc(value.w1, 0, &carry)
        let t2 = P256Field.adc(value.w2, 0, &carry), t3 = P256Field.adc(value.w3, 0, &carry)
        let reduced = Self(t0, t1, t2, t3 & (.max &>> 1))
        let result = Self.select(value, reduced, mask: 0 &- (t3 &>> 63))
        return [result.w0, result.w1, result.w2, result.w3]
    }
}
