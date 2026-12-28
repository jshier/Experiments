// The products of 256-bit and 384-bit integers, before any reduction: what P-256's field and Curve25519's share, and
// P-384's field. Four limbs in and eight out, all in registers, or six and twelve; the carries are `P256Field.adc`'s
// chains. Each field reduces the result its own way.

/// Products of four-limb and six-limb integers, least significant limb first.
enum WideProduct {
    /// Eight limbs, the least significant first.
    typealias Limbs = (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)

    /// a·b by separated operand scanning: 16 products, a row for each limb of b.
    @inline(__always)
    static func multiply(
        _ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ b0: UInt64, _ b1: UInt64, _ b2: UInt64, _ b3: UInt64
    ) -> Limbs {
        // Row 0.
        let (h0, z0) = a0.multipliedFullWidth(by: b0)
        let (h1, l1) = a1.multipliedFullWidth(by: b0)
        let (h2, l2) = a2.multipliedFullWidth(by: b0)
        let (h3, l3) = a3.multipliedFullWidth(by: b0)
        var c: UInt64 = 0
        var z1 = P256Field.adc(l1, h0, &c), z2 = P256Field.adc(l2, h1, &c), z3 = P256Field.adc(l3, h2, &c)
        var z4 = h3 &+ c
        var z5: UInt64 = 0, z6: UInt64 = 0, z7: UInt64 = 0
        // Rows 1–3, each summed in one chain and added at its offset in another.
        row(a0, a1, a2, a3, b1, &z1, &z2, &z3, &z4, &z5)
        row(a0, a1, a2, a3, b2, &z2, &z3, &z4, &z5, &z6)
        row(a0, a1, a2, a3, b3, &z3, &z4, &z5, &z6, &z7)
        return (z0, z1, z2, z3, z4, z5, z6, z7)
    }

    /// Adds a·bᵢ to the five words s₀…s₄ (s₄'s carry out is 0: the product so far fits).
    @inline(__always)
    private static func row(
        _ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ bi: UInt64,
        _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64, _ s4: inout UInt64
    ) {
        let (g0, k0) = a0.multipliedFullWidth(by: bi)
        let (g1, k1) = a1.multipliedFullWidth(by: bi)
        let (g2, k2) = a2.multipliedFullWidth(by: bi)
        let (g3, k3) = a3.multipliedFullWidth(by: bi)
        var rc: UInt64 = 0
        let r1 = P256Field.adc(k1, g0, &rc), r2 = P256Field.adc(k2, g1, &rc), r3 = P256Field.adc(k3, g2, &rc)
        let r4 = g3 &+ rc
        var cc: UInt64 = 0
        s0 = P256Field.adc(s0, k0, &cc)
        s1 = P256Field.adc(s1, r1, &cc)
        s2 = P256Field.adc(s2, r2, &cc)
        s3 = P256Field.adc(s3, r3, &cc)
        s4 = P256Field.adc(s4, r4, &cc)
    }

    /// a², BoringSSL's dedicated square: the six cross products in three chains, doubled by `adds`/`adcs` (x + x, not
    /// shifts), the diagonal's squares added in one chain. Ten products.
    @inline(__always)
    static func square(_ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> Limbs {
        let (h01, l01) = a0.multipliedFullWidth(by: a1)
        let (h02, l02) = a0.multipliedFullWidth(by: a2)
        let (h03, l03) = a0.multipliedFullWidth(by: a3)
        let (h12, l12) = a1.multipliedFullWidth(by: a2)
        let (h13, l13) = a1.multipliedFullWidth(by: a3)
        let (h23, l23) = a2.multipliedFullWidth(by: a3)
        // a₀'s row at offset 1.
        var c: UInt64 = 0
        var z2 = P256Field.adc(h01, l02, &c), z3 = P256Field.adc(h02, l03, &c)
        var z4 = h03 &+ c
        // a₁'s row (a₁a₂, a₁a₃) at offset 3, summed, then added.
        c = 0
        let w4 = P256Field.adc(h12, l13, &c)
        let w5 = h13 &+ c
        c = 0
        z3 = P256Field.adc(z3, l12, &c)
        z4 = P256Field.adc(z4, w4, &c)
        var z5 = w5 &+ c
        // a₂a₃ at offset 5.
        c = 0
        z5 = P256Field.adc(z5, l23, &c)
        var z6 = h23 &+ c
        // Doubled.
        c = 0
        var z1 = P256Field.adc(l01, l01, &c)
        z2 = P256Field.adc(z2, z2, &c)
        z3 = P256Field.adc(z3, z3, &c)
        z4 = P256Field.adc(z4, z4, &c)
        z5 = P256Field.adc(z5, z5, &c)
        z6 = P256Field.adc(z6, z6, &c)
        var z7 = c
        // The squares on the diagonal.
        let (s0h, z0) = a0.multipliedFullWidth(by: a0)
        let (s1h, s1l) = a1.multipliedFullWidth(by: a1)
        let (s2h, s2l) = a2.multipliedFullWidth(by: a2)
        let (s3h, s3l) = a3.multipliedFullWidth(by: a3)
        c = 0
        z1 = P256Field.adc(z1, s0h, &c)
        z2 = P256Field.adc(z2, s1l, &c)
        z3 = P256Field.adc(z3, s1h, &c)
        z4 = P256Field.adc(z4, s2l, &c)
        z5 = P256Field.adc(z5, s2h, &c)
        z6 = P256Field.adc(z6, s3l, &c)
        z7 = P256Field.adc(z7, s3h, &c)
        return (z0, z1, z2, z3, z4, z5, z6, z7)
    }

    // MARK: Six limbs

    /// Twelve limbs, the least significant first.
    typealias TwelveLimbs = (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)

    /// a·b for six limbs each, by rows as the four-limb product: 36 products.
    @inline(__always)
    static func multiply(
        _ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64,
        _ b0: UInt64, _ b1: UInt64, _ b2: UInt64, _ b3: UInt64, _ b4: UInt64, _ b5: UInt64
    ) -> TwelveLimbs {
        // Row 0.
        let (h0, z0) = a0.multipliedFullWidth(by: b0)
        let (h1, l1) = a1.multipliedFullWidth(by: b0)
        let (h2, l2) = a2.multipliedFullWidth(by: b0)
        let (h3, l3) = a3.multipliedFullWidth(by: b0)
        let (h4, l4) = a4.multipliedFullWidth(by: b0)
        let (h5, l5) = a5.multipliedFullWidth(by: b0)
        var c: UInt64 = 0
        var z1 = P256Field.adc(l1, h0, &c), z2 = P256Field.adc(l2, h1, &c), z3 = P256Field.adc(l3, h2, &c)
        var z4 = P256Field.adc(l4, h3, &c), z5 = P256Field.adc(l5, h4, &c)
        var z6 = h5 &+ c
        var z7: UInt64 = 0, z8: UInt64 = 0, z9: UInt64 = 0, z10: UInt64 = 0, z11: UInt64 = 0
        // Rows 1–5, each summed in one chain and added at its offset in another.
        row(a0, a1, a2, a3, a4, a5, b1, &z1, &z2, &z3, &z4, &z5, &z6, &z7)
        row(a0, a1, a2, a3, a4, a5, b2, &z2, &z3, &z4, &z5, &z6, &z7, &z8)
        row(a0, a1, a2, a3, a4, a5, b3, &z3, &z4, &z5, &z6, &z7, &z8, &z9)
        row(a0, a1, a2, a3, a4, a5, b4, &z4, &z5, &z6, &z7, &z8, &z9, &z10)
        row(a0, a1, a2, a3, a4, a5, b5, &z5, &z6, &z7, &z8, &z9, &z10, &z11)
        return (z0, z1, z2, z3, z4, z5, z6, z7, z8, z9, z10, z11)
    }

    /// Adds a·bᵢ to the seven words s₀…s₆ (s₆ is 0 before; its carry out is 0: the product so far fits).
    @inline(__always)
    private static func row(
        _ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64, _ bi: UInt64,
        _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64, _ s4: inout UInt64, _ s5: inout UInt64, _ s6: inout UInt64
    ) {
        let (g0, k0) = a0.multipliedFullWidth(by: bi)
        let (g1, k1) = a1.multipliedFullWidth(by: bi)
        let (g2, k2) = a2.multipliedFullWidth(by: bi)
        let (g3, k3) = a3.multipliedFullWidth(by: bi)
        let (g4, k4) = a4.multipliedFullWidth(by: bi)
        let (g5, k5) = a5.multipliedFullWidth(by: bi)
        var rc: UInt64 = 0
        let r1 = P256Field.adc(k1, g0, &rc), r2 = P256Field.adc(k2, g1, &rc), r3 = P256Field.adc(k3, g2, &rc)
        let r4 = P256Field.adc(k4, g3, &rc), r5 = P256Field.adc(k5, g4, &rc)
        let r6 = g5 &+ rc
        var cc: UInt64 = 0
        s0 = P256Field.adc(s0, k0, &cc)
        s1 = P256Field.adc(s1, r1, &cc)
        s2 = P256Field.adc(s2, r2, &cc)
        s3 = P256Field.adc(s3, r3, &cc)
        s4 = P256Field.adc(s4, r4, &cc)
        s5 = P256Field.adc(s5, r5, &cc)
        s6 = r6 &+ cc
    }

    /// a² for six limbs: the fifteen cross products by rows, doubled by `adds`/`adcs`, and the six squares on the
    /// diagonal added in one chain. 21 products.
    @inline(__always)
    static func square(_ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64) -> TwelveLimbs {
        // a₀'s row at offset 1.
        let (h01, l01) = a0.multipliedFullWidth(by: a1)
        let (h02, l02) = a0.multipliedFullWidth(by: a2)
        let (h03, l03) = a0.multipliedFullWidth(by: a3)
        let (h04, l04) = a0.multipliedFullWidth(by: a4)
        let (h05, l05) = a0.multipliedFullWidth(by: a5)
        var c: UInt64 = 0
        var z2 = P256Field.adc(h01, l02, &c), z3 = P256Field.adc(h02, l03, &c)
        var z4 = P256Field.adc(h03, l04, &c), z5 = P256Field.adc(h04, l05, &c)
        var z6 = h05 &+ c
        // a₁'s at offset 3, summed, then added.
        let (h12, l12) = a1.multipliedFullWidth(by: a2)
        let (h13, l13) = a1.multipliedFullWidth(by: a3)
        let (h14, l14) = a1.multipliedFullWidth(by: a4)
        let (h15, l15) = a1.multipliedFullWidth(by: a5)
        c = 0
        let v4 = P256Field.adc(h12, l13, &c), v5 = P256Field.adc(h13, l14, &c), v6 = P256Field.adc(h14, l15, &c)
        let v7 = h15 &+ c
        c = 0
        z3 = P256Field.adc(z3, l12, &c)
        z4 = P256Field.adc(z4, v4, &c)
        z5 = P256Field.adc(z5, v5, &c)
        z6 = P256Field.adc(z6, v6, &c)
        var z7 = v7 &+ c
        // a₂'s at offset 5.
        let (h23, l23) = a2.multipliedFullWidth(by: a3)
        let (h24, l24) = a2.multipliedFullWidth(by: a4)
        let (h25, l25) = a2.multipliedFullWidth(by: a5)
        c = 0
        let u6 = P256Field.adc(h23, l24, &c), u7 = P256Field.adc(h24, l25, &c)
        let u8 = h25 &+ c
        c = 0
        z5 = P256Field.adc(z5, l23, &c)
        z6 = P256Field.adc(z6, u6, &c)
        z7 = P256Field.adc(z7, u7, &c)
        var z8 = u8 &+ c
        // a₃'s at offset 7, and a₄a₅ at offset 9.
        let (h34, l34) = a3.multipliedFullWidth(by: a4)
        let (h35, l35) = a3.multipliedFullWidth(by: a5)
        let (h45, l45) = a4.multipliedFullWidth(by: a5)
        c = 0
        let t8 = P256Field.adc(h34, l35, &c), t9 = P256Field.adc(h35, l45, &c)
        let t10 = h45 &+ c
        c = 0
        z7 = P256Field.adc(z7, l34, &c)
        z8 = P256Field.adc(z8, t8, &c)
        var z9 = P256Field.adc(t9, 0, &c)
        var z10 = t10 &+ c
        // Doubled.
        c = 0
        var z1 = P256Field.adc(l01, l01, &c)
        z2 = P256Field.adc(z2, z2, &c)
        z3 = P256Field.adc(z3, z3, &c)
        z4 = P256Field.adc(z4, z4, &c)
        z5 = P256Field.adc(z5, z5, &c)
        z6 = P256Field.adc(z6, z6, &c)
        z7 = P256Field.adc(z7, z7, &c)
        z8 = P256Field.adc(z8, z8, &c)
        z9 = P256Field.adc(z9, z9, &c)
        z10 = P256Field.adc(z10, z10, &c)
        var z11 = c
        // The squares on the diagonal.
        let (s0h, z0) = a0.multipliedFullWidth(by: a0)
        let (s1h, s1l) = a1.multipliedFullWidth(by: a1)
        let (s2h, s2l) = a2.multipliedFullWidth(by: a2)
        let (s3h, s3l) = a3.multipliedFullWidth(by: a3)
        let (s4h, s4l) = a4.multipliedFullWidth(by: a4)
        let (s5h, s5l) = a5.multipliedFullWidth(by: a5)
        c = 0
        z1 = P256Field.adc(z1, s0h, &c)
        z2 = P256Field.adc(z2, s1l, &c)
        z3 = P256Field.adc(z3, s1h, &c)
        z4 = P256Field.adc(z4, s2l, &c)
        z5 = P256Field.adc(z5, s2h, &c)
        z6 = P256Field.adc(z6, s3l, &c)
        z7 = P256Field.adc(z7, s3h, &c)
        z8 = P256Field.adc(z8, s4l, &c)
        z9 = P256Field.adc(z9, s4h, &c)
        z10 = P256Field.adc(z10, s5l, &c)
        z11 = P256Field.adc(z11, s5h, &c)
        return (z0, z1, z2, z3, z4, z5, z6, z7, z8, z9, z10, z11)
    }
}
