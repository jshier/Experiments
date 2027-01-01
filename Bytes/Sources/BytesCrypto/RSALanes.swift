#if HardwareCrypto && arch(arm64) && !Portable
import Bytes
internal import CBytesCrypto

// An RSA signature's two exponentiations, modulo p and modulo q, side by side in the vector registers: every vector of two has a number modulo p in its first lane and
// one modulo q in its second, and the same instructions work on both.
//
// Apple's cores make one product of 64-bit limbs a cycle in the general registers (a `mul` and an `umulh`), and eight of 32-bit ones in the vector registers. Limbs of 28 or 29 bits
// need six times as many products, but nothing carries between columns while they're summed: a signature with primes of 1,024 bits takes 6% fewer cycles than with the
// exponentiations one after the other in the general registers (`RSAModulus.privatePower`), one with primes of 2,048 bits 12% (M3 Ultra, 2027-01-01).
//
// Numbers are `count` signed limbs of `bits` bits, between −2^(bits − 1) and that, and up to 2⁸ more. Products are Montgomery's, with R = 2^(bits · count), modulo a multiple P of each
// prime that's −1 modulo 2^(4 · bits): what makes a product's four lowest columns multiples of their places is then what stands in them, with nothing to multiply, and adding it
// leaves each column's carry. (With the primes themselves those four columns, each waiting for the one before, took longer than all products.) P is 4 · bits longer than the prime,
// and R at least 2²⁰ times P: (ab + mP)/R, for m from 0 to R − 1, is between −P/2¹⁹ and P + P/2¹⁹ for factors in that range, so no product needs a subtraction at its end.
// A column sums at most `count` products of two limbs and `count` − 4 of a limb of m (0 to 2^bits − 1) and one of P: below 2⁶³ for 40 limbs of 29 bits and 80 of 28.

/// Montgomery's arithmetic modulo two primes at once, in `count` limbs (a multiple of 4) of `bits` bits. Everything here is constant-time in the primes and the numbers.
///
/// Pointers are to pairs of limbs, the p lane's first. A number has four pairs of zeros after its last, which the products' loops read.
enum RSALanes<let count: Int, let bits: Int> {
    typealias Pair = SIMD2<Int32>
    typealias Column = SIMD2<Int64>
    typealias Value = RSALaneModulus.Value

    /// How many pairs a number takes, with the zeros after it.
    static var stride: Int { @inline(__always) get { count &+ 4 } }
    static var mask: Int64 { @inline(__always) get { 1 &<< Int64(bits) &- 1 } }

    /// Limbs k and k + 1 of both numbers.
    @unsafe @inline(__always)
    static func load(_ x: UnsafePointer<Pair>, _ k: Int) -> SIMD4<Int32> { unsafe UnsafeRawPointer(x + k).loadUnaligned(as: SIMD4<Int32>.self) }

    /// Limb k of both, twice.
    @unsafe @inline(__always)
    static func both(_ x: UnsafePointer<Pair>, _ k: Int) -> SIMD4<Int32> { unsafe bytes_in_register_s32(SIMD4(lowHalf: x[k], highHalf: x[k])) }

    /// Half a limb: what the last columns begin with, so that carries by truncation round to the nearest (`ssra`; `srsra` is not among the instructions whose time Arm says does not depend on the data).
    static var half: Int64 { @inline(__always) get { 1 &<< Int64(bits &- 1) } }

    /// `sum` + `value` / 2^bits, rounded down.
    @inline(__always)
    static func carried(into sum: Column, from value: Column) -> Column { sum &+ (value &>> Int64(bits)) }

    /// The multiples of P that clear columns 0 to 3, and what those columns carry into the fourth.
    @inline(__always)
    static func clearing(
        _ t0: Column, _ t1: Column, _ t2: Column, _ t3: Column
    ) -> (m0: SIMD4<Int32>, m1: SIMD4<Int32>, m2: SIMD4<Int32>, m3: SIMD4<Int32>, carry: Column) {
        let low = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: mask)), shift = Int64(bits)
        @inline(__always) func multiple(_ c: Column) -> SIMD4<Int32> { bytes_in_register_s32(bytes_uzp1_s64_words(c, c) & low) }
        // (Each sum whole before its carry: LLVM would otherwise begin with the carry, which comes last, and have the products wait for it.)
        let c1 = bytes_in_register_s64(t1) &+ (t0 &>> shift)
        let c2 = bytes_in_register_s64(t2) &+ (c1 &>> shift)
        let c3 = bytes_in_register_s64(t3) &+ (c2 &>> shift)
        return (multiple(t0), multiple(c1), multiple(c2), multiple(c3), c3 &>> shift)
    }

    /// Limb k of both, in the low lanes.
    @unsafe @inline(__always)
    static func low(_ x: UnsafePointer<Pair>, _ k: Int) -> SIMD4<Int32> { unsafe SIMD4(lowHalf: x[k], highHalf: .zero) }

    /// Limbs k + 1 and k + 2 from limbs k and k + 1 and the two after them.
    @inline(__always)
    static func between(_ a: SIMD4<Int32>, _ b: SIMD4<Int32>) -> SIMD4<Int32> { bytes_s64_as_words(bytes_ext_s64(bytes_words_as_s64(a), bytes_words_as_s64(b))) }

    /// Four columns of `t`, from the one a turn of the products' loops is at.
    struct Columns {
        var c0, c1, c2, c3: Column

        @unsafe @inline(__always)
        init(_ t: UnsafePointer<Column>, _ k: Int) {
            c0 = unsafe t[k]
            c1 = unsafe t[k &+ 1]
            c2 = unsafe t[k &+ 2]
            c3 = unsafe t[k &+ 3]
        }

        @unsafe @inline(__always)
        func store(_ t: UnsafeMutablePointer<Column>, _ k: Int) {
            unsafe t[k] = c0
            unsafe t[k &+ 1] = c1
            unsafe t[k &+ 2] = c2
            unsafe t[k &+ 3] = c3
        }

        /// Adds to columns k to k + 3 a number times y₀ and, each a limb further up, y₁ to y₃: `x2` is its limbs k + 2 and k + 3, and so on down to `w3`, k − 3 and k − 2.
        @inline(__always)
        mutating func add(
            _ x2: SIMD4<Int32>, _ x1: SIMD4<Int32>, _ x0: SIMD4<Int32>, _ w1: SIMD4<Int32>, _ w2: SIMD4<Int32>, _ w3: SIMD4<Int32>,
            _ y0: SIMD4<Int32>, _ y1: SIMD4<Int32>, _ y2: SIMD4<Int32>, _ y3: SIMD4<Int32>
        ) {
            c0 = bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(c0, x0, y0), w1, y1), w2, y2), w3, y3)
            c1 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(c1, x0, y0), w1, y1), w2, y2), w3, y3)
            c2 = bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(c2, x2, y0), x1, y1), x0, y2), w1, y3)
            c3 = bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(bytes_smlal2_s32(c3, x2, y0), x1, y1), x0, y2), w1, y3)
        }
    }

    /// A number's limbs two before and three before a turn's first column, kept from the turn before. Limbs at odd places come from two loads: a load that spans two
    /// vectors stored a moment ago, as a product's are, waits until both are in the cache, and with them everything before.
    struct Rolling {
        var w2, w3: SIMD4<Int32>

        @unsafe @inline(__always)
        mutating func add(
            to columns: inout Columns, _ x: UnsafePointer<Pair>, _ k: Int, _ y0: SIMD4<Int32>, _ y1: SIMD4<Int32>, _ y2: SIMD4<Int32>, _ y3: SIMD4<Int32>
        ) {
            let x0 = unsafe load(x, k), x2 = unsafe load(x, k &+ 2), w1 = between(w2, x0), x1 = between(x0, x2)
            columns.add(x2, x1, x0, w1, w2, w3, y0, y1, y2, y3)
            (w2, w3) = (x2, x1)
        }

        /// The same for P + 1, written long ago, whose limbs are read where they are.
        @unsafe @inline(__always)
        mutating func addMultiples(
            to columns: inout Columns, _ p: UnsafePointer<Pair>, _ k: Int, _ m0: SIMD4<Int32>, _ m1: SIMD4<Int32>, _ m2: SIMD4<Int32>, _ m3: SIMD4<Int32>
        ) {
            let x0 = unsafe load(p, k), x2 = unsafe load(p, k &+ 2), w1 = unsafe load(p, k &- 1), x1 = unsafe load(p, k &+ 1)
            columns.add(x2, x1, x0, w1, w2, w3, m0, m1, m2, m3)
            (w2, w3) = (x2, x1)
        }
    }

    /// ab/R into `result`, which may be a or b; `p` is P + 1, whose first four limbs are 0. `t` has room for `count` + 8 columns.
    @unsafe @inline(never)
    static func multiply(
        _ a: UnsafePointer<Pair>, _ b: UnsafePointer<Pair>, _ p: UnsafePointer<Pair>, _ t: UnsafeMutablePointer<Column>,
        into result: UnsafeMutablePointer<Pair>
    ) {
        // Unsafe (throughout): limbs 0…`count` + 3 of a, b, and p, and columns 0…`count` + 7.
        for k in 0..<(count &+ 8) {
            unsafe t[k] = .zero
        }
        for k in count..<(count &+ 4) {
            unsafe t[k] = Column(repeating: half)
        }
        for row in Swift.stride(from: 0, to: count, by: 4) {
            let y0 = unsafe both(b, row), y1 = unsafe both(b, row &+ 1), y2 = unsafe both(b, row &+ 2), y3 = unsafe both(b, row &+ 3)
            let a0 = unsafe low(a, 0), a1 = unsafe low(a, 1), a2 = unsafe low(a, 2), a3 = unsafe low(a, 3)
            let t0 = unsafe bytes_smlal_s32(t[0], a0, y0), t1 = unsafe bytes_smlal_s32(bytes_smlal_s32(t[1], a1, y0), a0, y1)
            let t2 = unsafe bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(t[2], a2, y0), a1, y1), a0, y2)
            let t3 = unsafe bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(t[3], a3, y0), a2, y1), a1, y2), a0, y3)
            let (m0, m1, m2, m3, carry) = clearing(t0, t1, t2, t3)
            let a2and3 = unsafe load(a, 2)
            var limbs = unsafe Rolling(w2: a2and3, w3: between(load(a, 0), a2and3)), multiples = Rolling(w2: .zero, w3: .zero)
            for k in Swift.stride(from: 4, to: count &+ 4, by: 4) {
                var columns = unsafe Columns(t, k)
                unsafe limbs.add(to: &columns, a, k, y0, y1, y2, y3)
                unsafe multiples.addMultiples(to: &columns, p, k, m0, m1, m2, m3)
                unsafe columns.store(t, k &- 4)
            }
            unsafe t[0] = bytes_in_register_s64(t[0]) &+ carry
        }
        unsafe reduceColumns(t, into: result)
    }

    /// a²/R into `result`, which may be a: each product of two different limbs once, doubled. `twice` has room for a number.
    @unsafe @inline(never)
    static func square(
        _ a: UnsafePointer<Pair>, _ p: UnsafePointer<Pair>, _ t: UnsafeMutablePointer<Column>, _ twice: UnsafeMutablePointer<Pair>,
        into result: UnsafeMutablePointer<Pair>
    ) {
        // Unsafe (throughout): as in `multiply`.
        for k in 0..<(count &+ 8) {
            unsafe t[k] = .zero
        }
        for k in count..<(count &+ 4) {
            unsafe t[k] = Column(repeating: half)
        }
        for k in Swift.stride(from: 0, to: stride, by: 2) {
            let limbs = unsafe load(a, k)
            unsafe UnsafeMutableRawPointer(twice + k).storeBytes(of: limbs &+ limbs, as: SIMD4<Int32>.self)
        }
        for row in Swift.stride(from: 0, to: count, by: 4) {
            let y0 = unsafe both(a, row), y1 = unsafe both(a, row &+ 1), y2 = unsafe both(a, row &+ 2), y3 = unsafe both(a, row &+ 3)
            // The four limbs' products with each other.
            let d1 = y1 &+ y1, d2 = y2 &+ y2, d3 = y3 &+ y3
            unsafe t[row] = bytes_smlal_s32(t[row], y0, y0)
            unsafe t[row &+ 1] = bytes_smlal_s32(t[row &+ 1], y0, d1)
            unsafe t[row &+ 2] = bytes_smlal_s32(bytes_smlal_s32(t[row &+ 2], y0, d2), y1, y1)
            unsafe t[row &+ 3] = bytes_smlal_s32(bytes_smlal_s32(t[row &+ 3], y0, d3), y1, d2)
            unsafe t[row &+ 4] = bytes_smlal_s32(bytes_smlal_s32(t[row &+ 4], y1, d3), y2, y2)
            unsafe t[row &+ 5] = bytes_smlal_s32(t[row &+ 5], y2, d3)
            unsafe t[row &+ 6] = bytes_smlal_s32(t[row &+ 6], y3, y3)
            let (m0, m1, m2, m3, carry) = unsafe clearing(t[0], t[1], t[2], t[3])
            var multiples = Rolling(w2: .zero, w3: .zero)
            for k in Swift.stride(from: 4, to: row &+ 4, by: 4) {
                var columns = unsafe Columns(t, k)
                unsafe multiples.addMultiples(to: &columns, p, k, m0, m1, m2, m3)
                unsafe columns.store(t, k &- 4)
            }
            // And with the limbs above them, twice: the first four of those with fewer than four.
            let limbs45 = unsafe load(twice, row &+ 4), limbs67 = unsafe load(twice, row &+ 6), limbs56 = between(limbs45, limbs67)
            var columns = unsafe Columns(t, row &+ 4)
            columns.c0 = bytes_smlal_s32(columns.c0, limbs45, y0)
            columns.c1 = bytes_smlal_s32(bytes_smlal2_s32(columns.c1, limbs45, y0), limbs45, y1)
            columns.c2 = bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(columns.c2, limbs67, y0), limbs56, y1), limbs45, y2)
            columns.c3 = bytes_smlal_s32(bytes_smlal_s32(bytes_smlal_s32(bytes_smlal2_s32(columns.c3, limbs67, y0), limbs67, y1), limbs56, y2), limbs45, y3)
            unsafe multiples.addMultiples(to: &columns, p, row &+ 4, m0, m1, m2, m3)
            unsafe columns.store(t, row)
            var limbs = Rolling(w2: limbs67, w3: limbs56)
            for k in Swift.stride(from: row &+ 8, to: count &+ 4, by: 4) {
                var columns = unsafe Columns(t, k)
                unsafe limbs.add(to: &columns, twice, k, y0, y1, y2, y3)
                unsafe multiples.addMultiples(to: &columns, p, k, m0, m1, m2, m3)
                unsafe columns.store(t, k &- 4)
            }
            unsafe t[0] = bytes_in_register_s64(t[0]) &+ carry
        }
        unsafe reduceColumns(t, into: result)
    }

    /// Columns 0 to `count` − 1, whose value is that of a number, to its limbs.
    ///
    /// The carries run in four chains at once, a quarter of the columns each. What a chain carries out goes into the next one's first limb, and what that carries then, at most
    /// 2⁸, stays in the limb after it.
    @unsafe @inline(__always)
    static func reduceColumns(_ t: UnsafeMutablePointer<Column>, into result: UnsafeMutablePointer<Pair>) {
        // Unsafe (throughout): columns and limbs 0…`count` − 1.
        let quarter = count / 4
        var carries = InlineArray<4, Column>(repeating: .zero)
        for chain in 0..<4 {
            var value = unsafe t[chain &* quarter]
            for k in (chain &* quarter &+ 1)..<(chain &* quarter &+ quarter) {
                value = unsafe carried(into: t[k], from: value)
                unsafe t[k] = value
            }
            carries[chain] = carried(into: .zero, from: value)
        }
        let low = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: mask)), halves = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: half))
        var later = InlineArray<4, Column>(repeating: .zero)
        for chain in 1..<4 {
            let limb = unsafe (t[chain &* quarter] & Column(repeating: mask)) &+ carries[chain &- 1]
            later[chain] = carried(into: .zero, from: limb)
            unsafe t[chain &* quarter] = limb
        }
        for k in Swift.stride(from: 0, to: count, by: 2) {
            let limbs = unsafe bytes_uzp1_s64_words(t[k], t[k &+ 1])
            unsafe UnsafeMutableRawPointer(result + k).storeBytes(of: (limbs & low) &- halves, as: SIMD4<Int32>.self)
        }
        // (Whole vectors, as the next product reads them.)
        for chain in 1..<4 {
            let limb = chain &* quarter &+ 1, pair = unsafe UnsafeMutableRawPointer(result + (limb & ~1))
            let small = Pair(truncatingIfNeeded: later[chain]), limbs = unsafe pair.loadUnaligned(as: SIMD4<Int32>.self)
            unsafe pair.storeBytes(of: limbs &+ (limb & 1 == 0 ? SIMD4(lowHalf: small, highHalf: .zero) : SIMD4(lowHalf: .zero, highHalf: small)), as: SIMD4<Int32>.self)
        }
    }

    /// `new` where `mask` is all ones, `old` where it's 0.
    @inline(__always)
    private static func pick(_ new: SIMD4<Int32>, _ old: SIMD4<Int32>, _ mask: SIMD4<Int32>) -> SIMD4<Int32> { old ^ ((old ^ new) & mask) }

    /// Entry `first` of a table of 32 numbers for the p lane, and `second` for the q lane, into `entry`: every entry read, and kept or not by a mask.
    @unsafe @inline(never)
    static func readTable(_ table: UnsafePointer<Pair>, _ first: Int32, _ second: Int32, into entry: UnsafeMutablePointer<Pair>) {
        let wanted = SIMD4<Int32>(first, second, first, second)
        for limb in Swift.stride(from: 0, to: count, by: 8) {
            // Unsafe (throughout): limbs `limb`…`limb` + 7 of each entry and of the result: `count` is a multiple of 4, and a number has four more.
            var a = SIMD4<Int32>.zero, b = a, c = a, d = a
            for index in 0..<32 {
                let keep = bytes_in_register_s32(bytes_cmeq_s32(SIMD4(repeating: Int32(truncatingIfNeeded: index)), wanted)), row = unsafe table + (index &* stride &+ limb)
                a = unsafe pick(load(row, 0), a, keep)
                b = unsafe pick(load(row, 2), b, keep)
                c = unsafe pick(load(row, 4), c, keep)
                d = unsafe pick(load(row, 6), d, keep)
            }
            let result = unsafe UnsafeMutableRawPointer(entry + limb)
            unsafe result.storeBytes(of: a, as: SIMD4<Int32>.self)
            unsafe result.storeBytes(of: b, toByteOffset: 16, as: SIMD4<Int32>.self)
            unsafe result.storeBytes(of: c, toByteOffset: 32, as: SIMD4<Int32>.self)
            unsafe result.storeBytes(of: d, toByteOffset: 48, as: SIMD4<Int32>.self)
        }
    }

    // MARK: In and out of lanes

    /// `value`'s limbs for lane `lane` of `pairs`, from `words` words of 64 bits: limbs of 0 to 2^bits − 1, and 2^bits taken off those of half that or more for one more in
    /// the next.
    @unsafe @inline(__always)
    static func split(_ value: borrowing Value, _ words: Int, into pairs: UnsafeMutablePointer<Pair>, lane: Int) {
        var carry: Int64 = 0
        for k in 0..<count {
            // (Past the words it's 0. The places are public.)
            let bit = k &* bits, word = bit &>> 6, shift = UInt64(bit & 63)
            var limb = word < words ? value[word] &>> shift : 0
            if shift &+ UInt64(bits) > 64, word &+ 1 < words {
                limb |= value[word &+ 1] &<< (64 &- shift)
            }
            let digit = Int64(truncatingIfNeeded: limb) & mask &+ carry
            carry = (digit &+ (1 &<< Int64(bits &- 1))) &>> Int64(bits)
            // Unsafe: limb k of `count`.
            unsafe pairs[k][lane] = Int32(truncatingIfNeeded: digit &- carry &<< Int64(bits))
        }
    }

    /// The number in lane `lane` of `pairs`, which isn't negative, in `words` words.
    @unsafe @inline(__always)
    static func join(_ pairs: UnsafePointer<Pair>, lane: Int, _ words: Int, into value: inout Value) {
        for index in 0..<words {
            value[index] = 0
        }
        var carry: Int64 = 0
        for k in 0..<count {
            // Unsafe: limb k of `count`.
            let digit = unsafe Int64(pairs[k][lane]) &+ carry
            carry = digit &>> Int64(bits)
            let limb = UInt64(bitPattern: digit & mask), bit = k &* bits, word = bit &>> 6, shift = UInt64(bit & 63)
            if word < words {
                value[word] |= limb &<< shift
            }
            if shift &+ UInt64(bits) > 64, word &+ 1 < words {
                value[word &+ 1] |= limb &>> (64 &- shift)
            }
        }
    }

    // MARK: The exponentiations

    /// base^exponent modulo each multiple P, for the bases (below 2^(64 · `words`)) in `p.base` and `q.base`, into them (`words` + 2 words): fixed windows of 5 bits over all 64 · `words` bits of the
    /// exponents, every entry of the table read for each.
    static func powers(_ p: inout RSALaneModulus, _ q: inout RSALaneModulus, words: Int) {
        // (Vectors, for their alignment: 42 of them have room for the longest number, 80 pairs and the 4 after it.)
        // The first rows: P + 1, R² modulo them, the power, a table's entry, 1, a square's doubled limbs, and the columns in the last three.
        typealias Number = InlineArray<42, SIMD4<Int32>>
        var head = InlineArray<9, Number>(repeating: Number(repeating: .zero)), entries = InlineArray<32, Number>(repeating: Number(repeating: .zero))
        var headSpan = head.mutableSpan, entriesSpan = entries.mutableSpan
        // Unsafe (throughout): the numbers above as one buffer of pairs each, inside the closures only. Every row is 84 pairs, and the table's are `stride` apart.
        headSpan.withUnsafeMutableBufferPointer { headBuffer in
            entriesSpan.withUnsafeMutableBufferPointer { entriesBuffer in
                // (The memory is pairs and columns until the closures end, and numbers again then: every type is trivial, and zeros are a value of each.)
                let headMemory = unsafe UnsafeMutableRawPointer(headBuffer.baseAddress.unsafelyUnwrapped)
                let tableMemory = unsafe UnsafeMutableRawPointer(entriesBuffer.baseAddress.unsafelyUnwrapped)
                let rows = unsafe headMemory.bindMemory(to: Pair.self, capacity: 6 * 84)
                let table = unsafe tableMemory.bindMemory(to: Pair.self, capacity: 32 * 84)
                defer {
                    unsafe headMemory.bindMemory(to: Number.self, capacity: 9)
                    unsafe tableMemory.bindMemory(to: Number.self, capacity: 32)
                }
                @inline(__always) func row(_ index: Int) -> UnsafeMutablePointer<Pair> { unsafe rows + 84 &* index }
                let multiple = unsafe row(0), r2 = unsafe row(1), power = unsafe row(2), entry = unsafe row(3)
                let one = unsafe row(4), twice = unsafe row(5)
                let t = unsafe (headMemory + 6 * 84 * MemoryLayout<Pair>.stride).bindMemory(to: Column.self, capacity: 3 * 42)
                unsafe split(p.multiple, words &+ 2, into: multiple, lane: 0)
                unsafe split(q.multiple, words &+ 2, into: multiple, lane: 1)
                unsafe split(p.toMontgomery, words, into: r2, lane: 0)
                unsafe split(q.toMontgomery, words, into: r2, lane: 1)
                unsafe split(p.base, words, into: power, lane: 0)
                unsafe split(q.base, words, into: power, lane: 1)
                unsafe one[0] = Pair(1, 1)
                unsafe multiply(r2, one, multiple, t, into: table)
                unsafe multiply(power, r2, multiple, t, into: table + stride)
                for index in Swift.stride(from: 2, to: 32, by: 2) {
                    unsafe square(table + (index / 2) &* stride, multiple, t, twice, into: table + index &* stride)
                    unsafe multiply(table + index &* stride, table + stride, multiple, t, into: table + (index &+ 1) &* stride)
                }
                let exponentBits = 64 &* words, dp = p.exponent.span, dq = q.exponent.span
                @inline(__always) func digit(_ index: Int, _ exponent: Span<UInt64>) -> Int32 { RSALaneModulus.digit(index, of: exponent, exponentBits) }
                var window = (exponentBits &+ 4) / 5 &- 1
                unsafe readTable(table, digit(window, dp), digit(window, dq), into: power)
                while window > 0 {
                    window &-= 1
                    for _ in 0..<5 {
                        unsafe square(power, multiple, t, twice, into: power)
                    }
                    unsafe readTable(table, digit(window, dp), digit(window, dq), into: entry)
                    unsafe multiply(power, entry, multiple, t, into: power)
                }
                unsafe multiply(power, one, multiple, t, into: power)
                unsafe join(power, lane: 0, words &+ 2, into: &p.base)
                unsafe join(power, lane: 1, words &+ 2, into: &q.base)
                unsafe secureZero(UnsafeMutableRawBufferPointer(headBuffer))
                unsafe secureZero(UnsafeMutableRawBufferPointer(entriesBuffer))
            }
        }
    }
}

/// One product or square of the lanes on limbs as they are, for the tests: `count` + 4 pairs of each number, p's limb first, and the last four zeros.
package enum RSALaneProducts {
    @inline(never)
    package static func product(_ count: Int, _ a: [SIMD4<Int32>], _ b: [SIMD4<Int32>]?, multiple: [SIMD4<Int32>]) -> [SIMD4<Int32>] {
        switch count {
        case 40: product(RSALanes<40, 29>.self, a, b, multiple)
        case 60: product(RSALanes<60, 28>.self, a, b, multiple)
        default: product(RSALanes<80, 28>.self, a, b, multiple)
        }
    }

    private static func product<let count: Int, let bits: Int>(
        _: RSALanes<count, bits>.Type, _ a: [SIMD4<Int32>], _ b: [SIMD4<Int32>]?, _ multiple: [SIMD4<Int32>]
    ) -> [SIMD4<Int32>] {
        typealias Lanes = RSALanes<count, bits>
        precondition([a.count, b?.count ?? a.count, multiple.count].allSatisfy { $0 == Lanes.stride / 2 })
        var a = a, twice = a
        let b = b ?? a, isSquare = b == a
        var t = [Lanes.Column](repeating: .zero, count: count + 8)
        // Unsafe (all): the arrays' memory as pairs, `stride` of each, and the columns; valid inside the closures.
        a.withUnsafeMutableBytes { a in b.withUnsafeBytes { b in multiple.withUnsafeBytes { multiple in twice.withUnsafeMutableBytes { twice in t.withUnsafeMutableBufferPointer { t in
            unsafe a.withMemoryRebound(to: Lanes.Pair.self) { a in unsafe b.withMemoryRebound(to: Lanes.Pair.self) { b in
                unsafe multiple.withMemoryRebound(to: Lanes.Pair.self) { multiple in unsafe twice.withMemoryRebound(to: Lanes.Pair.self) { twice in
                    if isSquare {
                        unsafe Lanes.square(a.baseAddress!, multiple.baseAddress!, t.baseAddress!, twice.baseAddress!, into: a.baseAddress!)
                    } else {
                        unsafe Lanes.multiply(a.baseAddress!, b.baseAddress!, multiple.baseAddress!, t.baseAddress!, into: a.baseAddress!)
                    }
                } }
            } }
        } } } } }
        return a
    }
}

/// One prime's side of `RSALanes.powers`.
struct RSALaneModulus {
    typealias Value = InlineArray<64, UInt64>
    /// P + 1, the multiple of the prime that's −1 modulo 2^(4 · bits) and one more; R² = 2^(2 · bits · count) modulo the prime; the base, and then its power.
    var multiple, toMontgomery, base: Value
    var exponent: InlineArray<32, UInt64>

    /// Window `index` of 5 bits of an exponent (past `bits`, zeros).
    @inline(__always)
    static func digit(_ index: Int, of exponent: Span<UInt64>, _ bits: Int) -> Int32 {
        var digit: UInt64 = 0
        for offset in 0..<5 where index &* 5 &+ offset < bits {
            let position = index &* 5 &+ offset
            digit |= ((exponent[position &>> 6] &>> UInt64(position & 63)) & 1) &<< UInt64(offset)
        }
        return Int32(truncatingIfNeeded: digit)
    }

    mutating func wipe() {
        secureZero(&multiple)
        secureZero(&toMontgomery)
        secureZero(&exponent)
        secureZero(&base)
    }
}
#endif
