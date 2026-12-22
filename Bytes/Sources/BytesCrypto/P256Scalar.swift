// P-256's scalars, integers mod the group order n, in their own type as `P256Field` holds the field: four limbs as
// stored properties and a Montgomery product written for n's shape. n's top limbs are n₂ = 2⁶⁴ − 1 and
// n₃ = 2⁶⁴ − 2³², so m·n₂ + m·n₃·2⁶⁴ = m·2¹²⁸ + m·2⁶⁴ − m·2⁹⁶ − m is shifts and one borrow chain; only m·n₀ and m·n₁
// multiply. ECDSA signing's k⁻¹ is about 300 products; `Residue<4, P256OrderModulus>`, the type this replaced, runs
// the same CIOS rows generically (2026-12-21, CryptoComparison/RESULTS.md).
//
// The product interleaves multiplication and reduction a row at a time (CIOS), as `Residue` does: each row's
// multiplications by bᵢ are independent of the previous row's reduction, so they overlap with it. The separated form
// `P256Field` uses (the 512-bit product, then four reduction rounds over the low half in a rolling window) took 0.8%
// fewer instructions a signature but 1.8% more cycles: here each round's m needs a multiplication (−n⁻¹ isn't 1 as it
// is for p), and the four rounds are one dependent chain with nothing beside them. Carries and borrows are `Builtin`
// overflow intrinsics (ECField.swift's `addWithCarry`, `subtractWithBorrow`), so no branches and no saved flags.
// Parsing, writing, and the variable-time inversion go through `Residue`: the same Montgomery form (R = 2²⁵⁶), so
// converting is free.

/// An integer mod P-256's group order n in Montgomery form (aR mod n, R = 2²⁵⁶), always fully reduced.
package struct P256Scalar: ModularArithmetic {
    var w0, w1, w2, w3: UInt64

    @inline(__always)
    init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    typealias Generic = Residue<4, P256OrderModulus>

    @inline(__always)
    init(_ generic: Generic) {
        self.init(generic.words[0], generic.words[1], generic.words[2], generic.words[3])
    }

    @inline(__always)
    var generic: Generic {
        var words = InlineArray<4, UInt64>(repeating: 0)
        words[0] = w0
        words[1] = w1
        words[2] = w2
        words[3] = w3
        return Generic(montgomeryWords: words)
    }

    /// n's limbs.
    @inline(__always) static var n0: UInt64 { 0xF3B9_CAC2_FC63_2551 }
    @inline(__always) static var n1: UInt64 { 0xBCE6_FAAD_A717_9E84 }
    @inline(__always) static var n2: UInt64 { 0xFFFF_FFFF_FFFF_FFFF }
    @inline(__always) static var n3: UInt64 { 0xFFFF_FFFF_0000_0000 }
    /// −n⁻¹ mod 2⁶⁴.
    @inline(__always) static var negativeInverse: UInt64 { 0xCCD1_C8AA_EE00_BC4F }

    package static var byteCount: Int { 32 }
    package static var limbCount: Int { 4 }
    package static var zero: Self { @inline(__always) get { Self(0, 0, 0, 0) } }
    package static var one: Self { @inline(__always) get { Self(0x0C46_353D_039C_DAAF, 0x4319_0552_58E8_617B, 0, 0x0000_0000_FFFF_FFFF) } }

    /// t − n if that isn't negative, else t, for t (with its fifth word `top`) below 2n: constant-time.
    @inline(__always)
    static func reduceOnce(_ t0: UInt64, _ t1: UInt64, _ t2: UInt64, _ t3: UInt64, top: UInt64) -> Self {
        var borrow: UInt64 = 0
        let d0 = P256Field.sbb(t0, n0, &borrow), d1 = P256Field.sbb(t1, n1, &borrow)
        let d2 = P256Field.sbb(t2, n2, &borrow), d3 = P256Field.sbb(t3, n3, &borrow)
        _ = P256Field.sbb(top, 0, &borrow)
        // All ones where the subtraction went negative: keep t.
        let keep = 0 &- borrow
        return Self(t0 & keep | d0 & ~keep, t1 & keep | d1 & ~keep, t2 & keep | d2 & ~keep, t3 & keep | d3 & ~keep)
    }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var carry: UInt64 = 0
        let s0 = P256Field.adc(a.w0, b.w0, &carry), s1 = P256Field.adc(a.w1, b.w1, &carry)
        let s2 = P256Field.adc(a.w2, b.w2, &carry), s3 = P256Field.adc(a.w3, b.w3, &carry)
        return reduceOnce(s0, s1, s2, s3, top: carry)
    }

    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var borrow: UInt64 = 0
        let d0 = P256Field.sbb(a.w0, b.w0, &borrow), d1 = P256Field.sbb(a.w1, b.w1, &borrow)
        let d2 = P256Field.sbb(a.w2, b.w2, &borrow), d3 = P256Field.sbb(a.w3, b.w3, &borrow)
        // n back where the difference went negative.
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        let r0 = P256Field.adc(d0, n0 & mask, &carry), r1 = P256Field.adc(d1, n1 & mask, &carry)
        let r2 = P256Field.adc(d2, n2 & mask, &carry), r3 = P256Field.adc(d3, n3 & mask, &carry)
        return Self(r0, r1, r2, r3)
    }

    package var doubled: Self { @inline(__always) get { self + self } }
    package var negated: Self { @inline(__always) get { Self.zero - self } }

    /// abR⁻¹ mod n: four CIOS rows and one conditional subtraction; constant time.
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self {
        var t0: UInt64 = 0, t1: UInt64 = 0, t2: UInt64 = 0, t3: UInt64 = 0, top: UInt64 = 0
        row(a, b.w0, &t0, &t1, &t2, &t3, &top)
        row(a, b.w1, &t0, &t1, &t2, &t3, &top)
        row(a, b.w2, &t0, &t1, &t2, &t3, &top)
        row(a, b.w3, &t0, &t1, &t2, &t3, &top)
        return reduceOnce(t0, t1, t2, t3, top: top)
    }

    /// One CIOS row: t += a·bᵢ, then t = (t + m·n) / 2⁶⁴ with m = t₀·(−n⁻¹) clearing t₀. t (with `top`, 0 or 1)
    /// stays below 2n. m = 0 adds nothing (every borrow and carry of m·n is then 0).
    ///
    /// Requires a < n (a reduced left operand, as every `P256Scalar` is): the bound t < 2n, and with it `top`'s single
    /// bit and the carry-free top limb, rests on t + a·bᵢ + m·n ≤ (2n − 1) + (n − 1)(2⁶⁴ − 1) + n(2⁶⁴ − 1) = 2⁶⁴(2n − 1).
    @inline(__always)
    static func row(
        _ a: Self, _ bi: UInt64, _ t0: inout UInt64, _ t1: inout UInt64, _ t2: inout UInt64, _ t3: inout UInt64, _ top: inout UInt64
    ) {
        // r = a·bᵢ, five words in one chain (the top word can't carry out: a·bᵢ < 2³²⁰ − 2²⁵⁶), added to t in another.
        let (g0, k0) = a.w0.multipliedFullWidth(by: bi)
        let (g1, k1) = a.w1.multipliedFullWidth(by: bi)
        let (g2, k2) = a.w2.multipliedFullWidth(by: bi)
        let (g3, k3) = a.w3.multipliedFullWidth(by: bi)
        var rc: UInt64 = 0
        let r1 = P256Field.adc(k1, g0, &rc), r2 = P256Field.adc(k2, g1, &rc), r3 = P256Field.adc(k3, g2, &rc)
        let r4 = g3 &+ rc
        var cc: UInt64 = 0
        let s0 = P256Field.adc(t0, k0, &cc), s1 = P256Field.adc(t1, r1, &cc)
        let s2 = P256Field.adc(t2, r2, &cc), s3 = P256Field.adc(t3, r3, &cc)
        // t + top·R + r ≤ 2n − 1 + (n − 1)(2⁶⁴ − 1) = n(2⁶⁴ + 1) − 2⁶⁴, below 2³²⁰ as n < 2²⁵⁶ − 2²²⁴ + 2¹⁹²: no carry
        // out of the fifth word (`Residue`'s row keeps one, for moduli closer to R).
        let s4 = top &+ r4 &+ cc
        // q = m·n, five words: l₀, l₁ + h₀, h₁ + v₀, v₁, v₂ with v = m·n₂ + m·n₃·2⁶⁴ = (m·2⁶⁴ + m·2¹²⁸) − (m + m·2⁹⁶),
        // three words by one borrow chain, never negative (so no borrow out); m·n < 2³²⁰ − 2²⁵⁶, so no carry out.
        let m = s0 &* negativeInverse
        let (h0, l0) = m.multipliedFullWidth(by: n0)
        let (h1, l1) = m.multipliedFullWidth(by: n1)
        var borrow: UInt64 = 0
        let v0 = P256Field.sbb(0, m, &borrow)
        let v1 = P256Field.sbb(m, m &<< 32, &borrow)
        let v2 = P256Field.sbb(m, m &>> 32, &borrow)
        var qc: UInt64 = 0
        let q1 = P256Field.adc(l1, h0, &qc)
        let q2 = P256Field.adc(h1, v0, &qc)
        let q3 = P256Field.adc(v1, 0, &qc)
        let q4 = v2 &+ qc
        // s + q, shifted down a word: s₀ + l₀ is 0 mod 2⁶⁴ by m's choice, only its carry kept.
        var c: UInt64 = 0
        _ = P256Field.adc(s0, l0, &c)
        t0 = P256Field.adc(s1, q1, &c)
        t1 = P256Field.adc(s2, q2, &c)
        t2 = P256Field.adc(s3, q3, &c)
        t3 = P256Field.adc(s4, q4, &c)
        // s + q ≤ 2⁶⁴(2n − 1): the carry out is the new top word.
        top = c
    }

    package var squared: Self { @inline(__always) get { self * self } }

    package var zeroMask: UInt64 { @inline(__always) get { BytesCrypto.zeroMask(w0 | w1 | w2 | w3) } }

    @inline(__always)
    package func equalMask(_ other: Self) -> UInt64 {
        BytesCrypto.zeroMask((w0 ^ other.w0) | (w1 ^ other.w1) | (w2 ^ other.w2) | (w3 ^ other.w3))
    }

    @inline(__always)
    package static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(a.w0 & ~mask | b.w0 & mask, a.w1 & ~mask | b.w1 & mask, a.w2 & ~mask | b.w2 & mask, a.w3 & ~mask | b.w3 & mask)
    }

    /// self^exponent, the exponent public (`Residue.power`, through the generic product: nothing hot uses it).
    package func power(_ exponent: InlineArray<6, UInt64>) -> Self { Self(generic.power(exponent)) }

    /// self^(n − 2) (0 for 0). n − 2's top 128 bits are 32 ones, 32 zeros and 64 ones, made from xₖ = self^(2ᵏ − 1);
    /// its low 128 bits by 4-bit windows over self¹…self¹⁵. 53 products and 253 squarings, against the generic
    /// power's 69 and 252. Constant time: the same operations for every input (the exponent's nibbles, from a
    /// constant, choose the table entries).
    package var inverted: Self {
        // table[k] = self^k (entry 0 isn't read: every nibble of n − 2's low half is nonzero). A literal:
        // `InlineArray(repeating:)` left an out-of-line call to its closure.
        var table: InlineArray<16, Self> = [.one, self, self, self, self, self, self, self, self, self, self, self, self, self, self, self]
        for index in 2..<16 {
            table[index] = table[index &- 1] * self
        }
        let x2 = table[3], x3 = table[7]
        let x6 = x3.squared(times: 3) * x3
        let x12 = x6.squared(times: 6) * x6
        let x15 = x12.squared(times: 3) * x3
        let x30 = x15.squared(times: 15) * x15
        let x32 = x30.squared(times: 2) * x2
        var result = x32.squared(times: 64) * x32 // 32 ones, 32 zeros, 32 ones
        result = result.squared(times: 32) * x32 // 32 more ones
        // n − 2's low 128 bits, most significant nibble first.
        // Through a span: passed by value, the 512-byte table was copied (`memcpy`) at every window step, 32 copies an
        // inversion, whose cost followed the stack's alignment (about 190 instructions a signature from one process to
        // the next, which hid as noise in `Tools/ct-check`).
        let entries = table.span
        result = result.window(0xBCE6_FAAD_A717_9E84, entries)
        return result.window(0xF3B9_CAC2_FC63_254F, entries)
    }

    /// self^(2⁶⁴) · x^word, given table[k] = x^k: sixteen 4-bit windows of `word` (a public constant).
    @inline(__always)
    func window(_ word: UInt64, _ table: Span<Self>) -> Self {
        var result = self
        // A counted loop: `stride(from:through:by:)`'s iterator stayed an out-of-line call here.
        for index in 0..<16 {
            let nibble = Int(truncatingIfNeeded: (word &>> UInt64(60 &- 4 &* index)) & 0xF)
            result = result.squared(times: 4) * table[nibble]
        }
        return result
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

    package var invertedVariableTime: Self { Self(generic.invertedVariableTime) }

    package init?(bigEndian bytes: RawSpan) {
        guard let value = Generic(bigEndian: bytes) else { return nil }
        self.init(value)
    }

    package init(reducingBigEndian bytes: RawSpan) { self.init(Generic(reducingBigEndian: bytes)) }

    package func write(bigEndianTo output: inout MutableRawSpan, at offset: Int) { generic.write(bigEndianTo: &output, at: offset) }

    package init?(canonicalWords words: InlineArray<6, UInt64>) {
        guard let value = Generic(canonicalWords: words) else { return nil }
        self.init(value)
    }

    package var canonicalWords: InlineArray<6, UInt64> { generic.canonicalWords }
    package var isOdd: Bool { generic.isOdd }

    @unsafe @inline(__always)
    package init(montgomeryLimbs limbs: UnsafePointer<UInt64>) {
        // Unsafe: the caller's four limbs at `limbs`, as the protocol requires.
        self.init(unsafe limbs[0], unsafe limbs[1], unsafe limbs[2], unsafe limbs[3])
    }

    package func appendMontgomeryLimbs(to limbs: inout [UInt64]) {
        limbs.append(w0)
        limbs.append(w1)
        limbs.append(w2)
        limbs.append(w3)
    }
}
