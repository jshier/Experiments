internal import Bytes

// P-256's field in its own type: four limbs as stored properties, and the Montgomery product written for the prime's
// shape, p = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1 (limbs FFFFFFFFFFFFFFFF, 00000000FFFFFFFF, 0, FFFFFFFF00000001; −p⁻¹ mod 2⁶⁴
// = 1). The generic `Residue<4, …>` spent about 200 instructions on a product (RESULTS-ecc.md's attempts at P-256's
// special reduction inside it were slower); this one about 120 (a square, `square`'s ten products, 102 in the
// inversion's loop): the 512-bit product first, its rows' carries in `adcs` chains, then four reduction rounds each
// adding m·2³² (two shifts: m ≪ 32 and m ≫ 32 into the next two limbs) and m·p₃ (one full-width multiplication by p's
// top limb) in one carry chain (CryptoComparison/RESULTS.md, phase 3).
//
// The carries are LLVM's overflow intrinsics through `Builtin` (`adc` and `sbb`, over ECField.swift's `addWithCarry`
// and `subtractWithBorrow`): two `uadd.with.overflow`s and the OR of their overflow bits, exactly what clang emits for
// `__builtin_addcll`. A C copy with that builtin (`bytes_p256_multiply`, removed 2026-12-12) had made 12% fewer cycles
// an ECDH than the UInt128 carries this file used, which compile to longer chains and save the flags between
// interleaved ones; with the intrinsics the Swift product compiles to the C's instructions, and ECDH took 4% fewer
// cycles than with the C (CRYPTO-OPTIMIZATION.md §3.8). The rest (parsing, writing, inversion's variable-time form) goes
// through `Residue`: the same Montgomery form, so converting is free.

/// An element of P-256's field in Montgomery form (aR mod p, R = 2²⁵⁶), always fully reduced.
package struct P256Field: ModularArithmetic {
    @usableFromInline var w0, w1, w2, w3: UInt64

    @inline(__always)
    init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    typealias Generic = Residue<4, P256FieldModulus>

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

    /// p's limbs.
    @inline(__always) static var p0: UInt64 { 0xFFFF_FFFF_FFFF_FFFF }
    @inline(__always) static var p1: UInt64 { 0x0000_0000_FFFF_FFFF }
    @inline(__always) static var p3: UInt64 { 0xFFFF_FFFF_0000_0001 }

    package static var byteCount: Int { 32 }
    package static var limbCount: Int { 4 }
    package static var zero: Self { @inline(__always) get { Self(0, 0, 0, 0) } }
    package static var one: Self { @inline(__always) get { Self(0x0000_0000_0000_0001, 0xFFFF_FFFF_0000_0000, 0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_FFFF_FFFE) } }

    /// a + b + carry: the sum's word, and the carry out (0 or 1) in `carry` (`addWithCarry`, one `adcs` in a chain).
    @_transparent
    static func adc(_ a: UInt64, _ b: UInt64, _ carry: inout UInt64) -> UInt64 {
        let result = addWithCarry(a, b, carry)
        carry = result.carry
        return result.sum
    }

    /// a − b − borrow: the difference's word, and the borrow out (0 or 1) in `borrow` (`subtractWithBorrow`, one
    /// `sbcs` in a chain).
    @_transparent
    static func sbb(_ a: UInt64, _ b: UInt64, _ borrow: inout UInt64) -> UInt64 {
        let result = subtractWithBorrow(a, b, borrow)
        borrow = result.borrow
        return result.difference
    }

    /// t − p if that isn't negative, else t, for t (with its fifth word `top`) below 2p: constant-time.
    @inline(__always)
    static func reduceOnce(_ t0: UInt64, _ t1: UInt64, _ t2: UInt64, _ t3: UInt64, top: UInt64) -> Self {
        var borrow: UInt64 = 0
        let d0 = sbb(t0, p0, &borrow), d1 = sbb(t1, p1, &borrow), d2 = sbb(t2, 0, &borrow), d3 = sbb(t3, p3, &borrow)
        _ = sbb(top, 0, &borrow)
        // All ones where the subtraction went negative: keep t.
        let keep = 0 &- borrow
        return Self(t0 & keep | d0 & ~keep, t1 & keep | d1 & ~keep, t2 & keep | d2 & ~keep, t3 & keep | d3 & ~keep)
    }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var carry: UInt64 = 0
        let s0 = adc(a.w0, b.w0, &carry), s1 = adc(a.w1, b.w1, &carry), s2 = adc(a.w2, b.w2, &carry), s3 = adc(a.w3, b.w3, &carry)
        return reduceOnce(s0, s1, s2, s3, top: carry)
    }

    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var borrow: UInt64 = 0
        let d0 = sbb(a.w0, b.w0, &borrow), d1 = sbb(a.w1, b.w1, &borrow), d2 = sbb(a.w2, b.w2, &borrow), d3 = sbb(a.w3, b.w3, &borrow)
        // p back where the difference went negative.
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        let r0 = adc(d0, p0 & mask, &carry), r1 = adc(d1, p1 & mask, &carry), r2 = adc(d2, 0, &carry), r3 = adc(d3, p3 & mask, &carry)
        return Self(r0, r1, r2, r3)
    }

    package var doubled: Self { @inline(__always) get { self + self } }
    package var negated: Self { @inline(__always) get { Self.zero - self } }

    /// abR⁻¹ mod p: the 512-bit product (separated operand scanning), then four reduction rounds, each clearing the
    /// lowest limb t with t·p (t + t·(2⁶⁴ − 1) = t·2⁶⁴; the next limbs gain t·2³² and t·(2⁶⁴ − 2³² + 1)), and one
    /// conditional subtraction; constant time.
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self {
        // Row 0.
        let (h0, z0) = a.w0.multipliedFullWidth(by: b.w0)
        let (h1, l1) = a.w1.multipliedFullWidth(by: b.w0)
        let (h2, l2) = a.w2.multipliedFullWidth(by: b.w0)
        let (h3, l3) = a.w3.multipliedFullWidth(by: b.w0)
        var c: UInt64 = 0
        var z1 = adc(l1, h0, &c), z2 = adc(l2, h1, &c), z3 = adc(l3, h2, &c)
        var z4 = h3 &+ c
        var z5: UInt64 = 0, z6: UInt64 = 0, z7: UInt64 = 0
        // Rows 1–3, each summed in one chain and added at its offset in another.
        row(a, b.w1, &z1, &z2, &z3, &z4, &z5)
        row(a, b.w2, &z2, &z3, &z4, &z5, &z6)
        row(a, b.w3, &z3, &z4, &z5, &z6, &z7)
        return reduce(z0, z1, z2, z3, z4, z5, z6, z7)
    }

    /// z·R⁻¹ mod p for the 512-bit z = z₀…z₇ below p·R.
    @inline(__always)
    static func reduce(
        _ z0: UInt64, _ z1: UInt64, _ z2: UInt64, _ z3: UInt64, _ z4: UInt64, _ z5: UInt64, _ z6: UInt64, _ z7: UInt64
    ) -> Self {
        var z1 = z1, z2 = z2, z3 = z3, z4 = z4, z5 = z5, z6 = z6, z7 = z7, z8: UInt64 = 0
        var c: UInt64
        // Reduction: each round's carry runs on through the words above it, to z₈, in the round's own chain. (Folding
        // it into the next round's chain saved 10% of the instructions, the flags' saves and restores between the
        // interleaved chains, but cost 3.5% of ECDH's cycles: the rounds then wait on each other. Deferring all four
        // carries to one chain at the end was slower in both. BoringSSL's shape, m·p₃ by a borrow chain and the low half
        // reduced in a rolling four-word window with the upper half added once, had 16 `umulh` against 20 and was 3%
        // faster a square in a probe, but here took 1.0% more instructions an ECDH for the same cycles: 2026-12-21.)
        c = reductionRound(z0, &z1, &z2, &z3, &z4)
        z5 = adc(z5, 0, &c)
        z6 = adc(z6, 0, &c)
        z7 = adc(z7, 0, &c)
        z8 = adc(z8, 0, &c)
        c = reductionRound(z1, &z2, &z3, &z4, &z5)
        z6 = adc(z6, 0, &c)
        z7 = adc(z7, 0, &c)
        z8 = adc(z8, 0, &c)
        c = reductionRound(z2, &z3, &z4, &z5, &z6)
        z7 = adc(z7, 0, &c)
        z8 = adc(z8, 0, &c)
        c = reductionRound(z3, &z4, &z5, &z6, &z7)
        z8 = adc(z8, 0, &c)
        // z₄…z₇ with z₈ is below 2p.
        return reduceOnce(z4, z5, z6, z7, top: z8)
    }

    /// Adds a·bᵢ to the five words s₀…s₄ (s₄'s carry out is 0: the product so far fits).
    @inline(__always)
    static func row(_ a: Self, _ bi: UInt64, _ s0: inout UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64, _ s4: inout UInt64) {
        let (g0, k0) = a.w0.multipliedFullWidth(by: bi)
        let (g1, k1) = a.w1.multipliedFullWidth(by: bi)
        let (g2, k2) = a.w2.multipliedFullWidth(by: bi)
        let (g3, k3) = a.w3.multipliedFullWidth(by: bi)
        var rc: UInt64 = 0
        let r1 = adc(k1, g0, &rc), r2 = adc(k2, g1, &rc), r3 = adc(k3, g2, &rc)
        let r4 = g3 &+ rc
        var cc: UInt64 = 0
        s0 = adc(s0, k0, &cc)
        s1 = adc(s1, r1, &cc)
        s2 = adc(s2, r2, &cc)
        s3 = adc(s3, r3, &cc)
        s4 = adc(s4, r4, &cc)
    }

    /// One reduction round for the limb m (cleared): s₁ += m·2³² (two words, into s₁ and s₂), s₃…s₄ += m·p₃; the
    /// carry out of s₄.
    @inline(__always)
    static func reductionRound(_ m: UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64, _ s4: inout UInt64) -> UInt64 {
        // (m·p₃ by shifts, m·2⁶⁴ − m·2³² + m, was slower: 203 K cycles an ECDH against 186 K. Its borrow chain
        // interleaved with the round's and brought back the flags' saves.)
        let (high, low) = m.multipliedFullWidth(by: p3)
        var c: UInt64 = 0
        s1 = adc(s1, m &<< 32, &c)
        s2 = adc(s2, m &>> 32, &c)
        s3 = adc(s3, low, &c)
        s4 = adc(s4, high, &c)
        return c
    }

    /// self·self, by the dedicated square: 2026-12-21, against `self * self`, ECDH −3.8% instructions and −2.0% cycles,
    /// a public key −2.4% of both (CryptoComparison/RESULTS.md). The doubling is x + x by `adds`/`adcs`, one chain of
    /// 1-cycle additions. (Earlier dedicated squares lost: with UInt128 carries, 787 K instructions an ECDH against
    /// 776 K and 239 K cycles against 223 K; in C with clang's carry builtins but doubling by shifts, one serial chain
    /// of `extr`s, 520 K instructions against 537 K but 170 K cycles against 164 K. Each row's reduction round right
    /// after it, coarsely integrated operand scanning with five words of running sum, was slower in C as well: 721 K
    /// instructions an ECDH and 215 K cycles, against 537 K and 164 K.)
    package var squared: Self { @inline(__always) get { Self.square(self) } }

    /// a²R⁻¹ mod p, BoringSSL's dedicated square: the six cross products in three chains, doubled by `adds`/`adcs`
    /// (x + x, not shifts), the diagonal's squares added in one chain, then `reduce`.
    @inline(__always)
    static func square(_ a: Self) -> Self {
        let (h01, l01) = a.w0.multipliedFullWidth(by: a.w1)
        let (h02, l02) = a.w0.multipliedFullWidth(by: a.w2)
        let (h03, l03) = a.w0.multipliedFullWidth(by: a.w3)
        let (h12, l12) = a.w1.multipliedFullWidth(by: a.w2)
        let (h13, l13) = a.w1.multipliedFullWidth(by: a.w3)
        let (h23, l23) = a.w2.multipliedFullWidth(by: a.w3)
        // a₀'s row at offset 1.
        var c: UInt64 = 0
        var z2 = adc(h01, l02, &c), z3 = adc(h02, l03, &c)
        var z4 = h03 &+ c
        // a₁'s row (a₁a₂, a₁a₃) at offset 3, summed, then added.
        c = 0
        let w4 = adc(h12, l13, &c)
        let w5 = h13 &+ c
        c = 0
        z3 = adc(z3, l12, &c)
        z4 = adc(z4, w4, &c)
        var z5 = w5 &+ c
        // a₂a₃ at offset 5.
        c = 0
        z5 = adc(z5, l23, &c)
        var z6 = h23 &+ c
        // Doubled.
        c = 0
        var z1 = adc(l01, l01, &c)
        z2 = adc(z2, z2, &c)
        z3 = adc(z3, z3, &c)
        z4 = adc(z4, z4, &c)
        z5 = adc(z5, z5, &c)
        z6 = adc(z6, z6, &c)
        var z7 = c
        // The squares on the diagonal.
        let (s0h, z0) = a.w0.multipliedFullWidth(by: a.w0)
        let (s1h, s1l) = a.w1.multipliedFullWidth(by: a.w1)
        let (s2h, s2l) = a.w2.multipliedFullWidth(by: a.w2)
        let (s3h, s3l) = a.w3.multipliedFullWidth(by: a.w3)
        c = 0
        z1 = adc(z1, s0h, &c)
        z2 = adc(z2, s1l, &c)
        z3 = adc(z3, s1h, &c)
        z4 = adc(z4, s2l, &c)
        z5 = adc(z5, s2h, &c)
        z6 = adc(z6, s3l, &c)
        z7 = adc(z7, s3h, &c)
        return reduce(z0, z1, z2, z3, z4, z5, z6, z7)
    }

    package var zeroMask: UInt64 { @inline(__always) get { BytesCrypto.zeroMask(w0 | w1 | w2 | w3) } }

    @inline(__always)
    package func equalMask(_ other: Self) -> UInt64 {
        BytesCrypto.zeroMask((w0 ^ other.w0) | (w1 ^ other.w1) | (w2 ^ other.w2) | (w3 ^ other.w3))
    }

    @inline(__always)
    package static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(a.w0 & ~mask | b.w0 & mask, a.w1 & ~mask | b.w1 & mask, a.w2 & ~mask | b.w2 & mask, a.w3 & ~mask | b.w3 & mask)
    }

    /// self^exponent with a fixed 4-bit window, as `Residue.power` (the exponent public).
    package func power(_ exponent: InlineArray<6, UInt64>) -> Self {
        // A literal: `InlineArray(repeating:)` left an out-of-line call to its closure.
        var table: InlineArray<16, Self> = [.one, self, self, self, self, self, self, self, self, self, self, self, self, self, self, self]
        for index in 2..<16 {
            table[index] = table[index &- 1] * self
        }
        var result = Self.one
        var started = false
        for limb in (0..<4).reversed() {
            let word = exponent[limb]
            for shift in stride(from: 60, through: 0, by: -4) {
                if started { result = result.squared.squared.squared.squared }
                let nibble = Int(truncatingIfNeeded: (word &>> UInt64(shift)) & 0xF)
                // The exponent is public: skipping its zero nibbles reveals nothing.
                if nibble != 0 {
                    result = started ? result * table[nibble] : table[nibble]
                    started = true
                }
            }
        }
        return result
    }

    /// self^(p − 2) by an addition chain for p − 2 = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 3: 255 squarings and 12 products,
    /// against the 4-bit window power's 252 and 46 on this exponent (its 14-entry table and a product per nonzero nibble:
    /// 33 of the 64 are nonzero), so 31 products fewer an inversion. xₖ is
    /// self^(2ᵏ − 1); the exponent's bits from the top are 32 ones, 31 zeros and a one, 96 zeros, 64 ones, 30 ones, a
    /// zero and a one. Constant time: the same operations for every input.
    package var inverted: Self {
        let x1 = self
        let x2 = x1.squared(times: 1) * x1
        let x3 = x2.squared(times: 1) * x1
        let x6 = x3.squared(times: 3) * x3
        let x12 = x6.squared(times: 6) * x6
        let x15 = x12.squared(times: 3) * x3
        let x30 = x15.squared(times: 15) * x15
        let x32 = x30.squared(times: 2) * x2
        var result = x32.squared(times: 32) * x1 // 32 ones, 31 zeros, a one
        result = result.squared(times: 128) * x32 // 96 zeros, 32 ones
        result = result.squared(times: 32) * x32 // 32 ones
        result = result.squared(times: 30) * x30 // 30 ones
        return result.squared(times: 2) * x1 // a zero and a one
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

    /// A constant in Montgomery form (the curve's b and generator).
    @inline(__always)
    init(montgomery value: InlineArray<6, UInt64>) {
        self.init(value[0], value[1], value[2], value[3])
    }
}
