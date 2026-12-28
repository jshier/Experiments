internal import Bytes

// Arithmetic for P-521: its field, the integers mod the Mersenne prime p = 2⁵²¹ − 1, and its scalars, the integers mod
// the group's order n (Montgomery form, nine 64-bit limbs).
//
// The field: nine unsaturated limbs of 58 bits (the top one 57), as fiat-crypto's and BoringSSL's 64-bit P-521 code
// hold it. A product is 81 limb products summed by column in 128-bit accumulators, the columns past 2⁵²¹ folded back
// doubled (2⁵²² ≡ 2 mod p) before any carry: no Montgomery reduction, no multiplications by the modulus. A square is
// 45. Sums and differences carry once (a pass of shifts and masks) so that every limb stays below 2⁵⁸ + 2¹¹, which
// keeps the products' columns, 17 products at most, below 2¹²¹.
//
// Constant time: no branch or index depends on a value, but in the inversions named for it. The square root is a fixed addition chain, the
// inversion Bernstein and Yang's (WideSafeGCD.swift).

/// An element of P-521's field: nine limbs of 58 bits (the top one 57), least significant first, each below 2⁵⁸ + 2¹¹
/// (the value isn't necessarily below p until ``canonicalLimbs``).
package struct P521Field: Sendable, BitwiseCopyable {
    package var limbs: InlineArray<9, UInt64>

    @inline(__always)
    init(limbs: InlineArray<9, UInt64>) {
        self.limbs = limbs
    }

    static var mask58: UInt64 { @inline(__always) get { (1 &<< 58) &- 1 } }
    static var mask57: UInt64 { @inline(__always) get { (1 &<< 57) &- 1 } }

    package static var zero: Self { @inline(__always) get { Self(limbs: [0, 0, 0, 0, 0, 0, 0, 0, 0]) } }
    package static var one: Self { @inline(__always) get { Self(limbs: [1, 0, 0, 0, 0, 0, 0, 0, 0]) } }

    /// One carry pass: each limb's bits above 58 (57 for the top one, whose carry wraps to limb 0: 2⁵²¹ ≡ 1) added to
    /// the next. For limbs below 2⁶³ the result's limbs are below 2⁵⁸ but limb 0, below 2⁵⁸ + 2⁶.
    @inline(__always)
    static func carried(_ x: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var r = x
        var c: UInt64 = 0
        for index in 0..<8 {
            let v = r[index] &+ c
            r[index] = v & mask58
            c = v &>> 58
        }
        let top = r[8] &+ c
        r[8] = top & mask57
        r[0] &+= top &>> 57
        return r
    }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var r = a.limbs
        for index in 0..<9 {
            r[index] = a.limbs[index] &+ b.limbs[index]
        }
        return Self(limbs: carried(r))
    }

    /// a + 2p − b, carried: 2p's limbs, 2⁵⁹ − 2 (2⁵⁸ − 2 at the top), are above any of b's.
    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var r = a.limbs
        for index in 0..<8 {
            r[index] = a.limbs[index] &+ ((1 &<< 59) &- 2) &- b.limbs[index]
        }
        r[8] = a.limbs[8] &+ ((1 &<< 58) &- 2) &- b.limbs[8]
        return Self(limbs: carried(r))
    }

    package var doubled: Self { @inline(__always) get { self + self } }
    package var negated: Self { @inline(__always) get { Self.zero - self } }

    /// The columns' carries: column k's bits above 58 into column k + 1, the top's above 57 back into limb 0 (and its
    /// carry into limb 1). Columns may be up to 2¹²⁵: a product's are far below.
    @inline(__always)
    static func carried(columns c: InlineArray<9, UInt128>) -> InlineArray<9, UInt64> {
        var r = InlineArray<9, UInt64>(repeating: 0)
        var carry: UInt128 = 0
        for index in 0..<8 {
            let v = c[index] &+ carry
            r[index] = UInt64(truncatingIfNeeded: v) & mask58
            carry = v &>> 58
        }
        let v = c[8] &+ carry
        r[8] = UInt64(truncatingIfNeeded: v) & mask57
        // Below 2⁶⁸: limb 0 plus it, carried once more into limb 1.
        let wrap = (v &>> 57) &+ UInt128(r[0])
        r[0] = UInt64(truncatingIfNeeded: wrap) & mask58
        r[1] &+= UInt64(truncatingIfNeeded: wrap &>> 58)
        return r
    }

    @inline(__always)
    static func p(_ x: UInt64, _ y: UInt64) -> UInt128 {
        UInt128(x) &* UInt128(y)
    }

    /// a·b: column k is Σ aᵢbⱼ over i + j = k, plus 2·Σ aᵢbⱼ over i + j = k + 9 (the doubled b's limbs).
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self {
        let a0 = a.limbs[0], a1 = a.limbs[1], a2 = a.limbs[2], a3 = a.limbs[3], a4 = a.limbs[4]
        let a5 = a.limbs[5], a6 = a.limbs[6], a7 = a.limbs[7], a8 = a.limbs[8]
        let b0 = b.limbs[0], b1 = b.limbs[1], b2 = b.limbs[2], b3 = b.limbs[3], b4 = b.limbs[4]
        let b5 = b.limbs[5], b6 = b.limbs[6], b7 = b.limbs[7], b8 = b.limbs[8]
        let d1 = b1 &<< 1, d2 = b2 &<< 1, d3 = b3 &<< 1, d4 = b4 &<< 1, d5 = b5 &<< 1, d6 = b6 &<< 1, d7 = b7 &<< 1, d8 = b8 &<< 1
        let c0 = p(a0, b0) &+ p(a1, d8) &+ p(a2, d7) &+ p(a3, d6) &+ p(a4, d5) &+ p(a5, d4) &+ p(a6, d3) &+ p(a7, d2) &+ p(a8, d1)
        let c1 = p(a0, b1) &+ p(a1, b0) &+ p(a2, d8) &+ p(a3, d7) &+ p(a4, d6) &+ p(a5, d5) &+ p(a6, d4) &+ p(a7, d3) &+ p(a8, d2)
        let c2 = p(a0, b2) &+ p(a1, b1) &+ p(a2, b0) &+ p(a3, d8) &+ p(a4, d7) &+ p(a5, d6) &+ p(a6, d5) &+ p(a7, d4) &+ p(a8, d3)
        let c3 = p(a0, b3) &+ p(a1, b2) &+ p(a2, b1) &+ p(a3, b0) &+ p(a4, d8) &+ p(a5, d7) &+ p(a6, d6) &+ p(a7, d5) &+ p(a8, d4)
        let c4 = p(a0, b4) &+ p(a1, b3) &+ p(a2, b2) &+ p(a3, b1) &+ p(a4, b0) &+ p(a5, d8) &+ p(a6, d7) &+ p(a7, d6) &+ p(a8, d5)
        let c5 = p(a0, b5) &+ p(a1, b4) &+ p(a2, b3) &+ p(a3, b2) &+ p(a4, b1) &+ p(a5, b0) &+ p(a6, d8) &+ p(a7, d7) &+ p(a8, d6)
        let c6 = p(a0, b6) &+ p(a1, b5) &+ p(a2, b4) &+ p(a3, b3) &+ p(a4, b2) &+ p(a5, b1) &+ p(a6, b0) &+ p(a7, d8) &+ p(a8, d7)
        let c7 = p(a0, b7) &+ p(a1, b6) &+ p(a2, b5) &+ p(a3, b4) &+ p(a4, b3) &+ p(a5, b2) &+ p(a6, b1) &+ p(a7, b0) &+ p(a8, d8)
        let c8 = p(a0, b8) &+ p(a1, b7) &+ p(a2, b6) &+ p(a3, b5) &+ p(a4, b4) &+ p(a5, b3) &+ p(a6, b2) &+ p(a7, b1) &+ p(a8, b0)
        return Self(limbs: carried(columns: [c0, c1, c2, c3, c4, c5, c6, c7, c8]))
    }

    /// a², 45 products: the cross products once with one factor doubled, the folded ones doubled again.
    package var squared: Self {
        @inline(__always) get {
            let a0 = limbs[0], a1 = limbs[1], a2 = limbs[2], a3 = limbs[3], a4 = limbs[4]
            let a5 = limbs[5], a6 = limbs[6], a7 = limbs[7], a8 = limbs[8]
            let d0 = a0 &<< 1, d1 = a1 &<< 1, d2 = a2 &<< 1, d3 = a3 &<< 1, d4 = a4 &<< 1, d5 = a5 &<< 1, d6 = a6 &<< 1, d7 = a7 &<< 1, d8 = a8 &<< 1
            let c0 = Self.p(a0, a0) &+ Self.p(d1, d8) &+ Self.p(d2, d7) &+ Self.p(d3, d6) &+ Self.p(d4, d5)
            let c1 = Self.p(d0, a1) &+ Self.p(d2, d8) &+ Self.p(d3, d7) &+ Self.p(d4, d6) &+ Self.p(a5, d5)
            let c2 = Self.p(d0, a2) &+ Self.p(a1, a1) &+ Self.p(d3, d8) &+ Self.p(d4, d7) &+ Self.p(d5, d6)
            let c3 = Self.p(d0, a3) &+ Self.p(d1, a2) &+ Self.p(d4, d8) &+ Self.p(d5, d7) &+ Self.p(a6, d6)
            let c4 = Self.p(d0, a4) &+ Self.p(d1, a3) &+ Self.p(a2, a2) &+ Self.p(d5, d8) &+ Self.p(d6, d7)
            let c5 = Self.p(d0, a5) &+ Self.p(d1, a4) &+ Self.p(d2, a3) &+ Self.p(d6, d8) &+ Self.p(a7, d7)
            let c6 = Self.p(d0, a6) &+ Self.p(d1, a5) &+ Self.p(d2, a4) &+ Self.p(a3, a3) &+ Self.p(d7, d8)
            let c7 = Self.p(d0, a7) &+ Self.p(d1, a6) &+ Self.p(d2, a5) &+ Self.p(d3, a4) &+ Self.p(a8, d8)
            let c8 = Self.p(d0, a8) &+ Self.p(d1, a7) &+ Self.p(d2, a6) &+ Self.p(d3, a5) &+ Self.p(a4, a4)
            return Self(limbs: Self.carried(columns: [c0, c1, c2, c3, c4, c5, c6, c7, c8]))
        }
    }

    /// self squared `count` times.
    @inline(__always)
    func squared(times count: Int) -> Self {
        var r = self
        for _ in 0..<count {
            r = r.squared
        }
        return r
    }

    /// self⁻¹ (0 for 0) by Bernstein–Yang's safegcd (WideSafeGCD.swift). Constant time.
    package var inverted: Self { Self(limbs: P521Words.split(WideSafeGCD<9, P521FieldInversion>.invert(words: P521Words.join(canonicalLimbs)))) }

    /// self⁻¹ (0 for 0) by the variable-time safegcd: for public values only.
    package var invertedVariableTime: Self {
        Self(limbs: P521Words.split(WideSafeGCD<9, P521FieldInversion>.invertVariableTime(words: P521Words.join(canonicalLimbs))))
    }

    /// self^(p − 2), Fermat's inverse, by an addition chain: what the tests compare ``inverted`` with.
    package var invertedByFermat: Self {
        // p − 2 = 2⁵²¹ − 3 = (2⁵¹⁹ − 1)·4 + 1; x_k is self^(2ᵏ − 1), and x_(a+b) = x_a^(2ᵇ)·x_b.
        let x1 = self
        let x2 = x1.squared * x1
        let x3 = x2.squared * x1
        let x4 = x2.squared(times: 2) * x2
        let x7 = x4.squared(times: 3) * x3
        let x8 = x4.squared(times: 4) * x4
        let x16 = x8.squared(times: 8) * x8
        let x32 = x16.squared(times: 16) * x16
        let x64 = x32.squared(times: 32) * x32
        let x128 = x64.squared(times: 64) * x64
        let x256 = x128.squared(times: 128) * x128
        let x512 = x256.squared(times: 256) * x256
        let x519 = x512.squared(times: 7) * x7
        return x519.squared(times: 2) * x1
    }

    /// A square root of self if there is one: self^((p + 1)/4) = self^(2⁵¹⁹), as p ≡ 3 mod 4. (The caller checks it.)
    var squareRootCandidate: Self { squared(times: 519) }

    /// The value below p, in its limbs (58 bits, 57 at the top).
    package var canonicalLimbs: InlineArray<9, UInt64> {
        @inline(__always) get {
            // Two passes: every limb proper, the value below 2⁵²¹; then p itself (all ones) becomes 0: v + 1 carries out
            // of bit 521 exactly when v = p.
            let v = Self.carried(Self.carried(limbs))
            var w = v
            var c: UInt64 = 1
            for index in 0..<8 {
                let s = v[index] &+ c
                w[index] = s & Self.mask58
                c = s &>> 58
            }
            let top = v[8] &+ c
            w[8] = top & Self.mask57
            let isP = 0 &- (top &>> 57)
            var r = v
            for index in 0..<9 {
                r[index] = (v[index] & ~isP) | (w[index] & isP)
            }
            return r
        }
    }

    /// All ones if self is 0 mod p, else 0.
    package var zeroMask: UInt64 {
        @inline(__always) get {
            let c = canonicalLimbs
            var bits: UInt64 = 0
            for index in 0..<9 {
                bits |= c[index]
            }
            return BytesCrypto.zeroMask(bits)
        }
    }

    /// All ones if self equals `other` mod p, else 0.
    @inline(__always)
    package func equalMask(_ other: Self) -> UInt64 { (self - other).zeroMask }

    /// `b` where `mask` is all ones, `a` where it is 0.
    @inline(__always)
    package static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        var r = a.limbs
        for index in 0..<9 {
            r[index] = (a.limbs[index] & ~mask) | (b.limbs[index] & mask)
        }
        return Self(limbs: r)
    }

    /// The value's parity.
    package var isOdd: Bool { canonicalLimbs[0] & 1 == 1 }

    /// The value of 66 big-endian bytes, or nil if it's p or more.
    package init?(bigEndian bytes: RawSpan) {
        guard bytes.byteCount == 66 else { return nil }
        let words = P521Words.read(bytes)
        // Below p: under 2⁵²¹ and not all ones.
        guard words[8] <= 0x1FF else { return nil }
        var all: UInt64 = words[8] ^ 0x1FF
        for index in 0..<8 {
            all |= ~words[index]
        }
        guard all != 0 else { return nil }
        self.init(limbs: P521Words.split(words))
    }

    /// The canonical value, big-endian, 66 bytes at `offset`.
    package func write(bigEndianTo output: inout MutableRawSpan, at offset: Int) {
        P521Words.write(P521Words.join(canonicalLimbs), to: &output, at: offset)
    }
}

/// Conversions between 66 big-endian bytes, nine 64-bit words (least significant first, the top one 9 bits), and
/// nine 58-bit limbs.
package enum P521Words {
    @inline(__always)
    static func read(_ bytes: RawSpan) -> InlineArray<9, UInt64> {
        var words = InlineArray<9, UInt64>(repeating: 0)
        for index in 0..<8 {
            words[index] = UInt64(bigEndian: bytes.load(fromByteOffset: 66 &- 8 &* (index &+ 1), as: UInt64.self))
        }
        words[8] = UInt64(bytes.byte(at: 0)) &<< 8 | UInt64(bytes.byte(at: 1))
        return words
    }

    @inline(__always)
    static func write(_ words: InlineArray<9, UInt64>, to output: inout MutableRawSpan, at offset: Int) {
        for index in 0..<8 {
            output.storeBytes(of: words[index].bigEndian, toByteOffset: offset &+ 66 &- 8 &* (index &+ 1), as: UInt64.self)
        }
        output.storeBytes(of: UInt8(truncatingIfNeeded: words[8] &>> 8), toByteOffset: offset, as: UInt8.self)
        output.storeBytes(of: UInt8(truncatingIfNeeded: words[8]), toByteOffset: offset &+ 1, as: UInt8.self)
    }

    /// 58-bit limbs of a value below 2⁵²² in words.
    @inline(__always)
    static func split(_ w: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var r = InlineArray<9, UInt64>(repeating: 0)
        for index in 0..<9 {
            let bit = 58 &* index
            let word = bit &>> 6, shift = bit & 63
            var v = w[word] &>> UInt64(shift)
            if shift > 6, word &+ 1 < 9 { v |= w[word &+ 1] &<< UInt64(64 &- shift) }
            r[index] = v & P521Field.mask58
        }
        return r
    }

    /// Words of proper 58-bit limbs.
    @inline(__always)
    static func join(_ l: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var w = InlineArray<9, UInt64>(repeating: 0)
        for index in 0..<9 {
            let bit = 58 &* index
            let word = bit &>> 6, shift = bit & 63
            w[word] |= l[index] &<< UInt64(shift)
            if shift > 6, word &+ 1 < 9 { w[word &+ 1] |= l[index] &>> UInt64(64 &- shift) }
        }
        return w
    }
}

// MARK: - Scalars

/// An integer mod P-521's order n, in Montgomery form (aR mod n, R = 2⁵⁷⁶), nine 64-bit limbs, always below n.
/// Constant time but for ``invertedVariableTime``.
package struct P521Scalar: Sendable {
    var words: InlineArray<9, UInt64>

    static var modulus: InlineArray<9, UInt64> {
        @inline(__always) get {
            [0xBB6F_B71E_9138_6409, 0x3BB5_C9B8_899C_47AE, 0x7FCC_0148_F709_A5D0, 0x5186_8783_BF2F_966B, 0xFFFF_FFFF_FFFF_FFFA,
             0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_0000_01FF]
        }
    }

    /// −n⁻¹ mod 2⁶⁴.
    static var negativeInverse: UInt64 { @inline(__always) get { 0x1D2F_5CCD_79A9_95C7 } }

    /// R² mod n.
    static var rSquared: InlineArray<9, UInt64> {
        @inline(__always) get {
            [0x137C_D04D_CF15_DD04, 0xF707_BADC_E554_7EA3, 0x12A7_8D38_7945_73FF, 0xD372_1EF5_57F7_5E06, 0xDD6E_23D8_2E49_C7DB,
             0xCFF3_D142_B775_6E3E, 0x5BCC_6D61_A8E5_67BC, 0x2D8E_03D1_492D_0D45, 0x0000_0000_0000_003D]
        }
    }

    @inline(__always)
    init(montgomeryWords words: InlineArray<9, UInt64>) {
        self.words = words
    }

    package static var zero: Self { Self(montgomeryWords: .init(repeating: 0)) }

    /// t + top·2⁵⁷⁶ − n if that isn't negative, else t, for t + top·2⁵⁷⁶ < 2n.
    @inline(__always)
    static func subtractModulusIfAbove(_ t: InlineArray<9, UInt64>, top: UInt64) -> InlineArray<9, UInt64> {
        var difference = t
        var borrow: UInt64 = 0
        for index in 0..<9 {
            (difference[index], borrow) = subtractWithBorrow(t[index], modulus[index], borrow)
        }
        let keep = 0 &- (borrow & ~top & 1)
        var result = t
        for index in 0..<9 {
            result[index] = (t[index] & keep) | (difference[index] & ~keep)
        }
        return result
    }

    /// abR⁻¹ mod n by CIOS, a row of a·bᵢ and a reduction row a limb.
    @inline(__always)
    static func montgomeryProduct(_ a: InlineArray<9, UInt64>, _ b: InlineArray<9, UInt64>) -> InlineArray<9, UInt64> {
        var t = InlineArray<9, UInt64>(repeating: 0)
        var top: UInt64 = 0
        for row in 0..<9 {
            var carry: UInt64 = 0
            let bi = b[row]
            for column in 0..<9 {
                (carry, t[column]) = multiplyAdd(a[column], bi, t[column], carry)
            }
            let (sum, over) = addWithCarry(top, carry, 0)
            let m = t[0] &* negativeInverse
            var (high, _) = multiplyAdd(m, modulus[0], t[0], 0)
            for column in 1..<9 {
                (high, t[column &- 1]) = multiplyAdd(m, modulus[column], t[column], high)
            }
            let c: UInt64
            (t[8], c) = addWithCarry(sum, high, 0)
            top = over &+ c
        }
        return subtractModulusIfAbove(t, top: top)
    }

    @inline(__always)
    package static func *(a: Self, b: Self) -> Self { Self(montgomeryWords: montgomeryProduct(a.words, b.words)) }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self {
        var sum = a.words
        var carry: UInt64 = 0
        for index in 0..<9 {
            (sum[index], carry) = addWithCarry(a.words[index], b.words[index], carry)
        }
        return Self(montgomeryWords: subtractModulusIfAbove(sum, top: carry))
    }

    @inline(__always)
    package static func -(a: Self, b: Self) -> Self {
        var difference = a.words
        var borrow: UInt64 = 0
        for index in 0..<9 {
            (difference[index], borrow) = subtractWithBorrow(a.words[index], b.words[index], borrow)
        }
        let mask = 0 &- borrow
        var carry: UInt64 = 0
        for index in 0..<9 {
            (difference[index], carry) = addWithCarry(difference[index], modulus[index] & mask, carry)
        }
        return Self(montgomeryWords: difference)
    }

    /// The value of words below n (else nil), into Montgomery form. The range check keeps only the final borrow
    /// (`borrowOut`), for secret candidates (nonces, private keys).
    package init?(canonicalWords value: InlineArray<9, UInt64>) {
        var borrow: UInt64 = 0
        for index in 0..<9 {
            borrow = borrowOut(value[index], Self.modulus[index], borrow)
        }
        guard borrow == 1 else { return nil }
        words = Self.montgomeryProduct(value, Self.rSquared)
    }

    /// The value of words below 2n (a field element's, as p < 2n), reduced mod n.
    init(reducing value: InlineArray<9, UInt64>) {
        words = Self.montgomeryProduct(Self.subtractModulusIfAbove(value, top: 0), Self.rSquared)
    }

    /// The value of 66 big-endian bytes, or nil if it's n or more.
    package init?(bigEndian bytes: RawSpan) {
        guard bytes.byteCount == 66 else { return nil }
        self.init(canonicalWords: P521Words.read(bytes))
    }

    /// The value out of Montgomery form.
    package var canonicalWords: InlineArray<9, UInt64> {
        var one = InlineArray<9, UInt64>(repeating: 0)
        one[0] = 1
        return Self.montgomeryProduct(words, one)
    }

    package var zeroMask: UInt64 {
        var bits: UInt64 = 0
        for index in 0..<9 {
            bits |= words[index]
        }
        return BytesCrypto.zeroMask(bits)
    }

    package func equalMask(_ other: Self) -> UInt64 {
        var bits: UInt64 = 0
        for index in 0..<9 {
            bits |= words[index] ^ other.words[index]
        }
        return BytesCrypto.zeroMask(bits)
    }

    package func write(bigEndianTo output: inout MutableRawSpan, at offset: Int) {
        P521Words.write(canonicalWords, to: &output, at: offset)
    }

    /// R³ mod n: turns (aR)⁻¹ into a⁻¹R with one product.
    static var rCubed: Self {
        @inline(__always) get {
            Self(montgomeryWords: [0xD35F_2816_760F_23E2, 0x2767_143C_8C31_84C1, 0xB268_AD5B_AC58_D935, 0x3F3D_EB96_0993_0765, 0x6D4A_F6CB_8E6B_92EA,
                                   0xDF0F_66F9_66E9_17A0, 0xC99C_43FC_5F73_21CE, 0xDB25_B111_7A18_14FD, 0x0000_0000_0000_0097])
        }
    }

    /// self⁻¹ (0 for 0) by safegcd of the Montgomery words, then one product by R³. Constant time.
    package var inverted: Self { Self(montgomeryWords: WideSafeGCD<9, P521OrderInversion>.invert(words: words)) * .rCubed }

    /// self⁻¹ (0 for 0) by the variable-time safegcd: for public values only (verification's s).
    package var invertedVariableTime: Self { Self(montgomeryWords: WideSafeGCD<9, P521OrderInversion>.invertVariableTime(words: words)) * .rCubed }

    /// self^(n − 2), Fermat's inverse, by a fixed 4-bit window, branching only on the public exponent's nibbles: what the tests compare
    /// ``inverted`` with.
    package var invertedByFermat: Self {
        var exponent = Self.modulus
        exponent[0] &-= 2
        var table = InlineArray<16, Self>(repeating: self)
        var one = InlineArray<9, UInt64>(repeating: 0)
        one[0] = 1
        table[0] = Self(montgomeryWords: Self.montgomeryProduct(one, Self.rSquared))
        for index in 2..<16 {
            table[index] = table[index &- 1] * self
        }
        var result = table[0]
        var started = false
        for limb in (0..<9).reversed() {
            let word = exponent[limb]
            for shift in stride(from: 60, through: 0, by: -4) {
                if started { result = Self(montgomeryWords: Self.montgomeryProduct(result.words, result.words)) }
                if started { result = Self(montgomeryWords: Self.montgomeryProduct(result.words, result.words)) }
                if started { result = Self(montgomeryWords: Self.montgomeryProduct(result.words, result.words)) }
                if started { result = Self(montgomeryWords: Self.montgomeryProduct(result.words, result.words)) }
                let nibble = Int(truncatingIfNeeded: (word &>> UInt64(shift)) & 0xF)
                if nibble != 0 {
                    result = started ? result * table[nibble] : table[nibble]
                    started = true
                }
            }
        }
        return result
    }
}
