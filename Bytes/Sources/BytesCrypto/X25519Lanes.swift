#if HardwareCrypto && arch(arm64) && !Portable
import Bytes
internal import CBytesCrypto

// X25519's ladder on both of the core's sets of multipliers at once. A step doubles one of two points and adds them. The doubling's two squares and two products are
// made in the general registers, 64 bits at a time; the addition's two products, two squares, and the product by u in the vector registers (Curve25519Pair.swift),
// where the first two and the next two go in pairs. Each side is about as long as the other, and the step takes little more than either: 165 cycles on an M3 Ultra,
// where the same step in the general registers alone (`X25519.ladder`, which builds without the vector instructions use) takes 226 (2027-01-01).
//
// The two sides meet twice a step: the vector side takes x₂ + z₂ and x₂ − z₂ of the doubled point, and the doubling takes one of the two points' sums and differences.
// Both go as limbs of 51 bits, whose sums need no carries.

extension X25519 {
    /// RFC 7748's ladder (section 5) from u, below 2²⁵⁵: the result's two coordinates, x₂ and z₂. Constant-time.
    @inline(__always)
    static func ladderInLanes(_ scalar: InlineArray<4, UInt64>, _ u: Curve25519Field) -> (x: Curve25519Field, z: Curve25519Field) {
        let k = clamped(scalar)
        let words = k.span
        let multiplier = Curve25519Multiplier(u)
        var x2 = Curve25519Field.one, z2 = Curve25519Field.zero
        // x₃ + z₃ and x₃ − z₃: in the general registers, as the doubling takes them, and as [difference, sum], as the addition does.
        let start = Curve25519Limbs51(u), one = Curve25519Limbs51(.one)
        var sum3 = start + one, difference3 = start - one
        let reversed = Curve25519Pair(sum3, difference3)
        var point3 = Curve25519Pair(
            bytes_rev64_s32(reversed.v0), bytes_rev64_s32(reversed.v1), bytes_rev64_s32(reversed.v2), bytes_rev64_s32(reversed.v3), bytes_rev64_s32(reversed.v4)
        )
        var previous: UInt64 = 0
        for index in (0..<255).reversed() {
            // (Unchecked: the index is at most 254, so the word's is at most 3.)
            let bit = unsafe (words[unchecked: index &>> 6] &>> UInt64(index & 63)) & 1
            let other = 0 &- (previous ^ bit)
            previous = bit
            let x = Curve25519Limbs51(x2), z = Curve25519Limbs51(z2)
            var sum2 = x + z, difference2 = x - z
            var point2 = Curve25519Pair(sum2, difference2)
            inOrder(&point2, &point3, &sum2, &difference2)
            let doubledSum = Curve25519Limbs51.select(sum2, sum3, mask: other).field
            var doubledDifference = Curve25519Limbs51.select(difference2, difference3, mask: other).plus2p.field

            // What's below is two computations that hardly meet, written in turns. The core looks some hundred instructions ahead, so the turns have to be short;
            // `inOrder` keeps LLVM's scheduler from gathering each side's again (212 cycles a step and not 165). It makes no instruction.
            var product = Curve25519Pair.Product(point3, point2)
            var columns0358 = product.columns0358
            var aa = doubledSum.squared
            inOrder(&columns0358, &product, &aa, &doubledDifference)
            var columns1469 = product.columns1469
            var bb = doubledDifference.squared
            inOrder(&columns1469, &product, &aa, &bb)
            let columns27 = product.columns27
            var factors = Curve25519Pair(reducing: (
                columns0358.0, columns1469.0, columns27.0, columns0358.1, columns1469.1, columns0358.2, columns1469.2, columns27.1, columns0358.3, columns1469.3
            )).sumAndDifference
            let e = aa - bb
            var f = aa.adding(e, times: 121_665)
            inOrder(&factors.v0, &factors.v1, &factors.v2, &factors.v3, &f)
            var squares = factors.squareColumns
            x2 = aa * bb
            inOrder(&squares, &x2, &f)
            let point = Curve25519Pair(reducing: squares) // x₃, and z₃ / u.
            var x3 = point.firstLimbs51
            var z3 = multiplier.columns(point)
            inOrder(&z3, &f, &x3)
            z2 = e * f
            inOrder(&z3, &z2)
            z3 = Curve25519Multiplier.carried(Curve25519Multiplier.carried(z3))

            let signs = SIMD4<Int32>(-1, 1, -1, 1)
            @inline(__always) func differenceAndSum(_ x: SIMD4<Int32>, _ z: SIMD2<Int64>) -> SIMD4<Int32> {
                let z = bytes_in_register_s32(bytes_s64_as_words(z))
                return bytes_mla_s32(bytes_trn1_s32(x, x), bytes_trn1_s32(z, z), signs)
            }
            point3 = Curve25519Pair(differenceAndSum(point.v0, z3.0), differenceAndSum(point.v1, z3.1), differenceAndSum(point.v2, z3.2),
                                    differenceAndSum(point.v3, z3.3), differenceAndSum(point.v4, z3.4))
            let left = SIMD2<Int64>(0, 26)
            let z01 = bytes_addp_s64(bytes_sshl_s64(z3.0, left), bytes_sshl_s64(z3.1, left)), z23 = bytes_addp_s64(bytes_sshl_s64(z3.2, left), bytes_sshl_s64(z3.3, left))
            let top = bytes_sshl_s64(z3.4, left), z4 = bytes_addp_s64(top, top)
            let z3Limbs = Curve25519Limbs51(UInt64(bitPattern: z01[0]), UInt64(bitPattern: z01[1]), UInt64(bitPattern: z23[0]), UInt64(bitPattern: z23[1]),
                                            UInt64(bitPattern: z4[0]))
            sum3 = x3 + z3Limbs
            difference3 = x3 - z3Limbs
        }
        return (x2, z2)
    }

    // Whatever computes any of an `inOrder`'s values comes before whatever uses any of them afterwards, for LLVM's scheduler: an empty piece of assembly
    // that reads and writes them all.
    // Unsafe: pointers to this call's own variables, for the call.

    @inline(__always)
    private static func inOrder(
        _ a: inout SIMD4<Int32>, _ b: inout SIMD4<Int32>, _ c: inout SIMD4<Int32>, _ d: inout SIMD4<Int32>, _ x: inout Curve25519Field
    ) {
        unsafe bytes_in_order_4_and_4(&a, &b, &c, &d, &x.w0, &x.w1, &x.w2, &x.w3)
    }

    @inline(__always)
    private static func inOrder(_ a: inout Curve25519Pair, _ b: inout Curve25519Pair, _ x: inout Curve25519Limbs51, _ y: inout Curve25519Limbs51) {
        unsafe bytes_in_order_8_and_8(&a.v0, &a.v1, &a.v2, &a.v3, &b.v0, &b.v1, &b.v2, &b.v3, &x.l0, &x.l1, &x.l2, &x.l3, &y.l0, &y.l1, &y.l2, &y.l3)
    }

    @inline(__always)
    private static func inOrder(_ z: inout Curve25519Multiplier.Limbs, _ x: inout Curve25519Field, _ y: inout Curve25519Limbs51) {
        inOrder(&z, &x)
        var a = bytes_s64_as_words(z.0), b = bytes_s64_as_words(z.1), c = bytes_s64_as_words(z.2), d = bytes_s64_as_words(z.3)
        unsafe bytes_in_order_4_and_4(&a, &b, &c, &d, &y.l0, &y.l1, &y.l2, &y.l3)
        (z.0, z.1, z.2, z.3) = (bytes_words_as_s64(a), bytes_words_as_s64(b), bytes_words_as_s64(c), bytes_words_as_s64(d))
    }

    @inline(__always)
    private static func inOrder(_ z: inout Curve25519Multiplier.Limbs, _ x: inout Curve25519Field) {
        var a = bytes_s64_as_words(z.0), b = bytes_s64_as_words(z.1), c = bytes_s64_as_words(z.2), d = bytes_s64_as_words(z.3)
        inOrder(&a, &b, &c, &d, &x)
        (z.0, z.1, z.2, z.3) = (bytes_words_as_s64(a), bytes_words_as_s64(b), bytes_words_as_s64(c), bytes_words_as_s64(d))
    }

    @inline(__always)
    private static func inOrder(
        _ z: inout (SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>, SIMD2<Int64>), _ product: inout Curve25519Pair.Product, _ x: inout Curve25519Field,
        _ y: inout Curve25519Field
    ) {
        var a = bytes_s64_as_words(z.0), b = bytes_s64_as_words(z.1), c = bytes_s64_as_words(z.2), d = bytes_s64_as_words(z.3)
        var f0 = product.f.0, f1 = product.f.1, s0 = product.swapped.0, s1 = product.swapped.1
        unsafe bytes_in_order_8_and_8(&a, &b, &c, &d, &f0, &f1, &s0, &s1, &x.w0, &x.w1, &x.w2, &x.w3, &y.w0, &y.w1, &y.w2, &y.w3)
        z = (bytes_words_as_s64(a), bytes_words_as_s64(b), bytes_words_as_s64(c), bytes_words_as_s64(d))
        (product.f.0, product.f.1, product.swapped.0, product.swapped.1) = (f0, f1, s0, s1)
    }

    @inline(__always)
    private static func inOrder(_ z: inout Curve25519Pair.Columns, _ x: inout Curve25519Field, _ y: inout Curve25519Field) {
        var a = bytes_s64_as_words(z.0), b = bytes_s64_as_words(z.3), c = bytes_s64_as_words(z.5), d = bytes_s64_as_words(z.8)
        var e = bytes_s64_as_words(z.1), f = bytes_s64_as_words(z.4), g = bytes_s64_as_words(z.6), h = bytes_s64_as_words(z.9)
        unsafe bytes_in_order_8_and_8(&a, &b, &c, &d, &e, &f, &g, &h, &x.w0, &x.w1, &x.w2, &x.w3, &y.w0, &y.w1, &y.w2, &y.w3)
        (z.0, z.3, z.5, z.8) = (bytes_words_as_s64(a), bytes_words_as_s64(b), bytes_words_as_s64(c), bytes_words_as_s64(d))
        (z.1, z.4, z.6, z.9) = (bytes_words_as_s64(e), bytes_words_as_s64(f), bytes_words_as_s64(g), bytes_words_as_s64(h))
    }
}
#endif
