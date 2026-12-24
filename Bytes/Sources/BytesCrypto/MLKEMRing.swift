import Bytes

// ML-KEM's arithmetic (FIPS 203, 4.2 and 4.3): polynomials of 256 coefficients modulo q = 3329, their number-theoretic transform, products
// of transforms, and the packed forms keys and ciphertexts have.
//
// Coefficients are signed 16-bit numbers, eight in a vector, and not reduced to one value a residue until they're packed: each function says
// how far from 0 its results may be. The transform follows Becker, Hwang, Kannwischer, Yang, and Yang, "Neon NTT" (2021): Barrett
// multiplications by constants, three layers and then four in one pass each. Constant time: straight lines and loops of fixed length, no
// division, no branch or index that depends on a coefficient. (Decompositions such as Kyber's early `(x << 1 + q/2) / q` compiled to a
// division whose time depends on x: here every quotient is a product, corrected by comparisons that are masks.)

package enum MLKEMRing {
    /// Vectors in a polynomial, and in one prepared for products (`prepare`).
    static var polynomialVectors: Int { 32 }
    static var preparedVectors: Int { 48 }

    // MARK: - The transform

    /// The transform (FIPS 203, algorithm 9), in place: coefficients up to 2q from 0 in, up to 0.7q out.
    @inline(never)
    package static func transform(_ p: MLKEMMemory) {
        MLKEMTable.with(mlkemForwardTwiddles) { table in
            let z = table[0], twins = table[1]
            for index in 0..<4 {
                var v0 = p[index], v1 = p[index &+ 4], v2 = p[index &+ 8], v3 = p[index &+ 12]
                var v4 = p[index &+ 16], v5 = p[index &+ 20], v6 = p[index &+ 24], v7 = p[index &+ 28]
                butterfly(&v0, &v4, z[0], twins[0])
                butterfly(&v1, &v5, z[0], twins[0])
                butterfly(&v2, &v6, z[0], twins[0])
                butterfly(&v3, &v7, z[0], twins[0])
                butterfly(&v0, &v2, z[1], twins[1])
                butterfly(&v1, &v3, z[1], twins[1])
                butterfly(&v4, &v6, z[2], twins[2])
                butterfly(&v5, &v7, z[2], twins[2])
                butterfly(&v0, &v1, z[3], twins[3])
                butterfly(&v2, &v3, z[4], twins[4])
                butterfly(&v4, &v5, z[5], twins[5])
                butterfly(&v6, &v7, z[6], twins[6])
                p[index] = v0
                p[index &+ 4] = v1
                p[index &+ 8] = v2
                p[index &+ 12] = v3
                p[index &+ 16] = v4
                p[index &+ 20] = v5
                p[index &+ 24] = v6
                p[index &+ 28] = v7
            }
            for block in 0..<8 {
                let at = 4 &* block, constants = 2 &+ 7 &* block
                let z = table[constants]
                var v0 = p[at], v1 = p[at &+ 1], v2 = p[at &+ 2], v3 = p[at &+ 3]
                butterfly(&v0, &v2, z[0], z[1])
                butterfly(&v1, &v3, z[0], z[1])
                butterfly(&v0, &v1, z[2], z[3])
                butterfly(&v2, &v3, z[4], z[5])
                // Now pairs of coefficients that are 4, then 2, apart are in vectors of their own.
                transpose(&v0, &v1, &v2, &v3)
                butterfly(&v0, &v2, table[constants &+ 1], table[constants &+ 2])
                butterfly(&v1, &v3, table[constants &+ 1], table[constants &+ 2])
                butterfly(&v0, &v1, table[constants &+ 3], table[constants &+ 4])
                butterfly(&v2, &v3, table[constants &+ 5], table[constants &+ 6])
                transpose(&v0, &v1, &v2, &v3)
                // Each layer added less than q: 9q at most, below 2¹⁵.
                p[at] = v0.reduced
                p[at &+ 1] = v1.reduced
                p[at &+ 2] = v2.reduced
                p[at &+ 3] = v3.reduced
            }
        }
    }

    /// The inverse transform (FIPS 203, algorithm 10) of what `product` gave, in place, and times 2¹⁶, which makes up for its
    /// reduction: coefficients up to 0.8q from 0 in, less than q out.
    @inline(never)
    package static func inverseTransform(_ p: MLKEMMemory) {
        MLKEMTable.with(mlkemInverseTwiddles) { table in
            for block in 0..<8 {
                let at = 4 &* block, constants = 2 &+ 7 &* block
                let z = table[constants]
                var v0 = p[at], v1 = p[at &+ 1], v2 = p[at &+ 2], v3 = p[at &+ 3]
                transpose(&v0, &v1, &v2, &v3)
                inverseButterfly(&v0, &v1, table[constants &+ 3], table[constants &+ 4])
                inverseButterfly(&v2, &v3, table[constants &+ 5], table[constants &+ 6])
                inverseButterfly(&v0, &v2, table[constants &+ 1], table[constants &+ 2])
                inverseButterfly(&v1, &v3, table[constants &+ 1], table[constants &+ 2])
                transpose(&v0, &v1, &v2, &v3)
                // Sums of four: up to 3.2q.
                inverseButterfly(&v0, &v1, z[2], z[3])
                inverseButterfly(&v2, &v3, z[4], z[5])
                // 6.4q, and products below q.
                v0 = v0.reduced
                v2 = v2.reduced
                inverseButterfly(&v0, &v2, z[0], z[1])
                inverseButterfly(&v1, &v3, z[0], z[1])
                // Up to 1.3q, 1.7q, q, and q before these.
                p[at] = v0.reduced
                p[at &+ 1] = v1.reduced
                p[at &+ 2] = v2
                p[at &+ 3] = v3
            }
            let z = table[0], twins = table[1]
            for index in 0..<4 {
                var v0 = p[index], v1 = p[index &+ 4], v2 = p[index &+ 8], v3 = p[index &+ 12]
                var v4 = p[index &+ 16], v5 = p[index &+ 20], v6 = p[index &+ 24], v7 = p[index &+ 28]
                inverseButterfly(&v0, &v1, z[3], twins[3])
                inverseButterfly(&v2, &v3, z[4], twins[4])
                inverseButterfly(&v4, &v5, z[5], twins[5])
                inverseButterfly(&v6, &v7, z[6], twins[6])
                inverseButterfly(&v0, &v2, z[1], twins[1])
                inverseButterfly(&v1, &v3, z[1], twins[1])
                inverseButterfly(&v4, &v6, z[2], twins[2])
                inverseButterfly(&v5, &v7, z[2], twins[2])
                // Sums up to 2.7q, 5.4q in the last layer, whose results are all products. 512 is 2¹⁶ / 128.
                p[index] = (v0 &+ v4).times(512, twin: 5040)
                p[index &+ 4] = (v1 &+ v5).times(512, twin: 5040)
                p[index &+ 8] = (v2 &+ v6).times(512, twin: 5040)
                p[index &+ 12] = (v3 &+ v7).times(512, twin: 5040)
                p[index &+ 16] = (v0 &- v4).times(lastScale, twin: lastScaleTwin)
                p[index &+ 20] = (v1 &- v5).times(lastScale, twin: lastScaleTwin)
                p[index &+ 24] = (v2 &- v6).times(lastScale, twin: lastScaleTwin)
                p[index &+ 28] = (v3 &- v7).times(lastScale, twin: lastScaleTwin)
            }
        }
    }

    /// 512 / 17⁶⁴ modulo q, and its twin.
    private static var lastScale: Int16 { 266 }
    private static var lastScaleTwin: Int16 { 2618 }

    /// (a, b) → (a + zb, a − zb): one coefficient pair of a layer, forwards (Cooley and Tukey's).
    @inline(__always)
    private static func butterfly(_ a: inout MLKEMLanes, _ b: inout MLKEMLanes, _ z: MLKEMLanes, _ twin: MLKEMLanes) {
        let product = b.times(z, twin: twin)
        b = a &- product
        a = a &+ product
    }

    @inline(__always)
    private static func butterfly(_ a: inout MLKEMLanes, _ b: inout MLKEMLanes, _ z: Int16, _ twin: Int16) {
        butterfly(&a, &b, MLKEMLanes(repeating: z), MLKEMLanes(repeating: twin))
    }

    /// (a, b) → (a + b, (a − b)z): backwards (Gentleman and Sande's).
    @inline(__always)
    private static func inverseButterfly(_ a: inout MLKEMLanes, _ b: inout MLKEMLanes, _ z: MLKEMLanes, _ twin: MLKEMLanes) {
        let difference = a &- b
        a = a &+ b
        b = difference.times(z, twin: twin)
    }

    @inline(__always)
    private static func inverseButterfly(_ a: inout MLKEMLanes, _ b: inout MLKEMLanes, _ z: Int16, _ twin: Int16) {
        inverseButterfly(&a, &b, MLKEMLanes(repeating: z), MLKEMLanes(repeating: twin))
    }

    /// Four vectors as a 4 × 4 matrix of pairs of coefficients, transposed.
    @inline(__always)
    private static func transpose(_ a: inout MLKEMLanes, _ b: inout MLKEMLanes, _ c: inout MLKEMLanes, _ d: inout MLKEMLanes) {
        let t0 = a.evenPairs(b), t1 = a.oddPairs(b), t2 = c.evenPairs(d), t3 = c.oddPairs(d)
        a = t0.lowHalves(t2)
        b = t1.lowHalves(t3)
        c = t0.highHalves(t2)
        d = t1.highHalves(t3)
    }

    // MARK: - Products

    /// A transformed polynomial made ready to be multiplied by others: its even coefficients, its odd ones, and those times
    /// their pair's power of 17, a vector of each in turn.
    @inline(never)
    package static func prepare(_ p: MLKEMMemory, into output: MLKEMMemory) {
        MLKEMTable.with(mlkemProductTwiddles) { table in
            for index in 0..<16 {
                let a = p[2 &* index], b = p[2 &* index &+ 1]
                let odd = a.oddLanes(b)
                output[3 &* index] = a.evenLanes(b)
                output[3 &* index &+ 1] = odd
                output[3 &* index &+ 2] = odd.times(table[2 &* index], twin: table[2 &* index &+ 1])
            }
        }
    }

    /// `prepare`d coefficients as they were.
    static func restore(_ prepared: MLKEMVectors, into output: MLKEMMemory) {
        for index in 0..<16 {
            let even = prepared[3 &* index], odd = prepared[3 &* index &+ 1]
            output[2 &* index] = even.zippedLow(odd)
            output[2 &* index &+ 1] = even.zippedHigh(odd)
        }
    }

    /// The sum of three products (FIPS 203, algorithms 11 and 12), divided by 2¹⁶: polynomials of `a`, `stride` apart, by `prepared`'s in
    /// order. `a`'s coefficients are between −q and q and the prepared ones as `transform` and `prepare` leave them; results are
    /// up to 0.8q from 0.
    @inline(never)
    package static func product(_ a: MLKEMVectors, stride: Int, _ prepared: MLKEMVectors, into output: MLKEMMemory) {
        for index in 0..<16 {
            var x = a[2 &* index], y = a[2 &* index &+ 1]
            var even = x.evenLanes(y), odd = x.oddLanes(y)
            var other = 3 &* index
            // (a₀ + a₁X)(b₀ + b₁X) modulo X² − ζ: a₀b₀ + a₁(b₁ζ), and a₀b₁ + a₁b₀.
            var evens = MLKEMAccumulator(even, prepared[other]), odds = MLKEMAccumulator(even, prepared[other &+ 1])
            evens.add(odd, times: prepared[other &+ 2])
            odds.add(odd, times: prepared[other])
            for term in 1..<3 {
                x = a[32 &* stride &* term &+ 2 &* index]
                y = a[32 &* stride &* term &+ 2 &* index &+ 1]
                even = x.evenLanes(y)
                odd = x.oddLanes(y)
                other = 48 &* term &+ 3 &* index
                evens.add(even, times: prepared[other])
                evens.add(odd, times: prepared[other &+ 2])
                odds.add(even, times: prepared[other &+ 1])
                odds.add(odd, times: prepared[other])
            }
            // At most 2 · 3 products of q and q: below 2¹⁵q.
            let low = evens.reduced, high = odds.reduced
            output[2 &* index] = low.zippedLow(high)
            output[2 &* index &+ 1] = low.zippedHigh(high)
        }
    }

    /// `p` · 2¹⁶ + `error`, 0 or more and less than q: a public key's row, from `product`'s.
    @inline(never)
    static func finishRow(_ p: MLKEMMemory, adding error: MLKEMMemory) {
        for index in 0..<32 {
            // 2¹⁶ is −1044 modulo q.
            p[index] = (p[index].times(-1044, twin: -10276) &+ error[index]).reduced.nonnegative
        }
    }

    // MARK: - Packed forms

    /// The bytes of eight 12-bit numbers as a vector of theirs: two bytes a lane, and which of their bits.
    private static var spread12: SIMD16<UInt8> { SIMD16(0, 1, 1, 2, 3, 4, 4, 5, 6, 7, 7, 8, 9, 10, 10, 11) }

    /// Eight 12-bit numbers from the first 12 of 16 bytes.
    @inline(__always)
    static func unpacked12(_ bytes: SIMD16<UInt8>) -> SIMD8<UInt16> {
        // Two at a time: the first is in place, the second 4 bits too high. (Shifts that differ by lane LLVM took apart into scalars.)
        let pairs = bitCast(mlkemLookup(bytes, spread12), to: SIMD4<UInt32>.self)
        return bitCast((pairs & SIMD4(repeating: 0xFFF)) | (pairs &>> SIMD4(repeating: 4) & SIMD4(repeating: 0xFFF_0000)), to: SIMD8<UInt16>.self)
    }

    /// ByteDecode₁₂ (FIPS 203, algorithm 6) of 384 bytes at `offset`, 4 more behind them: coefficients as packed, below 4096.
    /// Returns whether all were less than q.
    @inline(__always)
    static func unpack12(_ bytes: RawSpan, at offset: Int, into output: MLKEMMemory) -> Bool {
        var room = SIMD8<UInt16>()
        for index in 0..<32 {
            let values = unpacked12(bytes.load(fromByteOffset: offset &+ 12 &* index, as: SIMD16<UInt8>.self))
            room |= SIMD8(repeating: 3328) &- values // Below zero, with the top bit set, past it.
            output[index] = MLKEMLanes(truncatingIfNeeded: values)
        }
        // A public key's: branching on it is fine.
        return (room & SIMD8(repeating: 0x8000)) == SIMD8()
    }

    /// ByteEncode₁₂ (FIPS 203, algorithm 5) of coefficients in 0..<q: 384 bytes at `offset`, and 4 more written over.
    @inline(__always)
    static func pack12(_ p: MLKEMMemory, into bytes: inout MutableRawSpan, at offset: Int) {
        for index in 0..<32 {
            let pairs = bitCast(p[index], to: SIMD4<UInt32>.self)
            let packed = (pairs & SIMD4(repeating: 0xFFF)) | (pairs &>> SIMD4(repeating: 4) & SIMD4(repeating: 0xFFF000))
            // Three bytes of each 32-bit lane.
            let indices = SIMD16<UInt8>(0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 255, 255, 255, 255)
            bytes.storeBytes(
                of: mlkemLookup(bitCast(packed, to: SIMD16<UInt8>.self), indices), toByteOffset: offset &+ 12 &* index, as: SIMD16<UInt8>.self
            )
        }
    }

    /// Compress (FIPS 203, 4.7) to 10 bits: round(2¹⁰x / q) modulo 2¹⁰, for x up to q + 2 from 0.
    @inline(__always)
    package static func compressedLarge(_ x: MLKEMLanes) -> SIMD8<UInt16> {
        // 2²⁵ / q, rounded: the quotient is right but next to a half, where it can be one off. What's left tells.
        let estimate = x.roundedHighProduct(MLKEMLanes(repeating: 10079))
        let rest = (x &<< MLKEMLanes(repeating: 10)) &- estimate &* .modulus
        let half = MLKEMLanes(repeating: 1664)
        // A comparison is −1 where it's true.
        let isAbove = rest.isGreater(than: half), isBelow = (0 &- half).isGreater(than: rest)
        let exact = estimate &- isAbove &+ isBelow
        return SIMD8<UInt16>(truncatingIfNeeded: exact) & SIMD8(repeating: 0x3FF)
    }

    /// Compress to 1 or 4 bits, for x up to 2q from 0.
    @inline(__always)
    package static func compressedSmall(_ x: MLKEMLanes, bits: Int) -> SIMD8<UInt16> {
        // 20159 is 2²⁶ / q: 2¹¹x / q, then the rest of the way, rounded.
        let shift = Int16(11 &- bits)
        let value = (x.highProduct(MLKEMLanes(repeating: 20159)) &+ MLKEMLanes(repeating: 1 &<< (shift &- 1))) &>> MLKEMLanes(repeating: shift)
        return SIMD8<UInt16>(truncatingIfNeeded: value) & SIMD8(repeating: UInt16(1) &<< UInt16(bits) &- 1)
    }

    /// Compress and ByteEncode to 10 bits: 320 bytes at `offset`, and up to 6 more written over.
    @inline(never)
    static func packLarge(_ p: MLKEMVectors, into bytes: inout MutableRawSpan, at offset: Int) {
        // (One check of the room, and none in the loop.)
        var room = bytes._mutatingExtracting(offset..<(offset &+ 326))
        for index in 0..<32 {
            let values = bitCast(compressedLarge(p[index]), to: SIMD4<UInt32>.self)
            let pairs = (values & SIMD4(repeating: 0x3FF)) | (values &>> SIMD4(repeating: 6) & SIMD4(repeating: 0xF_FC00))
            let fours = bitCast(pairs, to: SIMD2<UInt64>.self)
            let packed = (fours & SIMD2(repeating: 0xF_FFFF)) | (fours &>> SIMD2(repeating: 12) & SIMD2(repeating: 0xFF_FFF0_0000))
            let indices = SIMD16<UInt8>(0, 1, 2, 3, 4, 8, 9, 10, 11, 12, 255, 255, 255, 255, 255, 255)
            room.storeBytes(of: mlkemLookup(bitCast(packed, to: SIMD16<UInt8>.self), indices), toByteOffset: 10 &* index, as: SIMD16<UInt8>.self)
        }
    }

    /// ByteDecode and Decompress from 10 bits: `packLarge`'s bytes, and up to 6 behind them read. Coefficients in 0...q.
    @inline(never)
    static func unpackLarge(_ bytes: RawSpan, at offset: Int, into output: MLKEMMemory) {
        let bytes = bytes.extracting(offset..<(offset &+ 326))
        for index in 0..<32 {
            let packed = bytes.load(fromByteOffset: 10 &* index, as: SIMD16<UInt8>.self)
            let pairs = mlkemLookup(packed, SIMD16(0, 1, 1, 2, 2, 3, 3, 4, 5, 6, 6, 7, 7, 8, 8, 9))
            // The bits above each number go off the top: what's left is it times 32.
            let values = (bitCast(pairs, to: SIMD8<UInt16>.self) &<< SIMD8(6, 4, 2, 0, 6, 4, 2, 0)) &>> SIMD8(repeating: 1) & SIMD8(repeating: 0x7FE0)
            // y · 2⁵ · q / 2¹⁵, rounded.
            output[index] = MLKEMLanes(truncatingIfNeeded: values).roundedHighProduct(.modulus)
        }
    }

    /// Compress and ByteEncode to 4 bits: 128 bytes at `offset`.
    @inline(never)
    static func packSmall(_ p: MLKEMVectors, into bytes: inout MutableRawSpan, at offset: Int) {
        var room = bytes._mutatingExtracting(offset..<(offset &+ 128))
        for index in 0..<16 {
            let packed = nibbles(compressedSmall(p[2 &* index], bits: 4), compressedSmall(p[2 &* index &+ 1], bits: 4))
            room.storeBytes(of: packed, toByteOffset: 8 &* index, as: UInt64.self)
        }
    }

    /// Sixteen 4-bit numbers in 8 bytes.
    @inline(__always)
    private static func nibbles(_ a: SIMD8<UInt16>, _ b: SIMD8<UInt16>) -> UInt64 {
        // Pairs of lanes to a byte each, then every fourth byte.
        let x = bitCast(a, to: SIMD4<UInt32>.self), y = bitCast(b, to: SIMD4<UInt32>.self)
        let low = bitCast(x | x &>> SIMD4(repeating: 12), to: MLKEMLanes.self), high = bitCast(y | y &>> SIMD4(repeating: 12), to: MLKEMLanes.self)
        let bytes = bitCast(low.evenLanes(high), to: SIMD16<UInt8>.self)
        return bitCast(mlkemLookup(bytes, SIMD16(0, 2, 4, 6, 8, 10, 12, 14, 255, 255, 255, 255, 255, 255, 255, 255)), to: SIMD2<UInt64>.self)[0]
    }

    /// ByteDecode and Decompress from 4 bits. Coefficients in 0...q.
    @inline(never)
    static func unpackSmall(_ bytes: RawSpan, at offset: Int, into output: MLKEMMemory) {
        let bytes = bytes.extracting(offset..<(offset &+ 128))
        for index in 0..<32 {
            let packed = bytes.load(fromByteOffset: 4 &* index, as: UInt32.self)
            let lanes = mlkemLookup(bitCast(SIMD4(repeating: packed), to: SIMD16<UInt8>.self), SIMD16(0, 255, 0, 255, 1, 255, 1, 255, 2, 255, 2, 255, 3, 255, 3, 255))
            let values = (bitCast(lanes, to: SIMD8<UInt16>.self) &<< SIMD8(11, 7, 11, 7, 11, 7, 11, 7)) & SIMD8(repeating: 0x7800)
            output[index] = MLKEMLanes(truncatingIfNeeded: values).roundedHighProduct(.modulus)
        }
    }

    // MARK: - Messages

    /// Adds a message's 256 bits, two vectors, to `p`, each as 0 or round(q / 2) (Decompress₁): a mask from every bit, no branch.
    @inline(never)
    static func addMessage(_ message: MLKEMVectors, to p: MLKEMMemory) {
        let bits = SIMD8<Int16>(1, 2, 4, 8, 16, 32, 64, 128)
        for index in 0..<2 {
            let bytes = bitCast(message[index], to: SIMD16<UInt8>.self)
            for byte in 0..<16 {
                // The byte in every lane, zeros above it.
                let place = SIMD8(repeating: UInt16(0xFF00) | UInt16(truncatingIfNeeded: byte))
                let value = bitCast(mlkemLookup(bytes, bitCast(place, to: SIMD16<UInt8>.self)), to: MLKEMLanes.self) & bits
                let at = 16 &* index &+ byte
                p[at] = p[at] &+ (value.isGreater(than: MLKEMLanes()) & MLKEMLanes(repeating: 1665))
            }
        }
    }

    /// Writes the message nearest `p` (Compress₁), whose coefficients are up to 2q from 0, as two vectors.
    @inline(never)
    static func readMessage(_ p: MLKEMVectors, into message: MLKEMMemory) {
        for word in 0..<4 {
            var value: UInt64 = 0
            for byte in 0..<8 {
                let bits = MLKEMLanes(truncatingIfNeeded: compressedSmall(p[8 &* word &+ byte], bits: 1)) &<< SIMD8(0, 1, 2, 3, 4, 5, 6, 7)
                value |= UInt64(bits.sum) &<< UInt64(8 &* byte)
            }
            message.setWord(word, value)
        }
    }
}
