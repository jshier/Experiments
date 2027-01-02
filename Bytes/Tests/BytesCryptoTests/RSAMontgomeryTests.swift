import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing

// RSA's Montgomery products (`RSAModulus.multiply`, `square`, `reduce`, in blocks of four limbs) against the product
// scanning they replaced (kept below as the reference) and against plain big-number arithmetic (a·b ≡ r·R mod n), for
// every limb count, moduli with all-ones and single-bit top limbs, moduli padded into a larger limb count, and
// operands 0, 1, n − 1, all-ones limbs, and random ones; then the public operation at the same moduli.

/// A modulus for the products: its size in bits, the kind of its top significant limb, and the limb count it runs in.
struct MontgomeryCase: Sendable, CustomTestStringConvertible {
    let bits: Int
    let top: Top
    enum Top: Sendable { case random, allOnes, one }

    var testDescription: String { "\(bits) bits, top limb \(top)" }

    /// The limb count `RSA.PublicKey` gives a modulus of `bits` bits.
    var limbCount: Int {
        let needed = (bits + 63) / 64
        return [16, 24, 32, 48, 64].first { needed <= $0 }!
    }

    /// n: odd; with `top`, its top significant limb random (its top bit set at `bits`), all ones, or 1.
    func modulus(_ generator: inout SplitMix64) -> [UInt64] {
        let significant = (bits + 63) / 64
        var n = (0..<limbCount).map { $0 < significant ? generator.next() : 0 }
        n[0] |= 1
        switch top {
        case .random:
            let topBits = UInt64(bits - 64 * (significant - 1))
            let mask = UInt64.max >> (64 - topBits)
            n[significant - 1] = n[significant - 1] & mask | 1 << (topBits - 1)
        case .allOnes: n[significant - 1] = .max
        case .one: n[significant - 1] = 1
        }
        return n
    }

    /// The sizes: each limb count's own, and moduli padded into the next (1088 and 1280 bits in 24 limbs, 2049 and
    /// 2560 in 48, 3584 in 64), with each kind of top limb.
    static let all: [Self] = [1024, 1088, 1280, 1536, 2048, 2049, 2560, 3072, 3584, 4096].flatMap { bits in
        [Self(bits: bits, top: .random), Self(bits: bits, top: .allOnes), Self(bits: bits, top: .one)]
    }
}

/// Operands below n: 0, 1, n − 1, all-ones limbs (n − 1's top limb), and random ones.
func montgomeryOperands(_ n: [UInt64], random count: Int, _ generator: inout SplitMix64) -> [[UInt64]] {
    let significant = n.lastIndex { $0 != 0 }! + 1
    var one = [UInt64](repeating: 0, count: n.count)
    one[0] = 1
    var nMinusOne = n
    nMinusOne[0] -= 1
    var ones = [UInt64](repeating: 0, count: n.count)
    for index in 0..<significant { ones[index] = .max }
    ones[significant - 1] = n[significant - 1] - 1
    var operands = [[UInt64](repeating: 0, count: n.count), one, nMinusOne, ones]
    for _ in 0..<count {
        var value = (0..<n.count).map { $0 < significant ? generator.next() : 0 }
        value[significant - 1] %= n[significant - 1]
        operands.append(value)
    }
    return operands
}

@Suite struct RSAMontgomeryTests {
    @Test(arguments: MontgomeryCase.all)
    func products(_ modulusCase: MontgomeryCase) {
        Self.products(modulusCase, random: 4, bigNumberChecks: 2)
    }

    static func products(_ modulusCase: MontgomeryCase, random: Int, bigNumberChecks: Int) {
        switch modulusCase.limbCount {
        case 16: check(InlineArray<16, UInt64>.self, modulusCase, random: random, bigNumberChecks: bigNumberChecks)
        case 24: check(InlineArray<24, UInt64>.self, modulusCase, random: random, bigNumberChecks: bigNumberChecks)
        case 32: check(InlineArray<32, UInt64>.self, modulusCase, random: random, bigNumberChecks: bigNumberChecks)
        case 48: check(InlineArray<48, UInt64>.self, modulusCase, random: random, bigNumberChecks: bigNumberChecks)
        default: check(InlineArray<64, UInt64>.self, modulusCase, random: random, bigNumberChecks: bigNumberChecks)
        }
    }

    /// Every pair of operands multiplied, each squared and reduced, against the reference; the first
    /// `bigNumberChecks` pairs (and each operand's square and reduction) against the big-number congruence too.
    static func check<let L: Int>(_: InlineArray<L, UInt64>.Type, _ modulusCase: MontgomeryCase, random: Int, bigNumberChecks: Int) {
        var generator = SplitMix64(seed: UInt64(modulusCase.bits) << 8 | UInt64(L))
        let n = modulusCase.modulus(&generator)
        let inverse = RSALimbs.negativeInverse(n[0])
        let operands = montgomeryOperands(n, random: random, &generator)
        var reference = [UInt64](repeating: 0, count: L), q = [UInt64](repeating: 0, count: L)
        var checked = 0
        for (index, a) in operands.enumerated() {
            for b in operands[index...] {
                let result = RSALimbs.montgomery(.multiply, a, b, modulus: n, inPlace: false)
                ProductScanning<L>.multiply(a, b, n, inverse, &q, into: &reference)
                #expect(result == reference, "\(modulusCase): a·b")
                if checked < bigNumberChecks, index >= 4 || b == operands.last! {
                    #expect(BigNumber.isMontgomeryProduct(result, of: a, b, n), "\(modulusCase): a·b·R⁻¹")
                    checked += 1
                }
                // In place, as the exponentiation runs it.
                #expect(RSALimbs.montgomery(.multiply, a, b, modulus: n, inPlace: true) == reference)
            }
            let empty = [UInt64](repeating: 0, count: L)
            var result = RSALimbs.montgomery(.square, a, empty, modulus: n, inPlace: false)
            ProductScanning<L>.square(a, n, inverse, &q, into: &reference)
            #expect(result == reference, "\(modulusCase): a²")
            #expect(RSALimbs.montgomery(.square, a, empty, modulus: n, inPlace: true) == reference)
            // The four edge operands, then `bigNumberChecks` random ones (`.max` in the bulk run: no `4 +`).
            let bigNumberChecked = index - 4 < bigNumberChecks
            if bigNumberChecked {
                #expect(BigNumber.isMontgomeryProduct(result, of: a, a, n), "\(modulusCase): a²·R⁻¹")
            }
            result = RSALimbs.montgomery(.reduce, a, empty, modulus: n, inPlace: false)
            ProductScanning<L>.reduce(a, n, inverse, &q, into: &reference)
            #expect(result == reference, "\(modulusCase): a·R⁻¹")
            #expect(RSALimbs.montgomery(.reduce, a, empty, modulus: n, inPlace: true) == reference)
            var one = [UInt64](repeating: 0, count: L)
            one[0] = 1
            if bigNumberChecked {
                #expect(BigNumber.isMontgomeryProduct(result, of: a, one, n), "\(modulusCase): a·R⁻¹")
            }
        }
    }

    /// The products as signing runs them: `withinLimbs` over operands of any value the limbs hold (every limb all ones,
    /// n, n + 1, the values just above n's limbs' half, random), congruent to the product of the
    /// operands' remainders; then `constantTime`, which gives `variableTime`'s values.
    @Test(arguments: MontgomeryCase.all)
    func productsOfUnreducedOperands(_ modulusCase: MontgomeryCase) {
        var generator = SplitMix64(seed: UInt64(modulusCase.bits) << 8 | 0x77)
        let n = modulusCase.modulus(&generator)
        let count = n.count, empty = [UInt64](repeating: 0, count: count)
        var one = empty
        one[0] = 1
        let ones = [UInt64](repeating: .max, count: count)
        // n + 1: n is odd, so only a lowest limb of all ones would carry.
        var above = n
        above[0] &+= n[0] == .max ? 0 : 1
        let operands = [ones, n, above, empty, one] + (0..<2).map { _ in (0..<count).map { _ in generator.next() } }
        let remainders = operands.map { BigNumber.remainder($0, n) }
        for (index, a) in operands.enumerated() {
            for (product, other) in [(RSALimbs.Product.multiply, index), (.multiply, operands.count - 1), (.square, index), (.reduce, index)] {
                let result = RSALimbs.montgomery(product, a, operands[other], modulus: n, inPlace: index & 1 == 0, finish: .withinLimbs)
                let expected = RSALimbs.montgomery(product, remainders[index], remainders[other], modulus: n, inPlace: false)
                #expect(BigNumber.remainder(result, n) == expected, "\(modulusCase): \(product) of operands \(index) and \(other)")
            }
        }
        for a in montgomeryOperands(n, random: 2, &generator) {
            for product in [RSALimbs.Product.multiply, .square, .reduce] {
                #expect(RSALimbs.montgomery(product, a, a, modulus: n, inPlace: true, finish: .constantTime)
                    == RSALimbs.montgomery(product, a, a, modulus: n, inPlace: false), "\(modulusCase): \(product)")
            }
        }
    }

    /// The public operation at the same moduli (those a key accepts: a top limb of 1 at 1024 bits is 961): (n − 1)^e =
    /// n − 1 and 1^e = 1 for odd e, and s³ mod n against the big numbers for random s.
    @Test(arguments: MontgomeryCase.all.filter { $0.bits > 1024 || $0.top != .one })
    func publicOperation(_ modulusCase: MontgomeryCase) throws {
        var generator = SplitMix64(seed: UInt64(modulusCase.bits) << 8 | 0x33)
        let n = modulusCase.modulus(&generator)
        let significant = n.lastIndex { $0 != 0 }! + 1
        let bits = 64 * significant - n[significant - 1].leadingZeroBitCount
        let byteCount = (bits + 7) / 8
        let bytes = RSATests.bigEndian(n, count: byteCount)
        for exponent: [UInt8] in [[1, 0, 1], [3]] {
            let key = try RSA.PublicKey(modulus: bytes.span.bytes, publicExponent: exponent.span.bytes)
            #expect(key.limbCount == modulusCase.limbCount)
            var nMinusOne = n
            nMinusOne[0] -= 1
            let edge = RSATests.bigEndian(nMinusOne, count: byteCount)
            #expect(key.publicOperation(edge.span.bytes) == edge, "\(modulusCase): (n − 1)^e")
            let one = RSATests.bigEndian([1], count: byteCount)
            #expect(key.publicOperation(one.span.bytes) == one)
            #expect(key.publicOperation(bytes.span.bytes) == nil, "n itself isn't below n")
        }
        let key = try RSA.PublicKey(modulus: bytes.span.bytes, publicExponent: [UInt8]([3]).span.bytes)
        for s in montgomeryOperands(Array(n[..<significant]), random: 3, &generator).dropFirst(4) {
            let cube = BigNumber.remainder(BigNumber.product(BigNumber.product(s, s), s), n)
            let value = RSATests.bigEndian(s, count: byteCount)
            #expect(key.publicOperation(value.span.bytes) == RSATests.bigEndian(cube, count: byteCount), "\(modulusCase): s³")
        }
    }
}

/// The public operation at structured moduli with signatures aimed at `toMontgomery`'s rare paths (the 2026-12-21
/// review's generator): sizes for each limb count, with m rounded up to a multiple of 4 in the division.
@Suite struct RSAHostileModulusTests {
    @Test(arguments: [1024, 1100, 2049, 3073, 4096])
    func publicOperation(_ bits: Int) throws {
        try HostileRSA.checkPublicOperation(bits: bits, moduli: 6, exponents: [3])
    }

    /// The keys that are apart, `RSA.LargePublicKey`: the smallest and the largest. (A modulus each, as the reference takes seconds for more: the bulk set has them.)
    @Test(arguments: [4097, 8192])
    func largePublicOperation(_ bits: Int) throws {
        try HostileRSA.checkPublicOperation(bits: bits, moduli: 1, exponents: [3])
    }
}

/// More random operands at every modulus, each product checked against the big numbers; the hostile moduli and
/// signatures at 32 sizes, several random moduli each, three exponents, and every product at each modulus.
@Suite(.bulk) struct RSAMontgomeryBulkTests {
    @Test(arguments: MontgomeryCase.all)
    func products(_ modulusCase: MontgomeryCase) {
        RSAMontgomeryTests.products(modulusCase, random: 24, bigNumberChecks: .max)
    }

    static let hostileSizes: [Int] = {
        var generator = SplitMix64(seed: 0xC0FFEE)
        var sizes = [1024, 1025, 1087, 1088, 1089, 1536, 1537, 2047, 2048, 2049, 2111, 3071, 3072, 3073, 4095, 4096]
        for _ in 0..<16 { sizes.append(1024 + Int(generator.next() % 3073)) }
        return sizes
    }()

    @Test(arguments: hostileSizes + [4097, 4160, 4161, 4353, 6144, 6145, 8129, 8191, 8192])
    func hostilePublicOperation(_ bits: Int) throws {
        try HostileRSA.checkPublicOperation(bits: bits, moduli: 9, exponents: [3, 65537, 0x8000_0000_0001_0001])
    }

    @Test(arguments: hostileSizes)
    func hostileProducts(_ bits: Int) {
        var generator = SplitMix64(seed: UInt64(bits) * 104_729)
        for pattern in 0..<9 {
            let n = HostileRSA.modulus(bits: bits, pattern: pattern, &generator)
            let significant = n.lastIndex { $0 != 0 }! + 1
            var nMinusOne = n
            nMinusOne[0] -= 1
            var ones = n.map { $0 == 0 ? 0 : UInt64.max }
            ones[significant - 1] = n[significant - 1] - 1
            var operands = [nMinusOne, [UInt64](repeating: 0, count: n.count), ones]
            for _ in 0..<5 { operands.append(HostileRSA.randomBelow(n, &generator)) }
            for a in operands {
                for b in operands {
                    let expected = HostileRSA.reference(.multiply, a, b, n)
                    #expect(RSALimbs.montgomery(.multiply, a, b, modulus: n, inPlace: false) == expected, "\(bits) bits, modulus \(pattern): a·b")
                    #expect(RSALimbs.montgomery(.multiply, a, b, modulus: n, inPlace: true) == expected)
                }
                for product in [RSALimbs.Product.square, .reduce] {
                    let expected = HostileRSA.reference(product, a, a, n)
                    #expect(RSALimbs.montgomery(product, a, a, modulus: n, inPlace: false) == expected, "\(bits) bits, modulus \(pattern): \(product)")
                    #expect(RSALimbs.montgomery(product, a, a, modulus: n, inPlace: true) == expected)
                }
            }
            let a = operands[operands.count - 1], b = operands[operands.count - 2]
            #expect(BigNumber.isMontgomeryProduct(RSALimbs.montgomery(.multiply, a, b, modulus: n, inPlace: false), of: a, b, n))
            #expect(BigNumber.isMontgomeryProduct(RSALimbs.montgomery(.square, a, a, modulus: n, inPlace: true), of: a, a, n))
        }
    }
}

/// Moduli whose normalized form n′ (shifted so its top bit is set) is structured, and signatures aimed at the first
/// step of `toMontgomery`'s division, from the 2026-12-21 review: x′ = q·(d·2⁶⁴ + d₂)·2^(64(m−3)) for q of 1, 2,
/// random, and near 2⁶⁴ − 1 (the add-back whenever n′'s lower limbs aren't 0; top = d), shifted back by the
/// normalization, and n − k.
enum HostileRSA {
    static func limbCount(bits: Int) -> Int {
        let needed = (bits + 63) / 64
        return [16, 24, 32, 48, 64, 128].first { needed <= $0 }!
    }

    /// R² mod n, R = 2^(64 · n.count), by the big numbers.
    static func rSquared(_ n: [UInt64]) -> [UInt64] {
        BigNumber.remainder([UInt64](repeating: 0, count: 2 * n.count) + [1], n)
    }

    /// s^e mod n by the reference, the old product scanning: s·R as s·R²·R⁻¹, the power, then its reduction.
    static func power(_ s: [UInt64], _ e: UInt64, _ n: [UInt64], rSquared: [UInt64]) -> [UInt64] {
        let sR = reference(.multiply, s, rSquared, n)
        var accumulator = sR
        var bit = 62 - e.leadingZeroBitCount
        while bit >= 0 {
            accumulator = reference(.square, accumulator, accumulator, n)
            if (e >> UInt64(bit)) & 1 == 1 { accumulator = reference(.multiply, accumulator, sR, n) }
            bit -= 1
        }
        return reference(.reduce, accumulator, accumulator, n)
    }

    /// `product` by the old product scanning, at n's limb count.
    static func reference(_ product: RSALimbs.Product, _ a: [UInt64], _ b: [UInt64], _ n: [UInt64]) -> [UInt64] {
        func run<let L: Int>(_: InlineArray<L, UInt64>.Type) -> [UInt64] {
            let inverse = RSALimbs.negativeInverse(n[0])
            var q = [UInt64](repeating: 0, count: L), result = [UInt64](repeating: 0, count: L)
            switch product {
            case .multiply: ProductScanning<L>.multiply(a, b, n, inverse, &q, into: &result)
            case .square: ProductScanning<L>.square(a, n, inverse, &q, into: &result)
            case .reduce: ProductScanning<L>.reduce(a, n, inverse, &q, into: &result)
            }
            return result
        }
        return switch n.count {
        case 16: run(InlineArray<16, UInt64>.self)
        case 24: run(InlineArray<24, UInt64>.self)
        case 32: run(InlineArray<32, UInt64>.self)
        case 48: run(InlineArray<48, UInt64>.self)
        case 64: run(InlineArray<64, UInt64>.self)
        default: run(InlineArray<128, UInt64>.self)
        }
    }

    static func shiftRight(_ x: [UInt64], _ shift: Int) -> [UInt64] {
        guard shift > 0 else { return x }
        return x.indices.map { x[$0] >> UInt64(shift) | ($0 + 1 < x.count ? x[$0 + 1] << UInt64(64 - shift) : 0) }
    }

    static func shiftLeft(_ x: [UInt64], _ shift: Int) -> [UInt64] {
        guard shift > 0 else { return x }
        return x.indices.map { x[$0] << UInt64(shift) | ($0 > 0 ? x[$0 - 1] >> UInt64(64 - shift) : 0) }
    }

    static func bytes(_ x: [UInt64], bits: Int) -> [UInt8] { RSATests.bigEndian(x, count: (bits + 7) / 8) }

    /// A modulus of `bits` bits in its limb count, odd, its normalized form n′ by `pattern`: random (0 and from 6 on),
    /// the lower limbs all ones (1), d₂ all ones under a small d (2), an all-ones top limb (3), a single-bit top limb
    /// (4), the lower limbs tiny (5).
    static func modulus(bits: Int, pattern: Int, _ generator: inout SplitMix64) -> [UInt64] {
        let m = (bits + 63) / 64, shift = 64 * m - bits
        var normalized = [UInt64](repeating: 0, count: limbCount(bits: bits))
        for index in 0..<m { normalized[index] = generator.next() }
        switch pattern {
        case 1: for index in 0..<(m - 2) { normalized[index] = .max }
        case 2:
            normalized[m - 2] = .max
            normalized[m - 1] = 1 << 63 | generator.next() & 0xFF
        case 3: normalized[m - 1] = .max
        case 4: normalized[m - 1] = 1 << 63
        case 5:
            for index in 0..<(m - 2) { normalized[index] = 0 }
            normalized[0] = 1
        default: break
        }
        normalized[m - 1] |= 1 << 63
        // n = n′ >> shift is odd: bit `shift` of n′ set, the bits below it clear.
        normalized[0] = normalized[0] & ~((UInt64(1) << UInt64(shift + 1)) &- 1) | UInt64(1) << UInt64(shift)
        return shiftRight(normalized, shift)
    }

    static func randomBelow(_ n: [UInt64], _ generator: inout SplitMix64) -> [UInt64] {
        let significant = n.lastIndex { $0 != 0 }! + 1
        var value = n.indices.map { $0 < significant ? generator.next() : 0 }
        value[significant - 1] %= n[significant - 1]
        return value
    }

    /// The signatures below n aimed at the division's first step, n − k, a top limb of n's minus one over zeros and
    /// over all ones, and two random ones.
    static func signatures(_ n: [UInt64], bits: Int, _ generator: inout SplitMix64) -> [[UInt64]] {
        let m = (bits + 63) / 64, shift = 64 * m - bits
        let normalized = shiftLeft(n, shift)
        let d = normalized[m - 1], d2 = normalized[m - 2]
        var signatures: [[UInt64]] = []
        for q in [1, 2, generator.next(), generator.next() >> 1, .max, .max - 1, .max - generator.next() % 1000] {
            // q·(d·2⁶⁴ + d₂), three limbs, at limb m − 3 of x′.
            let (h1, l1) = q.multipliedFullWidth(by: d2)
            let (h2, l2) = q.multipliedFullWidth(by: d)
            let (middle, carried) = h1.addingReportingOverflow(l2)
            var shifted = [UInt64](repeating: 0, count: n.count)
            shifted[m - 3] = l1
            shifted[m - 2] = middle
            shifted[m - 1] = h2 + (carried ? 1 : 0)
            let x = shiftRight(shifted, shift)
            if BigNumber.isBelow(x, n) { signatures.append(x) }
        }
        for k: UInt64 in [1, 2, 3, 0x1_0000] {
            var x = n
            var borrow = k
            for index in x.indices where borrow != 0 {
                let (value, overflow) = x[index].subtractingReportingOverflow(borrow)
                x[index] = value
                borrow = overflow ? 1 : 0
            }
            signatures.append(x)
        }
        var x = [UInt64](repeating: 0, count: n.count)
        x[m - 1] = n[m - 1] - 1
        signatures.append(x)
        for index in 0..<(m - 1) { x[index] = .max }
        signatures.append(x)
        for _ in 0..<2 { signatures.append(randomBelow(n, &generator)) }
        return signatures
    }

    /// The public operation at `moduli` moduli of `bits` bits (the patterns of ``modulus(bits:pattern:_:)``) for
    /// every signature and exponent, against ``power(_:_:_:rSquared:)``.
    static func checkPublicOperation(bits: Int, moduli: Int, exponents: [UInt64]) throws {
        var generator = SplitMix64(seed: UInt64(bits) * 7919)
        for pattern in 0..<moduli {
            let n = modulus(bits: bits, pattern: pattern, &generator)
            let significant = n.lastIndex { $0 != 0 }! + 1
            #expect(64 * significant - n[significant - 1].leadingZeroBitCount == bits)
            let modulusBytes = bytes(n, bits: bits), r2 = rSquared(n)
            for e in exponents {
                let exponent = bytes([e], bits: 64 - e.leadingZeroBitCount)
                // (Made once: a key for each size there is.)
                let raise: (RawSpan) -> [UInt8]?
                if bits > RSA.PublicKey.maximumModulusBitCount {
                    let key = try RSA.LargePublicKey(modulus: modulusBytes.span.bytes, publicExponent: exponent.span.bytes)
                    raise = { signature in key.publicOperation(signature).map { [UInt8](copying: $0.span.bytes.extracting(first: key.modulusByteCount)) } }
                } else {
                    let key = try RSA.PublicKey(modulus: modulusBytes.span.bytes, publicExponent: exponent.span.bytes)
                    raise = { key.publicOperation($0) }
                }
                for s in signatures(n, bits: bits, &generator) {
                    let signature = bytes(s, bits: bits)
                    #expect(raise(signature.span.bytes) == bytes(power(s, e, n, rSquared: r2), bits: bits), "\(bits) bits, modulus \(pattern), e = \(e)")
                }
                // n itself is none, nor is one that's a byte shorter or longer.
                #expect(raise(modulusBytes.span.bytes) == nil)
                for other in [Array(modulusBytes.dropFirst()), [0] + modulusBytes, []] { #expect(raise(other.span.bytes) == nil) }
            }
        }
    }
}

/// Plain big numbers, limbs least significant first: enough to check a Montgomery product by its congruence.
enum BigNumber {
    static func product(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var result = [UInt64](repeating: 0, count: a.count + b.count)
        for i in a.indices {
            var carry: UInt64 = 0
            for j in b.indices {
                let (high, low) = a[i].multipliedFullWidth(by: b[j])
                let (sum1, o1) = result[i + j].addingReportingOverflow(low)
                let (sum2, o2) = sum1.addingReportingOverflow(carry)
                result[i + j] = sum2
                carry = high + (o1 ? 1 : 0) + (o2 ? 1 : 0)
            }
            result[i + b.count] = carry
        }
        return result
    }

    /// x mod n, a bit at a time.
    static func remainder(_ x: [UInt64], _ n: [UInt64]) -> [UInt64] {
        var r = [UInt64](repeating: 0, count: n.count + 1)
        let modulus = n + [0]
        for bit in (0..<(64 * x.count)).reversed() {
            var carry = x[bit / 64] >> UInt64(bit % 64) & 1
            for index in r.indices {
                let next = r[index] >> 63
                r[index] = r[index] << 1 | carry
                carry = next
            }
            if !isBelow(r, modulus) {
                var borrow: UInt64 = 0
                for index in r.indices {
                    let (d1, o1) = r[index].subtractingReportingOverflow(modulus[index])
                    let (d2, o2) = d1.subtractingReportingOverflow(borrow)
                    r[index] = d2
                    borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
                }
            }
        }
        return Array(r.prefix(n.count))
    }

    static func isBelow(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for index in a.indices.reversed() where a[index] != b[index] {
            return a[index] < b[index]
        }
        return false
    }

    /// Whether r is below n and r·R ≡ a·b (mod n), R = 2^(64 · n.count).
    static func isMontgomeryProduct(_ r: [UInt64], of a: [UInt64], _ b: [UInt64], _ n: [UInt64]) -> Bool {
        isBelow(r, n) && remainder([UInt64](repeating: 0, count: n.count) + r, n) == remainder(product(a, b), n)
    }
}

/// The product scanning `RSAModulus` used before 2026-12-21 (a column of a·b + q·n at a time), the reference for the
/// blocks: its multiply and reduce as they were, in one carry chain written with the standard library. Its square is
/// its multiply of a by a (the dedicated square it had gave the same limbs).
enum ProductScanning<let limbs: Int> {
    static func addWithCarry(_ a: UInt64, _ b: UInt64, _ carry: UInt64) -> (UInt64, UInt64) {
        let (s1, o1) = a.addingReportingOverflow(b)
        let (s2, o2) = s1.addingReportingOverflow(carry)
        return (s2, (o1 ? 1 : 0) + (o2 ? 1 : 0))
    }

    struct Column {
        var t0: UInt64 = 0, t1: UInt64 = 0, top: UInt64 = 0

        mutating func add(_ a: UInt64, _ b: UInt64) {
            let (high, low) = a.multipliedFullWidth(by: b)
            var carry: UInt64
            (t0, carry) = addWithCarry(t0, low, 0)
            (t1, carry) = addWithCarry(t1, high, carry)
            top &+= carry
        }

        mutating func add(limb: UInt64) {
            var carry: UInt64
            (t0, carry) = addWithCarry(t0, limb, 0)
            (t1, carry) = addWithCarry(t1, 0, carry)
            top &+= carry
        }

        mutating func shift() { (t0, t1, top) = (t1, top, 0) }
    }

    static func addProducts(_ x: UnsafePointer<UInt64>, _ y: UnsafePointer<UInt64>, _ count: Int, _ column: inout Column) {
        for k in 0..<count {
            column.add(x[k], y[-k])
        }
    }

    static func finish(_ column: Column, _ modulus: UnsafePointer<UInt64>, _ result: UnsafeMutablePointer<UInt64>) {
        result[limbs - 1] = column.t0
        var below = false
        for index in (0..<limbs).reversed() where result[index] != modulus[index] {
            below = result[index] < modulus[index]
            break
        }
        guard column.t1 != 0 || !below else { return }
        var borrow: UInt64 = 0
        for index in 0..<limbs {
            let (d1, o1) = result[index].subtractingReportingOverflow(modulus[index])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            result[index] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
    }

    static func multiply(_ a: UnsafePointer<UInt64>, _ b: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>,
                         _ inverse: UInt64, _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        var column = Column()
        for i in 0..<limbs {
            addProducts(a, b + i, i + 1, &column)
            addProducts(q, modulus + i, i, &column)
            let multiplier = column.t0 &* inverse
            q[i] = multiplier
            column.add(multiplier, modulus[0])
            column.shift()
        }
        for i in limbs..<(2 * limbs - 1) {
            let start = i - limbs + 1
            addProducts(a + start, b + (limbs - 1), limbs - start, &column)
            addProducts(q + start, modulus + (limbs - 1), limbs - start, &column)
            result[i - limbs] = column.t0
            column.shift()
        }
        finish(column, modulus, result)
    }

    static func square(_ a: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        multiply(a, a, modulus, inverse, q, into: result)
    }

    static func reduce(_ y: UnsafePointer<UInt64>, _ modulus: UnsafePointer<UInt64>, _ inverse: UInt64,
                       _ q: UnsafeMutablePointer<UInt64>, into result: UnsafeMutablePointer<UInt64>) {
        var column = Column()
        for i in 0..<limbs {
            column.add(limb: y[i])
            addProducts(q, modulus + i, i, &column)
            let multiplier = column.t0 &* inverse
            q[i] = multiplier
            column.add(multiplier, modulus[0])
            column.shift()
        }
        for i in limbs..<(2 * limbs - 1) {
            let start = i - limbs + 1
            addProducts(q + start, modulus + (limbs - 1), limbs - start, &column)
            result[i - limbs] = column.t0
            column.shift()
        }
        finish(column, modulus, result)
    }
}
