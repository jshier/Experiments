internal import Bytes

// Modular inversion by Bernstein and Yang's "safegcd" (Fast constant-time gcd computation and modular inversion, 2019),
// in the form libsecp256k1 gives it (`modinv64`, Pieter Wuille's half-delta divsteps): the values in five signed
// 62-bit limbs; 62 divsteps at a time on the low limbs alone, collected into a 2×2 matrix scaled by 2⁶²; the matrix
// then applied to the full f and g (exactly divisible by 2⁶²) and to d and e (made divisible by adding a multiple of
// the modulus). For P-256's field and order and Curve25519's field, against Fermat's addition chains (255–254
// squarings and 11–53 products).
//
// - Constant time (`invert`): ten rounds of 59 divsteps (590: enough for any input below 2²⁵⁶, libsecp256k1's
//   `safegcd_implementation.md`), every step's choice a mask.
// - Variable time (`invertVariableTime`, public values only: ECDSA verification's s): runs of zeros skipped by
//   counting them, several bits of g cancelled at once, and the rounds stop when g reaches 0.

/// A signed integer in five 62-bit limbs, v₀ + v₁·2⁶² + … + v₄·2²⁴⁸, the low four limbs normally in [0, 2⁶²).
struct SignedLimbs62: Sendable {
    var v0, v1, v2, v3, v4: Int64

    @inline(__always)
    init(_ v0: Int64, _ v1: Int64, _ v2: Int64, _ v3: Int64, _ v4: Int64) {
        self.v0 = v0
        self.v1 = v1
        self.v2 = v2
        self.v3 = v3
        self.v4 = v4
    }

    /// Four 64-bit words, least significant first.
    @inline(__always)
    init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        let mask = UInt64.max &>> 2
        self.init(Int64(bitPattern: w0 & mask), Int64(bitPattern: (w0 &>> 62 | w1 &<< 2) & mask),
                  Int64(bitPattern: (w1 &>> 60 | w2 &<< 4) & mask), Int64(bitPattern: (w2 &>> 58 | w3 &<< 6) & mask),
                  Int64(bitPattern: w3 &>> 56))
    }

    /// The four 64-bit words of a value in [0, 2²⁵⁶) with its low limbs in [0, 2⁶²).
    @inline(__always)
    var words: (UInt64, UInt64, UInt64, UInt64) {
        let v0 = UInt64(bitPattern: v0), v1 = UInt64(bitPattern: v1), v2 = UInt64(bitPattern: v2)
        let v3 = UInt64(bitPattern: v3), v4 = UInt64(bitPattern: v4)
        return (v0 | v1 &<< 62, v1 &>> 2 | v2 &<< 60, v2 &>> 4 | v3 &<< 58, v3 &>> 6 | v4 &<< 56)
    }
}

/// An odd modulus below 2²⁵⁶ for ``SafeGCD``, as constants that fold into the specialized code.
protocol SafeGCDModulus {
    /// The modulus in signed 62-bit limbs (limbs may be negative: a sparse form has fewer products).
    static var modulus: SignedLimbs62 { get }
    /// modulus⁻¹ mod 2⁶².
    static var inverse62: UInt64 { get }
}

/// P-256's field prime, 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1 = −1 + 2³⁴·2⁶² + (2⁶ − 2³⁸)·2¹⁸⁶ + 2⁸·2²⁴⁸.
enum P256FieldInversion: SafeGCDModulus {
    static var modulus: SignedLimbs62 { @inline(__always) get { SignedLimbs62(-1, 1 &<< 34, 0, (1 &<< 6) &- (1 &<< 38), 256) } }
    static var inverse62: UInt64 { @inline(__always) get { 0x3FFF_FFFF_FFFF_FFFF } }
}

/// P-256's group order n.
enum P256OrderInversion: SafeGCDModulus {
    static var modulus: SignedLimbs62 {
        @inline(__always) get { SignedLimbs62(0x33B9_CAC2_FC63_2551, 0x339B_EAB6_9C5E_7A13, 0x3FFF_FFFF_FFFF_FFFB, 0x3FFF_FFC0_0000_003F, 0xFF) }
    }

    static var inverse62: UInt64 { @inline(__always) get { 0x332E_3755_11FF_43B1 } }
}

/// Curve25519's field prime, 2²⁵⁵ − 19 = −19 + 2⁷·2²⁴⁸.
enum Curve25519FieldInversion: SafeGCDModulus {
    static var modulus: SignedLimbs62 { @inline(__always) get { SignedLimbs62(-19, 0, 0, 0, 128) } }
    static var inverse62: UInt64 { @inline(__always) get { 0x3943_5E50_D794_35E5 } }
}

/// What a round takes from f and g: divsteps on their low words, collected into a matrix. The same for every modulus and size:
/// ``SafeGCD`` and ``WideSafeGCD`` apply the matrices.
package enum Divsteps {
    /// The transition matrix of a round, [u v; q r], scaled by 2⁶²: (u·f + v·g, q·f + r·g) = 2⁶²·(f', g').
    package struct Matrix {
        package var u, v, q, r: Int64

        /// Low bits of f and g after a batch's 20 steps: this matrix, scaled by 2²⁰, applied to `f` and `g` (of whose low bits 42, then 22 are right afterwards: the next batches need 20 and 19).
        @inline(__always)
        func applied(_ f: UInt64, _ g: UInt64) -> (f: UInt64, g: UInt64) {
            let u = UInt64(bitPattern: u), v = UInt64(bitPattern: v), q = UInt64(bitPattern: q), r = UInt64(bitPattern: r)
            return ((u &* f &+ v &* g) &>> 20, (q &* f &+ r &* g) &>> 20)
        }

        /// This matrix times `first`: `first`'s steps, then these.
        @inline(__always)
        func after(_ first: Matrix) -> Matrix {
            Matrix(u: u &* first.u &+ v &* first.q, v: u &* first.v &+ v &* first.r, q: q &* first.u &+ r &* first.q, r: q &* first.v &+ r &* first.r)
        }
    }

    /// 59 half-delta divsteps on f's and g's low bits (f odd), branch-free; the matrix comes scaled by 2³ · 2⁵⁹, and all four of its entries
    /// (so f', g', d, and e as well) with the opposite sign, which changes neither the next steps' choices nor, with f's sign, the inverse.
    ///
    /// Three batches of 20, 20, and 19 steps, each on 20 bits of f and g that share a word with their row of the batch's matrix (``Batch``), so
    /// that one addition does for all three what took three. (59 steps on whole words, u, v, q, and r in words of their own: 438 cycles and 1,679
    /// instructions a round on an M3 Ultra against 310 and 793; an inversion 4,963 cycles against 3,608. s2n-bignum's: 3,312.)
    @inline(__always)
    package static func halfDelta(_ zeta: inout Int64, _ f0: UInt64, _ g0: UInt64) -> Matrix {
        let a = batch(&zeta, f0, g0, steps: 20)
        let (f1, g1) = a.applied(f0, g0)
        let b = batch(&zeta, f1, g1, steps: 20)
        let (f2, g2) = b.applied(f1, g1)
        let ba = b.after(a)
        // 19 steps leave a matrix scaled by 2²⁰ all the same, so the three are by 2⁶⁰.
        let t = batch(&zeta, f2, g2, steps: 19).after(ba)
        return Matrix(u: t.u &<< 2, v: t.v &<< 2, q: t.q &<< 2, r: t.r &<< 2)
    }

    /// f and g of a batch of at most 20 divsteps, each packed with its row of the matrix, and zeta.
    ///
    /// f's word is f₀ − 2⁴¹·u − 2⁶²·v in one integer: f's low 20 bits as they change (21 bits with the sign), then the row in units of 2²¹
    /// and 2⁴², scaled by 2²⁰ and negated. Adding, negating, or halving the word does so to all three. Halving is exact: after k steps, the
    /// row's entries are multiples of 2²⁰⁻ᵏ, and the low field is even. Nothing overflows: the low field stays within ±2²⁰, and the
    /// entries in [−2²⁰, 2²⁰), 1 being −2²⁰ and −1 unreachable (g's row is halved in every step, and f's is 1 or an earlier g's).
    struct Batch {
        var f, g, zeta: Int64

        @inline(__always)
        init(zeta: Int64, _ f0: UInt64, _ g0: UInt64) {
            f = Int64(bitPattern: f0 & 0xF_FFFF) &- 1 &<< 41
            g = Int64(bitPattern: g0 & 0xF_FFFF) &- 1 &<< 62
            self.zeta = zeta
        }

        /// One divstep. Thirteen instructions, and two steps in eight cycles: the longest chains are from g's lowest bit through zeta's sign, and
        /// through f, to the next but one g.
        @inline(__always)
        mutating func step() {
            // All ones where zeta < 0 (delta > 0), and where g is odd.
            let negative = zeta &>> 63
            let odd = 0 &- (g & 1)
            // Where both: zeta becomes −zeta − 2, and f takes g's old value; else zeta − 1.
            let swap = negative & odd
            let old = g
            // g += ±f (−f where delta > 0), where g is odd, halved. (−f is ~f + 1: the 1 goes to g beside the choice of f's sign, not after it.)
            g = ((old &- swap) &+ ((f ^ negative) & odd)) &>> 1
            f = (old & swap) | (f & ~swap)
            zeta = (zeta ^ swap) &- 1
        }

        @inline(__always)
        mutating func fiveSteps() {
            step()
            step()
            step()
            step()
            step()
        }

        /// The matrix, scaled by 2²⁰ and negated: each field rounded to clear the borrows of those below it.
        var matrix: Matrix {
            @inline(__always) get {
                let half = Int64(1) &<< 20, both = half &+ 1 &<< 41
                return Matrix(u: Self.middle(f &+ half), v: (f &+ both) &>> 42, q: Self.middle(g &+ half), r: (g &+ both) &>> 42)
            }
        }

        /// Bits 21 to 41, signed. (Hidden from LLVM, which moved the shift before the addition: two cycles, not one.)
        @inline(__always)
        private static func middle(_ word: Int64) -> Int64 { (Int64(optimizerBarrier(Int(word))) &<< 22) &>> 43 }
    }

    /// `steps` divsteps, 19 or 20, on the low 20 bits of f and g. (Written out, not a loop: the bits' tests and the halving then run side by side.)
    @inline(__always)
    static func batch(_ zeta: inout Int64, _ f0: UInt64, _ g0: UInt64, steps: Int) -> Matrix {
        var batch = Batch(zeta: zeta, f0, g0)
        batch.fiveSteps()
        batch.fiveSteps()
        batch.fiveSteps()
        batch.step()
        batch.step()
        batch.step()
        batch.step()
        if steps == 20 { batch.step() }
        zeta = batch.zeta
        return batch.matrix
    }

    /// 62 divsteps (delta form), branching on the values: zeros skipped by counting, up to six bits of g cancelled
    /// with one multiple of f.
    @inline(__always)
    static func variableTime(_ eta: inout Int64, _ f0: UInt64, _ g0: UInt64) -> Matrix {
        var u: UInt64 = 1, v: UInt64 = 0, q: UInt64 = 0, r: UInt64 = 1
        var f = f0, g = g0, e = eta, left = 62
        while true {
            // A sentinel bit at `left` stops the count there.
            let zeros = (g | UInt64.max &<< UInt64(left)).trailingZeroBitCount
            g &>>= UInt64(zeros)
            u &<<= UInt64(zeros)
            v &<<= UInt64(zeros)
            e &-= Int64(zeros)
            left &-= zeros
            if left == 0 { break }
            let w: UInt64
            if e < 0 {
                // Negate eta and replace (f, g) with (g, −f), then cancel up to six bits of g.
                e = 0 &- e
                (f, g) = (g, 0 &- f)
                (u, q) = (q, 0 &- u)
                (v, r) = (r, 0 &- v)
                let limit = min(Int(e) &+ 1, left)
                let mask = (UInt64.max &>> UInt64(64 &- limit)) & 63
                w = (f &* g &* (f &* f &- 2)) & mask
            } else {
                // Up to four bits.
                let limit = min(Int(e) &+ 1, left)
                let mask = (UInt64.max &>> UInt64(64 &- limit)) & 15
                let fInverse = f &+ ((f &+ 1) & 4) &<< 1
                w = (0 &- fInverse) &* g & mask
            }
            g &+= f &* w
            q &+= u &* w
            r &+= v &* w
        }
        eta = e
        return Matrix(u: Int64(bitPattern: u), v: Int64(bitPattern: v), q: Int64(bitPattern: q), r: Int64(bitPattern: r))
    }

    @inline(__always)
    static func product(_ a: Int64, _ b: Int64) -> Int128 {
        Int128(truncatingIfNeeded: a) &* Int128(truncatingIfNeeded: b)
    }

    @inline(__always)
    static func low62(_ value: Int128) -> Int64 {
        Int64(truncatingIfNeeded: value) & Int64(bitPattern: UInt64.max &>> 2)
    }
}

/// Bernstein–Yang inversion modulo `M`.
enum SafeGCD<M: SafeGCDModulus> {
    /// x⁻¹ mod M for x in [0, M) (0 for 0), in constant time.
    @inline(__always)
    static func invert(_ x: SignedLimbs62) -> SignedLimbs62 {
        var d = SignedLimbs62(0, 0, 0, 0, 0), e = SignedLimbs62(1, 0, 0, 0, 0), f = M.modulus, g = x
        // zeta = −(delta + 1/2); delta starts at 1/2.
        var zeta: Int64 = -1
        for _ in 0..<10 {
            let t = Divsteps.halfDelta(&zeta, UInt64(bitPattern: f.v0), UInt64(bitPattern: g.v0))
            updateDE(&d, &e, t)
            updateFG(&f, &g, t)
        }
        // g is 0 now and f ±1 (the gcd): d is ±x⁻¹.
        return normalize(d, sign: f.v4)
    }

    /// x⁻¹ mod M for x in [0, M) (0 for 0). Variable time: for public values only.
    static func invertVariableTime(_ x: SignedLimbs62) -> SignedLimbs62 {
        var d = SignedLimbs62(0, 0, 0, 0, 0), e = SignedLimbs62(1, 0, 0, 0, 0), f = M.modulus, g = x
        // eta = −delta; delta starts at 1.
        var eta: Int64 = -1
        while g.v0 | g.v1 | g.v2 | g.v3 | g.v4 != 0 {
            let t = Divsteps.variableTime(&eta, UInt64(bitPattern: f.v0), UInt64(bitPattern: g.v0))
            updateDE(&d, &e, t)
            updateFG(&f, &g, t)
        }
        return normalize(d, sign: f.v4)
    }

    /// (f, g) = t·(f, g) / 2⁶², exactly.
    @inline(__always)
    static func updateFG(_ f: inout SignedLimbs62, _ g: inout SignedLimbs62, _ t: Divsteps.Matrix) {
        var cf = Divsteps.product(t.u, f.v0) &+ Divsteps.product(t.v, g.v0)
        var cg = Divsteps.product(t.q, f.v0) &+ Divsteps.product(t.r, g.v0)
        cf &>>= 62
        cg &>>= 62
        cf &+= Divsteps.product(t.u, f.v1) &+ Divsteps.product(t.v, g.v1)
        cg &+= Divsteps.product(t.q, f.v1) &+ Divsteps.product(t.r, g.v1)
        let f0 = Divsteps.low62(cf), g0 = Divsteps.low62(cg)
        cf &>>= 62
        cg &>>= 62
        cf &+= Divsteps.product(t.u, f.v2) &+ Divsteps.product(t.v, g.v2)
        cg &+= Divsteps.product(t.q, f.v2) &+ Divsteps.product(t.r, g.v2)
        let f1 = Divsteps.low62(cf), g1 = Divsteps.low62(cg)
        cf &>>= 62
        cg &>>= 62
        cf &+= Divsteps.product(t.u, f.v3) &+ Divsteps.product(t.v, g.v3)
        cg &+= Divsteps.product(t.q, f.v3) &+ Divsteps.product(t.r, g.v3)
        let f2 = Divsteps.low62(cf), g2 = Divsteps.low62(cg)
        cf &>>= 62
        cg &>>= 62
        cf &+= Divsteps.product(t.u, f.v4) &+ Divsteps.product(t.v, g.v4)
        cg &+= Divsteps.product(t.q, f.v4) &+ Divsteps.product(t.r, g.v4)
        let f3 = Divsteps.low62(cf), g3 = Divsteps.low62(cg)
        cf &>>= 62
        cg &>>= 62
        f = SignedLimbs62(f0, f1, f2, f3, Int64(truncatingIfNeeded: cf))
        g = SignedLimbs62(g0, g1, g2, g3, Int64(truncatingIfNeeded: cg))
    }

    /// (d, e) = (t·(d, e) + M·(m_d, m_e)) / 2⁶², m_d and m_e chosen to clear the low 62 bits; d and e stay in
    /// (−2M, M). The modulus's zero limbs fold away.
    @inline(__always)
    static func updateDE(_ d: inout SignedLimbs62, _ e: inout SignedLimbs62, _ t: Divsteps.Matrix) {
        let m = M.modulus
        let mask62 = Int64(bitPattern: UInt64.max &>> 2)
        // [u, q] where d is negative, plus [v, r] where e is: keeps the results in range.
        let sd = d.v4 &>> 63, se = e.v4 &>> 63
        var md = (t.u & sd) &+ (t.v & se)
        var me = (t.q & sd) &+ (t.r & se)
        var cd = Divsteps.product(t.u, d.v0) &+ Divsteps.product(t.v, e.v0)
        var ce = Divsteps.product(t.q, d.v0) &+ Divsteps.product(t.r, e.v0)
        md &-= Int64(bitPattern: M.inverse62 &* UInt64(truncatingIfNeeded: cd) &+ UInt64(bitPattern: md)) & mask62
        me &-= Int64(bitPattern: M.inverse62 &* UInt64(truncatingIfNeeded: ce) &+ UInt64(bitPattern: me)) & mask62
        cd &+= Divsteps.product(m.v0, md)
        ce &+= Divsteps.product(m.v0, me)
        cd &>>= 62
        ce &>>= 62
        cd &+= Divsteps.product(t.u, d.v1) &+ Divsteps.product(t.v, e.v1)
        ce &+= Divsteps.product(t.q, d.v1) &+ Divsteps.product(t.r, e.v1)
        if m.v1 != 0 {
            cd &+= Divsteps.product(m.v1, md)
            ce &+= Divsteps.product(m.v1, me)
        }
        let d0 = Divsteps.low62(cd), e0 = Divsteps.low62(ce)
        cd &>>= 62
        ce &>>= 62
        cd &+= Divsteps.product(t.u, d.v2) &+ Divsteps.product(t.v, e.v2)
        ce &+= Divsteps.product(t.q, d.v2) &+ Divsteps.product(t.r, e.v2)
        if m.v2 != 0 {
            cd &+= Divsteps.product(m.v2, md)
            ce &+= Divsteps.product(m.v2, me)
        }
        let d1 = Divsteps.low62(cd), e1 = Divsteps.low62(ce)
        cd &>>= 62
        ce &>>= 62
        cd &+= Divsteps.product(t.u, d.v3) &+ Divsteps.product(t.v, e.v3)
        ce &+= Divsteps.product(t.q, d.v3) &+ Divsteps.product(t.r, e.v3)
        if m.v3 != 0 {
            cd &+= Divsteps.product(m.v3, md)
            ce &+= Divsteps.product(m.v3, me)
        }
        let d2 = Divsteps.low62(cd), e2 = Divsteps.low62(ce)
        cd &>>= 62
        ce &>>= 62
        cd &+= Divsteps.product(t.u, d.v4) &+ Divsteps.product(t.v, e.v4)
        ce &+= Divsteps.product(t.q, d.v4) &+ Divsteps.product(t.r, e.v4)
        cd &+= Divsteps.product(m.v4, md)
        ce &+= Divsteps.product(m.v4, me)
        let d3 = Divsteps.low62(cd), e3 = Divsteps.low62(ce)
        cd &>>= 62
        ce &>>= 62
        d = SignedLimbs62(d0, d1, d2, d3, Int64(truncatingIfNeeded: cd))
        e = SignedLimbs62(e0, e1, e2, e3, Int64(truncatingIfNeeded: ce))
    }

    /// r in (−2M, M), negated where `sign` is negative, brought into [0, M) with its low limbs in [0, 2⁶²): by masks.
    @inline(__always)
    static func normalize(_ r: SignedLimbs62, sign: Int64) -> SignedLimbs62 {
        let m = M.modulus
        let mask62 = Int64(bitPattern: UInt64.max &>> 2)
        var r0 = r.v0, r1 = r.v1, r2 = r.v2, r3 = r.v3, r4 = r.v4
        // M added where r is negative: (−M, M).
        var add = r4 &>> 63
        r0 &+= m.v0 & add
        r1 &+= m.v1 & add
        r2 &+= m.v2 & add
        r3 &+= m.v3 & add
        r4 &+= m.v4 & add
        let negate = sign &>> 63
        r0 = (r0 ^ negate) &- negate
        r1 = (r1 ^ negate) &- negate
        r2 = (r2 ^ negate) &- negate
        r3 = (r3 ^ negate) &- negate
        r4 = (r4 ^ negate) &- negate
        r1 &+= r0 &>> 62
        r0 &= mask62
        r2 &+= r1 &>> 62
        r1 &= mask62
        r3 &+= r2 &>> 62
        r2 &= mask62
        r4 &+= r3 &>> 62
        r3 &= mask62
        // And again where it's still negative: [0, M).
        add = r4 &>> 63
        r0 &+= m.v0 & add
        r1 &+= m.v1 & add
        r2 &+= m.v2 & add
        r3 &+= m.v3 & add
        r4 &+= m.v4 & add
        r1 &+= r0 &>> 62
        r0 &= mask62
        r2 &+= r1 &>> 62
        r1 &= mask62
        r3 &+= r2 &>> 62
        r2 &= mask62
        r4 &+= r3 &>> 62
        r3 &= mask62
        return SignedLimbs62(r0, r1, r2, r3, r4)
    }
}
