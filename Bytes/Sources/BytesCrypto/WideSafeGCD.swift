// Modular inversion by divsteps (SafeGCD.swift, whose matrices these are) for moduli of more than 256 bits: P-384's field
// and order in seven signed 62-bit limbs, P-521's in nine. The divsteps look only at the low words, so `Divsteps`' rounds serve any size;
// what depends on the limbs' number, applying a round's matrix to f, g, d, and e, is written once over it. (Not used for
// 256 bits: `SafeGCD`'s five limbs in named variables stay in registers.)
//
// The number of rounds follows from the modulus' bits. Half-delta divsteps bring g to 0 for every input below a modulus M
// of b bits within ⌊(45907·b + 26313) / 19929⌋ steps (the bound proven with Pieter Wuille's safegcd-bounds convex hulls,
// https://github.com/sipa/safegcd-bounds; for 256 bits it gives 591, and libsecp256k1's 590 is from the hulls themselves). `rounds` is that, over
// `Divsteps.halfDelta`'s 59 steps, rounded up: 885 steps for 384 bits, exactly fifteen rounds, and 1,201 for 521 bits, in 21.

/// An odd modulus for ``WideSafeGCD``, as constants that fold into the specialized code.
protocol WideSafeGCDModulus {
    /// The modulus in signed 62-bit limbs, least significant first (limbs may be negative: a sparse form has fewer
    /// products), those past its size 0.
    static var modulus: InlineArray<9, Int64> { get }
    /// modulus⁻¹ mod 2⁶².
    static var inverse62: UInt64 { get }
    /// The modulus' size in bits.
    static var bitCount: Int { get }
}

/// P-384's field prime, 2³⁸⁴ − 2¹²⁸ − 2⁹⁶ + 2³² − 1.
enum P384FieldInversion: WideSafeGCDModulus {
    static var modulus: InlineArray<9, Int64> {
        @inline(__always) get { [0xFFFF_FFFF, 0 &- (1 &<< 34), -16, 0, 0, 0, 4096, 0, 0] }
    }

    static var inverse62: UInt64 { @inline(__always) get { 0x3FFF_FFFE_FFFF_FFFF } }
    static var bitCount: Int { @inline(__always) get { 384 } }
}

/// P-384's group order n.
enum P384OrderInversion: WideSafeGCDModulus {
    static var modulus: InlineArray<9, Int64> {
        // The low limbs up to 2¹⁸⁶, less 15 at 2¹⁸⁶, and 2³⁸⁴.
        @inline(__always) get { [0x2CEC_196A_CCC5_2973, 0x2068_36C9_22C2_9DEB, 0x3634_D81F_4372_DDF5, -15, 0, 0, 4096, 0, 0] }
    }

    static var inverse62: UInt64 { @inline(__always) get { 0x112B_9F76_1770_23BB } }
    static var bitCount: Int { @inline(__always) get { 384 } }
}

/// P-521's field prime, 2⁵²¹ − 1.
enum P521FieldInversion: WideSafeGCDModulus {
    static var modulus: InlineArray<9, Int64> { @inline(__always) get { [-1, 0, 0, 0, 0, 0, 0, 0, 1 &<< 25] } }
    static var inverse62: UInt64 { @inline(__always) get { 0x3FFF_FFFF_FFFF_FFFF } }
    static var bitCount: Int { @inline(__always) get { 521 } }
}

/// P-521's group order n.
enum P521OrderInversion: WideSafeGCDModulus {
    static var modulus: InlineArray<9, Int64> {
        // The low limbs up to 2²⁴⁸, less 1455 at 2²⁴⁸, and 2⁵²¹.
        @inline(__always) get {
            [0x3B6F_B71E_9138_6409, 0x2ED7_26E2_2671_1EBA, 0x3CC0_148F_709A_5D03, 0x21A1_E0EF_CBE5_9ADF, -1455, 0, 0, 0, 1 &<< 25]
        }
    }

    static var inverse62: UInt64 { @inline(__always) get { 0x22D0_A332_8656_6A39 } }
    static var bitCount: Int { @inline(__always) get { 521 } }
}

/// How many rounds the constant-time inversion takes.
package enum WideSafeGCDRounds {
    /// Enough for every input below a modulus of `bitCount` bits (see the top of the file). No input that random searches find needs the last one (384 bits)
    /// or two (521), so only a test of this number notices one too few.
    @inline(__always)
    package static func count(bitCount: Int) -> Int { ((45907 &* bitCount &+ 26313) / 19929 &+ 58) / 59 }
}

/// Bernstein–Yang inversion modulo `M`, in `limbs` signed 62-bit limbs (at most nine).
enum WideSafeGCD<let limbs: Int, M: WideSafeGCDModulus> {
    typealias Limbs = InlineArray<limbs, Int64>

    @inline(__always)
    static var rounds: Int { WideSafeGCDRounds.count(bitCount: M.bitCount) }

    @inline(__always)
    static var mask62: Int64 { Int64(bitPattern: UInt64.max &>> 2) }

    /// x⁻¹ mod M (0 for 0) for x in [0, M), in 64-bit words, least significant first: in constant time.
    static func invert(words x: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var d = Limbs(repeating: 0), e = Limbs(repeating: 0), f = modulus, g = split(x)
        e[0] = 1
        // zeta = −(delta + 1/2); delta starts at 1/2.
        var zeta: Int64 = -1
        for _ in 0..<rounds {
            let t = Divsteps.halfDelta(&zeta, UInt64(bitPattern: f[0]), UInt64(bitPattern: g[0]))
            updateDE(&d, &e, t)
            updateFG(&f, &g, t)
        }
        // g is 0 now and f ±1 (the gcd): d is ±x⁻¹.
        return joined(normalize(d, sign: f[limbs &- 1]))
    }

    /// ``invert(words:)`` in variable time: for public values only.
    static func invertVariableTime(words x: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var d = Limbs(repeating: 0), e = Limbs(repeating: 0), f = modulus, g = split(x)
        e[0] = 1
        // eta = −delta; delta starts at 1.
        var eta: Int64 = -1
        while !isZero(g) {
            let t = Divsteps.variableTime(&eta, UInt64(bitPattern: f[0]), UInt64(bitPattern: g[0]))
            updateDE(&d, &e, t)
            updateFG(&f, &g, t)
        }
        return joined(normalize(d, sign: f[limbs &- 1]))
    }

    /// The modulus in this many limbs.
    @inline(__always)
    static var modulus: Limbs {
        let whole = M.modulus
        var m = Limbs(repeating: 0)
        for index in 0..<limbs {
            m[index] = whole[index]
        }
        return m
    }

    @inline(__always)
    static func isZero(_ x: Limbs) -> Bool {
        var bits: Int64 = 0
        for index in 0..<limbs {
            bits |= x[index]
        }
        return bits == 0
    }

    /// 64-bit words in 62-bit limbs.
    @inline(__always)
    static func split(_ words: InlineArray<9, UInt64>) -> Limbs {
        var r = Limbs(repeating: 0)
        for index in 0..<limbs {
            let bit = 62 &* index, word = bit &>> 6, shift = UInt64(bit & 63)
            var value = words[word] &>> shift
            if shift > 2, word < 8 { value |= words[word &+ 1] &<< (64 &- shift) }
            r[index] = Int64(bitPattern: value) & mask62
        }
        return r
    }

    /// The 64-bit words of a value that isn't negative, its limbs in [0, 2⁶²).
    @inline(__always)
    static func joined(_ x: Limbs) -> InlineArray<9, UInt64> {
        var words = InlineArray<9, UInt64>(repeating: 0)
        for index in 0..<limbs {
            let bit = 62 &* index, word = bit &>> 6, shift = UInt64(bit & 63)
            let value = UInt64(bitPattern: x[index])
            words[word] |= value &<< shift
            if shift > 2, word < 8 { words[word &+ 1] |= value &>> (64 &- shift) }
        }
        return words
    }

    /// (f, g) = t·(f, g) / 2⁶², exactly.
    @inline(__always)
    static func updateFG(_ f: inout Limbs, _ g: inout Limbs, _ t: Divsteps.Matrix) {
        var cf = (Divsteps.product(t.u, f[0]) &+ Divsteps.product(t.v, g[0])) &>> 62
        var cg = (Divsteps.product(t.q, f[0]) &+ Divsteps.product(t.r, g[0])) &>> 62
        for index in 1..<limbs {
            let fi = f[index], gi = g[index]
            cf &+= Divsteps.product(t.u, fi) &+ Divsteps.product(t.v, gi)
            cg &+= Divsteps.product(t.q, fi) &+ Divsteps.product(t.r, gi)
            f[index &- 1] = Divsteps.low62(cf)
            g[index &- 1] = Divsteps.low62(cg)
            cf &>>= 62
            cg &>>= 62
        }
        f[limbs &- 1] = Int64(truncatingIfNeeded: cf)
        g[limbs &- 1] = Int64(truncatingIfNeeded: cg)
    }

    /// (d, e) = (t·(d, e) + M·(m_d, m_e)) / 2⁶², m_d and m_e chosen to clear the low 62 bits; d and e stay in
    /// (−2M, M). The modulus' zero limbs fold away.
    @inline(__always)
    static func updateDE(_ d: inout Limbs, _ e: inout Limbs, _ t: Divsteps.Matrix) {
        // [u, q] where d is negative, plus [v, r] where e is: keeps the results in range.
        let sd = d[limbs &- 1] &>> 63, se = e[limbs &- 1] &>> 63
        var md = (t.u & sd) &+ (t.v & se)
        var me = (t.q & sd) &+ (t.r & se)
        var cd = Divsteps.product(t.u, d[0]) &+ Divsteps.product(t.v, e[0])
        var ce = Divsteps.product(t.q, d[0]) &+ Divsteps.product(t.r, e[0])
        md &-= Int64(bitPattern: M.inverse62 &* UInt64(truncatingIfNeeded: cd) &+ UInt64(bitPattern: md)) & mask62
        me &-= Int64(bitPattern: M.inverse62 &* UInt64(truncatingIfNeeded: ce) &+ UInt64(bitPattern: me)) & mask62
        cd &+= Divsteps.product(M.modulus[0], md)
        ce &+= Divsteps.product(M.modulus[0], me)
        cd &>>= 62
        ce &>>= 62
        // (Written out: in a loop, LLVM built the modulus on the stack in every step, and branched on each of its limbs.)
        updateDE(1, &d, &e, t, md, me, &cd, &ce)
        updateDE(2, &d, &e, t, md, me, &cd, &ce)
        updateDE(3, &d, &e, t, md, me, &cd, &ce)
        updateDE(4, &d, &e, t, md, me, &cd, &ce)
        updateDE(5, &d, &e, t, md, me, &cd, &ce)
        updateDE(6, &d, &e, t, md, me, &cd, &ce)
        updateDE(7, &d, &e, t, md, me, &cd, &ce)
        updateDE(8, &d, &e, t, md, me, &cd, &ce)
        d[limbs &- 1] = Int64(truncatingIfNeeded: cd)
        e[limbs &- 1] = Int64(truncatingIfNeeded: ce)
    }

    /// ``updateDE(_:_:_:)``'s column `index`, if there is one.
    @inline(__always)
    static func updateDE(
        _ index: Int, _ d: inout Limbs, _ e: inout Limbs, _ t: Divsteps.Matrix, _ md: Int64, _ me: Int64, _ cd: inout Int128, _ ce: inout Int128
    ) {
        guard index < limbs else { return }
        let di = d[index], ei = e[index]
        cd &+= Divsteps.product(t.u, di) &+ Divsteps.product(t.v, ei)
        ce &+= Divsteps.product(t.q, di) &+ Divsteps.product(t.r, ei)
        if M.modulus[index] != 0 {
            cd &+= Divsteps.product(M.modulus[index], md)
            ce &+= Divsteps.product(M.modulus[index], me)
        }
        d[index &- 1] = Divsteps.low62(cd)
        e[index &- 1] = Divsteps.low62(ce)
        cd &>>= 62
        ce &>>= 62
    }

    /// r in (−2M, M), negated where `sign` is negative, brought into [0, M) with its limbs in [0, 2⁶²): by masks.
    @inline(__always)
    static func normalize(_ r: Limbs, sign: Int64) -> Limbs {
        var r = r
        // M added where r is negative: (−M, M). Then negated where f was −1.
        addModulus(&r, mask: r[limbs &- 1] &>> 63)
        let negate = sign &>> 63
        for index in 0..<limbs {
            r[index] = (r[index] ^ negate) &- negate
        }
        carry(&r)
        // And again where it's still negative: [0, M).
        addModulus(&r, mask: r[limbs &- 1] &>> 63)
        carry(&r)
        return r
    }

    @inline(__always)
    static func addModulus(_ r: inout Limbs, mask: Int64) {
        for index in 0..<limbs {
            r[index] &+= M.modulus[index] & mask
        }
    }

    /// Every limb but the top one brought into [0, 2⁶²).
    @inline(__always)
    static func carry(_ r: inout Limbs) {
        for index in 1..<limbs {
            r[index] &+= r[index &- 1] &>> 62
            r[index &- 1] &= mask62
        }
    }
}
