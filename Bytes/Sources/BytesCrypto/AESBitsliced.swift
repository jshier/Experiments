// AES in constant time without hardware instructions or tables: four blocks bitsliced across eight 64-bit words
// (BearSSL's `aes_ct64`, after Käsper and Schwabe), the S-box as Boyar and Peralta's circuit ("A new combinational
// logic minimization technique with applications to cryptology", 2009): 115 two-input gates as written here (32 AND,
// 79 XOR, 4 XNOR). The portable builds' cipher: the field-inversion S-box on 16 lanes it replaces took 85 ms a megabyte
// in counter mode; this takes 4.3, against BoringSSL's portable C (the same technique) at 5.7
// (CryptoComparison/RESULTS.md, phase 9).
//
// Plane q_i holds bit i of every byte of the four blocks, after `ortho` transposes them (`interleaveIn` first spreads
// each block's 32-bit words so the transpose lands every byte where ShiftRows and MixColumns expect it). The planes are
// a struct's eight fields, so they stay in registers: as an `InlineArray` they were copied with `memcpy` every round
// (33 calls a batch), and the round keys are read through a pointer for the same reason.

internal import Bytes

package extension AES {
    /// Four blocks through the bitsliced cipher, its round keys made for the call: for tests (the portable builds keep
    /// the bitsliced keys in the cipher).
    func encryptBitsliced(_ blocks: inout InlineArray<4, SIMD16<UInt8>>) {
        let keys = AESBitsliced.roundKeys(roundKeys, rounds: rounds)
        // Unsafe: the keys' storage, read inside the closure only; the cipher reads words 0 to 8·rounds + 7, at most
        // 119 for 14 rounds, of the 120 `roundKeys` makes.
        keys.span.withUnsafeBufferPointer { pointer in
            unsafe AESBitsliced.encrypt(&blocks, keys: pointer.baseAddress!, rounds: rounds)
        }
    }
}

/// The eight bit planes of four blocks.
struct BitPlanes {
    var q0: UInt64 = 0, q1: UInt64 = 0, q2: UInt64 = 0, q3: UInt64 = 0
    var q4: UInt64 = 0, q5: UInt64 = 0, q6: UInt64 = 0, q7: UInt64 = 0
}

/// The bitsliced cipher's steps and round keys.
package enum AESBitsliced {
    /// The S-box on all 64 bytes of the bitsliced state (four blocks) at once.
    @inline(__always)
    static func substitute(_ q: inout BitPlanes) {
        // Inputs x0…x7 are bits 7…0 (Boyar and Peralta number them high first).
        let x0 = q.q7, x1 = q.q6, x2 = q.q5, x3 = q.q4, x4 = q.q3, x5 = q.q2, x6 = q.q1, x7 = q.q0
        // Top linear transformation.
        let y14 = x3 ^ x5, y13 = x0 ^ x6, y9 = x0 ^ x3, y8 = x0 ^ x5
        let t0 = x1 ^ x2
        let y1 = t0 ^ x7, y4 = y1 ^ x3
        let y12 = y13 ^ y14
        let y2 = y1 ^ x0, y5 = y1 ^ x6
        let y3 = y5 ^ y8
        let t1 = x4 ^ y12
        let y15 = t1 ^ x5, y20 = t1 ^ x1
        let y6 = y15 ^ x7, y10 = y15 ^ t0
        let y11 = y20 ^ y9
        let y7 = x7 ^ y11
        let y17 = y10 ^ y11, y19 = y10 ^ y8
        let y16 = t0 ^ y11
        let y21 = y13 ^ y16, y18 = x0 ^ y16
        // Nonlinear section.
        let t2 = y12 & y15, t3 = y3 & y6
        let t4 = t3 ^ t2
        let t5 = y4 & x7
        let t6 = t5 ^ t2
        let t7 = y13 & y16, t8 = y5 & y1
        let t9 = t8 ^ t7
        let t10 = y2 & y7
        let t11 = t10 ^ t7
        let t12 = y9 & y11, t13 = y14 & y17
        let t14 = t13 ^ t12
        let t15 = y8 & y10
        let t16 = t15 ^ t12
        let t17 = t4 ^ t14, t18 = t6 ^ t16, t19 = t9 ^ t14, t20 = t11 ^ t16
        let t21 = t17 ^ y20, t22 = t18 ^ y19, t23 = t19 ^ y21, t24 = t20 ^ y18
        let t25 = t21 ^ t22
        let t26 = t21 & t23
        let t27 = t24 ^ t26
        let t28 = t25 & t27
        let t29 = t28 ^ t22
        let t30 = t23 ^ t24
        let t31 = t22 ^ t26
        let t32 = t31 & t30
        let t33 = t32 ^ t24
        let t34 = t23 ^ t33, t35 = t27 ^ t33
        let t36 = t24 & t35
        let t37 = t36 ^ t34, t38 = t27 ^ t36
        let t39 = t29 & t38
        let t40 = t25 ^ t39
        let t41 = t40 ^ t37, t42 = t29 ^ t33, t43 = t29 ^ t40, t44 = t33 ^ t37
        let t45 = t42 ^ t41
        let z0 = t44 & y15, z1 = t37 & y6, z2 = t33 & x7, z3 = t43 & y16, z4 = t40 & y1, z5 = t29 & y7
        let z6 = t42 & y11, z7 = t45 & y17, z8 = t41 & y10, z9 = t44 & y12, z10 = t37 & y3, z11 = t33 & y4
        let z12 = t43 & y13, z13 = t40 & y5, z14 = t29 & y2, z15 = t42 & y9, z16 = t45 & y14, z17 = t41 & y8
        // Bottom linear transformation.
        let t46 = z15 ^ z16, t47 = z10 ^ z11, t48 = z5 ^ z13, t49 = z9 ^ z10, t50 = z2 ^ z12, t51 = z2 ^ z5
        let t52 = z7 ^ z8, t53 = z0 ^ z3, t54 = z6 ^ z7, t55 = z16 ^ z17
        let t56 = z12 ^ t48, t57 = t50 ^ t53, t58 = z4 ^ t46, t59 = z3 ^ t54
        let t60 = t46 ^ t57, t61 = z14 ^ t57, t62 = t52 ^ t58, t63 = t49 ^ t58, t64 = z4 ^ t59
        let t65 = t61 ^ t62, t66 = z1 ^ t63
        let s0 = t59 ^ t63, s6 = t56 ^ ~t62, s7 = t48 ^ ~t60
        let t67 = t64 ^ t65
        let s3 = t53 ^ t66, s4 = t51 ^ t66, s5 = t47 ^ t65
        let s1 = t64 ^ ~s3, s2 = t55 ^ ~t67
        q = BitPlanes(q0: s7, q1: s6, q2: s5, q3: s4, q4: s3, q5: s2, q6: s1, q7: s0)
    }

    /// Exchanges the bits of `a` outside `low` with those of `b` inside it, `shift` apart: one step of the transpose.
    @inline(__always)
    static func swapBits(_ a: inout UInt64, _ b: inout UInt64, _ low: UInt64, _ shift: UInt64) {
        let x = a, y = b, high = ~low
        a = x & low | (y & low) &<< shift
        b = (x & high) &>> shift | y & high
    }

    /// The transpose between four blocks' bytes and their bit planes (its own inverse).
    @inline(__always)
    static func ortho(_ q: inout BitPlanes) {
        let m1: UInt64 = 0x5555_5555_5555_5555, m2: UInt64 = 0x3333_3333_3333_3333, m4: UInt64 = 0x0F0F_0F0F_0F0F_0F0F
        swapBits(&q.q0, &q.q1, m1, 1); swapBits(&q.q2, &q.q3, m1, 1); swapBits(&q.q4, &q.q5, m1, 1); swapBits(&q.q6, &q.q7, m1, 1)
        swapBits(&q.q0, &q.q2, m2, 2); swapBits(&q.q1, &q.q3, m2, 2); swapBits(&q.q4, &q.q6, m2, 2); swapBits(&q.q5, &q.q7, m2, 2)
        swapBits(&q.q0, &q.q4, m4, 4); swapBits(&q.q1, &q.q5, m4, 4); swapBits(&q.q2, &q.q6, m4, 4); swapBits(&q.q3, &q.q7, m4, 4)
    }

    /// One block's four little-endian words spread into two state words (`ortho` then transposes them).
    @inline(__always)
    static func interleaveIn(_ w: SIMD4<UInt32>) -> (UInt64, UInt64) {
        @inline(__always) func spread(_ word: UInt32) -> UInt64 {
            var x = UInt64(word)
            x = (x | x &<< 16) & 0x0000_FFFF_0000_FFFF
            return (x | x &<< 8) & 0x00FF_00FF_00FF_00FF
        }
        let x0 = spread(w[0]), x1 = spread(w[1]), x2 = spread(w[2]), x3 = spread(w[3])
        return (x0 | x2 &<< 8, x1 | x3 &<< 8)
    }

    /// The inverse of `interleaveIn`.
    @inline(__always)
    static func interleaveOut(_ q0: UInt64, _ q1: UInt64) -> SIMD4<UInt32> {
        @inline(__always) func gather(_ x: UInt64) -> UInt32 {
            let x = (x | x &>> 8) & 0x0000_FFFF_0000_FFFF
            return UInt32(truncatingIfNeeded: x) | UInt32(truncatingIfNeeded: x &>> 16)
        }
        let x0 = q0 & 0x00FF_00FF_00FF_00FF, x1 = q1 & 0x00FF_00FF_00FF_00FF
        let x2 = (q0 &>> 8) & 0x00FF_00FF_00FF_00FF, x3 = (q1 &>> 8) & 0x00FF_00FF_00FF_00FF
        return SIMD4(gather(x0), gather(x1), gather(x2), gather(x3))
    }

    /// ShiftRows on one plane.
    @inline(__always)
    static func shiftRows(_ x: UInt64) -> UInt64 {
        x & 0x0000_0000_0000_FFFF
            | (x & 0x0000_0000_FFF0_0000) &>> 4 | (x & 0x0000_0000_000F_0000) &<< 12
            | (x & 0x0000_FF00_0000_0000) &>> 8 | (x & 0x0000_00FF_0000_0000) &<< 8
            | (x & 0xF000_0000_0000_0000) &>> 12 | (x & 0x0FFF_0000_0000_0000) &<< 4
    }

    @inline(__always)
    static func shiftRows(_ q: inout BitPlanes) {
        q = BitPlanes(q0: shiftRows(q.q0), q1: shiftRows(q.q1), q2: shiftRows(q.q2), q3: shiftRows(q.q3),
                      q4: shiftRows(q.q4), q5: shiftRows(q.q5), q6: shiftRows(q.q6), q7: shiftRows(q.q7))
    }

    @inline(__always)
    static func mixColumns(_ q: inout BitPlanes) {
        @inline(__always) func rotate16(_ x: UInt64) -> UInt64 { x.rotatedRight(by: 16) }
        @inline(__always) func rotate32(_ x: UInt64) -> UInt64 { x.rotatedRight(by: 32) }
        let q0 = q.q0, q1 = q.q1, q2 = q.q2, q3 = q.q3, q4 = q.q4, q5 = q.q5, q6 = q.q6, q7 = q.q7
        let r0 = rotate16(q0), r1 = rotate16(q1), r2 = rotate16(q2), r3 = rotate16(q3)
        let r4 = rotate16(q4), r5 = rotate16(q5), r6 = rotate16(q6), r7 = rotate16(q7)
        q = BitPlanes(
            q0: q7 ^ r7 ^ r0 ^ rotate32(q0 ^ r0),
            q1: q0 ^ r0 ^ q7 ^ r7 ^ r1 ^ rotate32(q1 ^ r1),
            q2: q1 ^ r1 ^ r2 ^ rotate32(q2 ^ r2),
            q3: q2 ^ r2 ^ q7 ^ r7 ^ r3 ^ rotate32(q3 ^ r3),
            q4: q3 ^ r3 ^ q7 ^ r7 ^ r4 ^ rotate32(q4 ^ r4),
            q5: q4 ^ r4 ^ r5 ^ rotate32(q5 ^ r5),
            q6: q5 ^ r5 ^ r6 ^ rotate32(q6 ^ r6),
            q7: q6 ^ r6 ^ r7 ^ rotate32(q7 ^ r7)
        )
    }

    /// XORs round `round`'s eight key words (at `keys + 8·round`) into the planes.
    @unsafe @inline(__always)
    static func addRoundKey(_ q: inout BitPlanes, _ keys: UnsafePointer<UInt64>, _ round: Int) {
        // Unsafe: the eight words of round `round`, within the caller's (rounds + 1) × 8.
        let k = unsafe keys + round &* 8
        unsafe q.q0 ^= k[0]; unsafe q.q1 ^= k[1]; unsafe q.q2 ^= k[2]; unsafe q.q3 ^= k[3]
        unsafe q.q4 ^= k[4]; unsafe q.q5 ^= k[5]; unsafe q.q6 ^= k[6]; unsafe q.q7 ^= k[7]
    }

    /// The round keys in bitsliced form, eight words a round, from the byte-order round keys (each round key's four
    /// little-endian words spread as a block, replicated to all four blocks' positions, and transposed).
    package static func roundKeys(_ keys: borrowing InlineArray<15, SIMD16<UInt8>>, rounds: Int) -> InlineArray<120, UInt64> {
        var result = InlineArray<120, UInt64>(repeating: 0)
        for round in 0...rounds {
            let (a, b) = interleaveIn(words(keys[round]))
            var q = BitPlanes(q0: a, q1: a, q2: a, q3: a, q4: b, q5: b, q6: b, q7: b)
            ortho(&q)
            // Compressed, then expanded: each bit plane's word for one block position, spread to all four.
            let c0 = q.q0 & 0x1111_1111_1111_1111 | q.q1 & 0x2222_2222_2222_2222 | q.q2 & 0x4444_4444_4444_4444
                | q.q3 & 0x8888_8888_8888_8888
            let c1 = q.q4 & 0x1111_1111_1111_1111 | q.q5 & 0x2222_2222_2222_2222 | q.q6 & 0x4444_4444_4444_4444
                | q.q7 & 0x8888_8888_8888_8888
            func expand(_ c: UInt64, into base: Int) {
                let x0 = c & 0x1111_1111_1111_1111, x1 = (c & 0x2222_2222_2222_2222) &>> 1
                let x2 = (c & 0x4444_4444_4444_4444) &>> 2, x3 = (c & 0x8888_8888_8888_8888) &>> 3
                result[base] = x0 &<< 4 &- x0
                result[base &+ 1] = x1 &<< 4 &- x1
                result[base &+ 2] = x2 &<< 4 &- x2
                result[base &+ 3] = x3 &<< 4 &- x3
            }
            expand(c0, into: round &* 8)
            expand(c1, into: round &* 8 &+ 4)
        }
        return result
    }

    /// A block's bytes as four little-endian words.
    @inline(__always)
    static func words(_ block: SIMD16<UInt8>) -> SIMD4<UInt32> {
        let words = bitCast(block, to: SIMD4<UInt32>.self)
        return SIMD4(UInt32(littleEndian: words[0]), UInt32(littleEndian: words[1]), UInt32(littleEndian: words[2]),
                     UInt32(littleEndian: words[3]))
    }

    /// Four little-endian words back to a block's bytes.
    @inline(__always)
    static func bytes(_ words: SIMD4<UInt32>) -> SIMD16<UInt8> {
        bitCast(SIMD4(words[0].littleEndian, words[1].littleEndian, words[2].littleEndian, words[3].littleEndian), to: SIMD16<UInt8>.self)
    }

    /// Encrypts four blocks with the bitsliced round keys at `keys` ((rounds + 1) × 8 words, from
    /// ``roundKeys(_:rounds:)``).
    @unsafe @inline(__always)
    package static func encrypt(_ blocks: inout InlineArray<4, SIMD16<UInt8>>, keys: UnsafePointer<UInt64>, rounds: Int) {
        let (a0, b0) = interleaveIn(words(blocks[0])), (a1, b1) = interleaveIn(words(blocks[1]))
        let (a2, b2) = interleaveIn(words(blocks[2])), (a3, b3) = interleaveIn(words(blocks[3]))
        var q = BitPlanes(q0: a0, q1: a1, q2: a2, q3: a3, q4: b0, q5: b1, q6: b2, q7: b3)
        ortho(&q)
        // Unsafe (throughout): round keys 0…rounds, within the caller's words.
        unsafe addRoundKey(&q, keys, 0)
        for round in 1..<rounds {
            substitute(&q)
            shiftRows(&q)
            mixColumns(&q)
            unsafe addRoundKey(&q, keys, round)
        }
        substitute(&q)
        shiftRows(&q)
        unsafe addRoundKey(&q, keys, rounds)
        ortho(&q)
        blocks[0] = bytes(interleaveOut(q.q0, q.q4))
        blocks[1] = bytes(interleaveOut(q.q1, q.q5))
        blocks[2] = bytes(interleaveOut(q.q2, q.q6))
        blocks[3] = bytes(interleaveOut(q.q3, q.q7))
    }

    // MARK: The inverse cipher (after BearSSL's `aes_ct64_dec.c`)

    /// The S-box's affine map inverted on the planes, A⁻¹(y) = L⁻¹(y ⊕ 0x63): the complements are the constant.
    @inline(__always)
    static func inverseAffine(_ q: inout BitPlanes) {
        let q0 = ~q.q0, q1 = ~q.q1, q2 = q.q2, q3 = q.q3, q4 = q.q4, q5 = ~q.q5, q6 = ~q.q6, q7 = q.q7
        q = BitPlanes(q0: q2 ^ q5 ^ q7, q1: q3 ^ q6 ^ q0, q2: q4 ^ q7 ^ q1, q3: q5 ^ q0 ^ q2,
                      q4: q6 ^ q1 ^ q3, q5: q7 ^ q2 ^ q4, q6: q0 ^ q3 ^ q5, q7: q1 ^ q4 ^ q6)
    }

    /// The inverse S-box on all 64 bytes: S = A ∘ inversion, so S⁻¹ = A⁻¹ ∘ S ∘ A⁻¹ (the field inversion is its own
    /// inverse), the forward circuit between two inverse affine maps.
    @inline(__always)
    static func inverseSubstitute(_ q: inout BitPlanes) {
        inverseAffine(&q)
        substitute(&q)
        inverseAffine(&q)
    }

    /// InvShiftRows on one plane.
    @inline(__always)
    static func inverseShiftRows(_ x: UInt64) -> UInt64 {
        x & 0x0000_0000_0000_FFFF
            | (x & 0x0000_0000_0FFF_0000) &<< 4 | (x & 0x0000_0000_F000_0000) &>> 12
            | (x & 0x0000_00FF_0000_0000) &<< 8 | (x & 0x0000_FF00_0000_0000) &>> 8
            | (x & 0x000F_0000_0000_0000) &<< 12 | (x & 0xFFF0_0000_0000_0000) &>> 4
    }

    @inline(__always)
    static func inverseShiftRows(_ q: inout BitPlanes) {
        q = BitPlanes(q0: inverseShiftRows(q.q0), q1: inverseShiftRows(q.q1), q2: inverseShiftRows(q.q2),
                      q3: inverseShiftRows(q.q3), q4: inverseShiftRows(q.q4), q5: inverseShiftRows(q.q5),
                      q6: inverseShiftRows(q.q6), q7: inverseShiftRows(q.q7))
    }

    /// InvMixColumns: each column times the {0e, 0b, 0d, 09} circulant, on the planes.
    @inline(__always)
    static func inverseMixColumns(_ q: inout BitPlanes) {
        @inline(__always) func rotate16(_ x: UInt64) -> UInt64 { x.rotatedRight(by: 16) }
        @inline(__always) func rotate32(_ x: UInt64) -> UInt64 { x.rotatedRight(by: 32) }
        let q0 = q.q0, q1 = q.q1, q2 = q.q2, q3 = q.q3, q4 = q.q4, q5 = q.q5, q6 = q.q6, q7 = q.q7
        let r0 = rotate16(q0), r1 = rotate16(q1), r2 = rotate16(q2), r3 = rotate16(q3)
        let r4 = rotate16(q4), r5 = rotate16(q5), r6 = rotate16(q6), r7 = rotate16(q7)
        q = BitPlanes(
            q0: q5 ^ q6 ^ q7 ^ r0 ^ r5 ^ r7 ^ rotate32(q0 ^ q5 ^ q6 ^ r0 ^ r5),
            q1: q0 ^ q5 ^ r0 ^ r1 ^ r5 ^ r6 ^ r7 ^ rotate32(q1 ^ q5 ^ q7 ^ r1 ^ r5 ^ r6),
            q2: q0 ^ q1 ^ q6 ^ r1 ^ r2 ^ r6 ^ r7 ^ rotate32(q0 ^ q2 ^ q6 ^ r2 ^ r6 ^ r7),
            q3: q0 ^ q1 ^ q2 ^ q5 ^ q6 ^ r0 ^ r2 ^ r3 ^ r5 ^ rotate32(q0 ^ q1 ^ q3 ^ q5 ^ q6 ^ q7 ^ r0 ^ r3 ^ r5 ^ r7),
            q4: q1 ^ q2 ^ q3 ^ q5 ^ r1 ^ r3 ^ r4 ^ r5 ^ r6 ^ r7 ^ rotate32(q1 ^ q2 ^ q4 ^ q5 ^ q7 ^ r1 ^ r4 ^ r5 ^ r6),
            q5: q2 ^ q3 ^ q4 ^ q6 ^ r2 ^ r4 ^ r5 ^ r6 ^ r7 ^ rotate32(q2 ^ q3 ^ q5 ^ q6 ^ r2 ^ r5 ^ r6 ^ r7),
            q6: q3 ^ q4 ^ q5 ^ q7 ^ r3 ^ r5 ^ r6 ^ r7 ^ rotate32(q3 ^ q4 ^ q6 ^ q7 ^ r3 ^ r6 ^ r7),
            q7: q4 ^ q5 ^ q6 ^ r4 ^ r6 ^ r7 ^ rotate32(q4 ^ q5 ^ q7 ^ r4 ^ r7)
        )
    }

    /// Decrypts four blocks with the bitsliced round keys at `keys`: the encryption keys (``roundKeys(_:rounds:)``)
    /// taken from the last round to the first.
    @unsafe @inline(__always)
    package static func decrypt(_ blocks: inout InlineArray<4, SIMD16<UInt8>>, keys: UnsafePointer<UInt64>, rounds: Int) {
        let (a0, b0) = interleaveIn(words(blocks[0])), (a1, b1) = interleaveIn(words(blocks[1]))
        let (a2, b2) = interleaveIn(words(blocks[2])), (a3, b3) = interleaveIn(words(blocks[3]))
        var q = BitPlanes(q0: a0, q1: a1, q2: a2, q3: a3, q4: b0, q5: b1, q6: b2, q7: b3)
        ortho(&q)
        // Unsafe (throughout): round keys 0…rounds, within the caller's words.
        unsafe addRoundKey(&q, keys, rounds)
        var round = rounds &- 1
        while round > 0 {
            inverseShiftRows(&q)
            inverseSubstitute(&q)
            unsafe addRoundKey(&q, keys, round)
            inverseMixColumns(&q)
            round &-= 1
        }
        inverseShiftRows(&q)
        inverseSubstitute(&q)
        unsafe addRoundKey(&q, keys, 0)
        ortho(&q)
        blocks[0] = bytes(interleaveOut(q.q0, q.q4))
        blocks[1] = bytes(interleaveOut(q.q1, q.q5))
        blocks[2] = bytes(interleaveOut(q.q2, q.q6))
        blocks[3] = bytes(interleaveOut(q.q3, q.q7))
    }
}
