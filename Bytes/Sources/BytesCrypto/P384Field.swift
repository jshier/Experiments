internal import Bytes

// P-384's field in its own type, as P-256's (P256Field.swift): six limbs as stored properties, and a reduction written for the
// prime's shape, p = 2³⁸⁴ − c with c = 2¹²⁸ + 2⁹⁶ − 2³² + 1. The 768-bit product comes first (`WideProduct`); its high half
// times c, which is shifts by 32 bits and additions, folds into the low half, and what then passes 2³⁸⁴ (a little over 128
// bits) once more (`reduce`).
//
// So the elements are the values themselves, not Montgomery's form, which the generic `Residue` and P-256's field have.
// Montgomery's reduction needs no multiplication here either (−p⁻¹ is 2³² + 1 mod 2⁶⁴), but its six rounds each wait for the
// one before: about 36 cycles in a row, and 102 instructions to this one's 60 (2026-12-28, Benchmarks/RESULTS-ecc.md). The folds' chains
// run a word behind one another. Nothing is converted on the way in or out, and an inverse needs no product after it.
//
// The carries are `Builtin`'s overflow intrinsics, as in `P256Field`.

/// An element of P-384's field, always fully reduced (below p).
package struct P384Field: ModularArithmetic {
    var w0, w1, w2, w3, w4, w5: UInt64

    @inline(__always)
    init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64, _ w4: UInt64, _ w5: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
        self.w4 = w4
        self.w5 = w5
    }

    /// p's limbs; the other three are all ones.
    @inline(__always) static var p0: UInt64 { 0x0000_0000_FFFF_FFFF }
    @inline(__always) static var p1: UInt64 { 0xFFFF_FFFF_0000_0000 }
    @inline(__always) static var p2: UInt64 { 0xFFFF_FFFF_FFFF_FFFE }
    @inline(__always) static var ones: UInt64 { 0xFFFF_FFFF_FFFF_FFFF }

    package static var byteCount: Int { 48 }
    package static var limbCount: Int { 6 }
    package static var zero: Self { @inline(__always) get { Self(0, 0, 0, 0, 0, 0) } }
    package static var one: Self { @inline(__always) get { Self(1, 0, 0, 0, 0, 0) } }

    /// t − p if that isn't negative, else t, for t (with its seventh word `top`) below 2p: constant-time.
    @inline(__always)
    static func reduceOnce(
        _ t0: UInt64, _ t1: UInt64, _ t2: UInt64, _ t3: UInt64, _ t4: UInt64, _ t5: UInt64, top: UInt64
    ) -> Self {
        var borrow: UInt64 = 0
        let d0 = P256Field.sbb(t0, p0, &borrow), d1 = P256Field.sbb(t1, p1, &borrow), d2 = P256Field.sbb(t2, p2, &borrow)
        let d3 = P256Field.sbb(t3, ones, &borrow), d4 = P256Field.sbb(t4, ones, &borrow), d5 = P256Field.sbb(t5, ones, &borrow)
        _ = P256Field.sbb(top, 0, &borrow)
        // All ones where the subtraction went negative: keep t.
        let keep = 0 &- borrow
        return Self(t0 & keep | d0 & ~keep, t1 & keep | d1 & ~keep, t2 & keep | d2 & ~keep,
                    t3 & keep | d3 & ~keep, t4 & keep | d4 & ~keep, t5 & keep | d5 & ~keep)
    }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var carry: UInt64 = 0
        let s0 = P256Field.adc(a.w0, b.w0, &carry), s1 = P256Field.adc(a.w1, b.w1, &carry), s2 = P256Field.adc(a.w2, b.w2, &carry)
        let s3 = P256Field.adc(a.w3, b.w3, &carry), s4 = P256Field.adc(a.w4, b.w4, &carry), s5 = P256Field.adc(a.w5, b.w5, &carry)
        return reduceOnce(s0, s1, s2, s3, s4, s5, top: carry)
    }

    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var borrow: UInt64 = 0
        let d0 = P256Field.sbb(a.w0, b.w0, &borrow), d1 = P256Field.sbb(a.w1, b.w1, &borrow), d2 = P256Field.sbb(a.w2, b.w2, &borrow)
        let d3 = P256Field.sbb(a.w3, b.w3, &borrow), d4 = P256Field.sbb(a.w4, b.w4, &borrow), d5 = P256Field.sbb(a.w5, b.w5, &borrow)
        // p back where the difference went negative.
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        let r0 = P256Field.adc(d0, p0 & mask, &carry), r1 = P256Field.adc(d1, p1 & mask, &carry), r2 = P256Field.adc(d2, p2 & mask, &carry)
        let r3 = P256Field.adc(d3, mask, &carry), r4 = P256Field.adc(d4, mask, &carry), r5 = P256Field.adc(d5, mask, &carry)
        return Self(r0, r1, r2, r3, r4, r5)
    }

    package var doubled: Self { @inline(__always) get { self + self } }
    package var negated: Self { @inline(__always) get { Self.zero - self } }

    /// self / 2: p added where self is odd, then shifted right with the carry as bit 383; constant-time.
    var halved: Self {
        @inline(__always) get {
            let mask = 0 &- (w0 & 1)
            var carry: UInt64 = 0
            let s0 = P256Field.adc(w0, Self.p0 & mask, &carry), s1 = P256Field.adc(w1, Self.p1 & mask, &carry)
            let s2 = P256Field.adc(w2, Self.p2 & mask, &carry), s3 = P256Field.adc(w3, mask, &carry)
            let s4 = P256Field.adc(w4, mask, &carry), s5 = P256Field.adc(w5, mask, &carry)
            return Self(s0 &>> 1 | s1 &<< 63, s1 &>> 1 | s2 &<< 63, s2 &>> 1 | s3 &<< 63,
                        s3 &>> 1 | s4 &<< 63, s4 &>> 1 | s5 &<< 63, s5 &>> 1 | carry &<< 63)
        }
    }

    /// ab mod p: the 768-bit product, then its reduction; constant time.
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self {
        reduce(WideProduct.multiply(a.w0, a.w1, a.w2, a.w3, a.w4, a.w5, b.w0, b.w1, b.w2, b.w3, b.w4, b.w5))
    }

    /// a² mod p, by the dedicated square: 21 products for 36.
    package var squared: Self { @inline(__always) get { Self.reduce(WideProduct.square(w0, w1, w2, w3, w4, w5)) } }

    /// z mod p, for any z of 768 bits: with z = L + H·2³⁸⁴, z ≡ L + H·c, below 2⁵¹² + 2⁴⁸⁰ + 2³⁸⁵; the same again with what that has
    /// above 2³⁸⁴, Q, below 2¹²⁸ + 2⁹⁷, leaves less than 2³⁸⁴ + 2²⁵⁷, which is below 2p.
    ///
    /// H·c = H + H·2¹²⁸ + Y·2⁶⁴ − Y for Y = H·2³². Y·2⁶⁴ − Y isn't negative and comes first, so that no borrow has to go up
    /// through words of zero: LLVM takes such a borrow out of the flags and puts it back at each word.
    @inline(__always)
    static func reduce(_ z: WideProduct.TwelveLimbs) -> Self {
        // e = Y·2⁶⁴ − Y, eight words.
        let y0 = z.6 &<< 32, y1 = z.7 &<< 32 | z.6 &>> 32, y2 = z.8 &<< 32 | z.7 &>> 32, y3 = z.9 &<< 32 | z.8 &>> 32
        let y4 = z.10 &<< 32 | z.9 &>> 32, y5 = z.11 &<< 32 | z.10 &>> 32, y6 = z.11 &>> 32
        var b: UInt64 = 0
        let e0 = P256Field.sbb(0, y0, &b), e1 = P256Field.sbb(y0, y1, &b)
        var e2 = P256Field.sbb(y1, y2, &b), e3 = P256Field.sbb(y2, y3, &b), e4 = P256Field.sbb(y3, y4, &b)
        var e5 = P256Field.sbb(y4, y5, &b), e6 = P256Field.sbb(y5, y6, &b), e7 = y6 &- b
        // + H·2¹²⁸, with a ninth word.
        var c: UInt64 = 0
        e2 = P256Field.adc(e2, z.6, &c)
        e3 = P256Field.adc(e3, z.7, &c)
        e4 = P256Field.adc(e4, z.8, &c)
        e5 = P256Field.adc(e5, z.9, &c)
        e6 = P256Field.adc(e6, z.10, &c)
        e7 = P256Field.adc(e7, z.11, &c)
        let e8 = c
        // L + H.
        c = 0
        let u0 = P256Field.adc(z.0, z.6, &c), u1 = P256Field.adc(z.1, z.7, &c), u2 = P256Field.adc(z.2, z.8, &c)
        let u3 = P256Field.adc(z.3, z.9, &c), u4 = P256Field.adc(z.4, z.10, &c), u5 = P256Field.adc(z.5, z.11, &c)
        let u6 = c
        // s = L + H·c: six words, and Q = q₂q₁q₀ above them (q₂ is 0 or 1).
        c = 0
        let s0 = P256Field.adc(u0, e0, &c), s1 = P256Field.adc(u1, e1, &c), s2 = P256Field.adc(u2, e2, &c)
        let s3 = P256Field.adc(u3, e3, &c), s4 = P256Field.adc(u4, e4, &c), s5 = P256Field.adc(u5, e5, &c)
        let q0 = P256Field.adc(e6, u6, &c), q1 = P256Field.adc(e7, 0, &c), q2 = e8 &+ c

        // k = Q·c, five words, in the same way: X = Q·2³², f = X·2⁶⁴ − X, g = Q + Q·2¹²⁸ from its third word on.
        let x0 = q0 &<< 32, x1 = q1 &<< 32 | q0 &>> 32, x2 = q2 &<< 32 | q1 &>> 32
        b = 0
        let f0 = P256Field.sbb(0, x0, &b), f1 = P256Field.sbb(x0, x1, &b), f2 = P256Field.sbb(x1, x2, &b), f3 = x2 &- b
        c = 0
        let g2 = P256Field.adc(q0, q2, &c), g3 = P256Field.adc(q1, 0, &c), g4 = q2 &+ c
        c = 0
        let k0 = P256Field.adc(f0, q0, &c), k1 = P256Field.adc(f1, q1, &c), k2 = P256Field.adc(f2, g2, &c)
        let k3 = P256Field.adc(f3, g3, &c), k4 = g4 &+ c
        c = 0
        let r0 = P256Field.adc(s0, k0, &c), r1 = P256Field.adc(s1, k1, &c), r2 = P256Field.adc(s2, k2, &c)
        let r3 = P256Field.adc(s3, k3, &c), r4 = P256Field.adc(s4, k4, &c), r5 = P256Field.adc(s5, 0, &c)
        return reduceOnce(r0, r1, r2, r3, r4, r5, top: c)
    }

    /// ``reduce(_:)`` for the tests: any twelve words, least significant first.
    package static func reducing(_ words: InlineArray<12, UInt64>) -> Self {
        reduce((words[0], words[1], words[2], words[3], words[4], words[5],
                words[6], words[7], words[8], words[9], words[10], words[11]))
    }

    package var zeroMask: UInt64 { @inline(__always) get { BytesCrypto.zeroMask(w0 | w1 | w2 | w3 | w4 | w5) } }

    @inline(__always)
    package func equalMask(_ other: Self) -> UInt64 {
        BytesCrypto.zeroMask((w0 ^ other.w0) | (w1 ^ other.w1) | (w2 ^ other.w2) | (w3 ^ other.w3) | (w4 ^ other.w4) | (w5 ^ other.w5))
    }

    @inline(__always)
    package static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(a.w0 & ~mask | b.w0 & mask, a.w1 & ~mask | b.w1 & mask, a.w2 & ~mask | b.w2 & mask,
             a.w3 & ~mask | b.w3 & mask, a.w4 & ~mask | b.w4 & mask, a.w5 & ~mask | b.w5 & mask)
    }

    /// self^exponent with a fixed 4-bit window, as `Residue.power` (the exponent public): square roots.
    package func power(_ exponent: InlineArray<6, UInt64>) -> Self {
        // A literal: `InlineArray(repeating:)` left an out-of-line call to its closure.
        var table: InlineArray<16, Self> = [.one, self, self, self, self, self, self, self, self, self, self, self, self, self, self, self]
        for index in 2..<16 {
            table[index] = table[index &- 1] * self
        }
        var result = Self.one
        var started = false
        for limb in (0..<6).reversed() {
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

    /// self⁻¹ (0 for 0) by Bernstein–Yang's safegcd (WideSafeGCD.swift). Constant time.
    package var inverted: Self {
        let inverse = WideSafeGCD<7, P384FieldInversion>.invert(words: [w0, w1, w2, w3, w4, w5, 0, 0, 0])
        return Self(inverse[0], inverse[1], inverse[2], inverse[3], inverse[4], inverse[5])
    }

    /// self⁻¹ (0 for 0) by the variable-time safegcd: for public values only.
    package var invertedVariableTime: Self {
        let inverse = WideSafeGCD<7, P384FieldInversion>.invertVariableTime(words: [w0, w1, w2, w3, w4, w5, 0, 0, 0])
        return Self(inverse[0], inverse[1], inverse[2], inverse[3], inverse[4], inverse[5])
    }

    @inline(__always)
    private static func words(bigEndian bytes: RawSpan) -> InlineArray<6, UInt64> {
        [UInt64(bigEndian: bytes.load(fromByteOffset: 40, as: UInt64.self)), UInt64(bigEndian: bytes.load(fromByteOffset: 32, as: UInt64.self)),
         UInt64(bigEndian: bytes.load(fromByteOffset: 24, as: UInt64.self)), UInt64(bigEndian: bytes.load(fromByteOffset: 16, as: UInt64.self)),
         UInt64(bigEndian: bytes.load(fromByteOffset: 8, as: UInt64.self)), UInt64(bigEndian: bytes.load(fromByteOffset: 0, as: UInt64.self))]
    }

    package init?(bigEndian bytes: RawSpan) {
        guard bytes.byteCount == 48 else { return nil }
        self.init(canonicalWords: Self.words(bigEndian: bytes))
    }

    package init(reducingBigEndian bytes: RawSpan) {
        precondition(bytes.byteCount == 48, "An element is 48 bytes")
        let words = Self.words(bigEndian: bytes)
        // Below 2³⁸⁴, and so below 2p.
        self = Self.reduceOnce(words[0], words[1], words[2], words[3], words[4], words[5], top: 0)
    }

    package func write(bigEndianTo output: inout MutableRawSpan, at offset: Int) {
        let words = canonicalWords
        for index in 0..<6 {
            output.storeBytes(of: words[index].bigEndian, toByteOffset: offset &+ (5 &- index) &* 8, as: UInt64.self)
        }
    }

    package init?(canonicalWords words: InlineArray<6, UInt64>) {
        // (Only the last borrow is looked at: `borrowOut`.)
        var borrow = borrowOut(words[0], Self.p0, 0)
        borrow = borrowOut(words[1], Self.p1, borrow)
        borrow = borrowOut(words[2], Self.p2, borrow)
        borrow = borrowOut(words[3], Self.ones, borrow)
        borrow = borrowOut(words[4], Self.ones, borrow)
        borrow = borrowOut(words[5], Self.ones, borrow)
        guard borrow == 1 else { return nil }
        self.init(words: words)
    }

    package var canonicalWords: InlineArray<6, UInt64> { [w0, w1, w2, w3, w4, w5] }
    package var isOdd: Bool { w0 & 1 == 1 }

    @unsafe @inline(__always)
    package init(storedLimbs limbs: UnsafePointer<UInt64>) {
        // Unsafe: the caller's six limbs at `limbs`, as the protocol requires.
        self.init(unsafe limbs[0], unsafe limbs[1], unsafe limbs[2], unsafe limbs[3], unsafe limbs[4], unsafe limbs[5])
    }

    package func appendStoredLimbs(to limbs: inout [UInt64]) {
        limbs.append(w0)
        limbs.append(w1)
        limbs.append(w2)
        limbs.append(w3)
        limbs.append(w4)
        limbs.append(w5)
    }

    /// Words below p (the curve's b and generator).
    @inline(__always)
    init(words value: InlineArray<6, UInt64>) {
        self.init(value[0], value[1], value[2], value[3], value[4], value[5])
    }
}

extension P384Field: CurveField {}
