import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing

/// The Montgomery products of the curves' fields and orders (`Residue`'s generic rows, `P256Scalar`) against
/// `Reference`, the generic product as it was before 2026-12-21 (CIOS rows with `UInt128` carries), limb for limb on
/// edge values and random ones (Writeups/BytesCrypto-Plan-2026-12-21.md, #16).
@Suite struct ECMontgomeryTests {
    /// The CIOS product `Residue` computed before its rows became two `Builtin` carry chains, over arrays: the
    /// reference the new rows must match.
    enum Reference {
        static func multiplyAdd(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> (high: UInt64, low: UInt64) {
            let product = UInt128(a) &* UInt128(b) &+ UInt128(c) &+ UInt128(d)
            return (UInt64(truncatingIfNeeded: product &>> 64), UInt64(truncatingIfNeeded: product))
        }

        /// abR⁻¹ mod m, for a and b below m (R = 2^(64·limbs)).
        static func product(_ a: [UInt64], _ b: [UInt64], modulus m: [UInt64], negativeInverse: UInt64) -> [UInt64] {
            let limbs = m.count
            var t = [UInt64](repeating: 0, count: limbs)
            var top: UInt64 = 0
            for row in 0..<limbs {
                var carry: UInt64 = 0
                for column in 0..<limbs {
                    (carry, t[column]) = multiplyAdd(a[column], b[row], t[column], carry)
                }
                let (sum, overflow) = top.addingReportingOverflow(carry)
                let factor = t[0] &* negativeInverse
                var (reduction, _) = multiplyAdd(factor, m[0], t[0], 0)
                for column in 1..<limbs {
                    (reduction, t[column - 1]) = multiplyAdd(factor, m[column], t[column], reduction)
                }
                let (last, lastOverflow) = sum.addingReportingOverflow(reduction)
                t[limbs - 1] = last
                top = (overflow ? 1 : 0) + (lastOverflow ? 1 : 0)
            }
            // t + top·R − m if that isn't negative.
            var difference = t
            var borrow: UInt64 = 0
            for index in 0..<limbs {
                let (first, under1) = t[index].subtractingReportingOverflow(m[index])
                let (second, under2) = first.subtractingReportingOverflow(borrow)
                difference[index] = second
                borrow = under1 || under2 ? 1 : 0
            }
            return borrow > top ? t : difference
        }
    }

    /// Montgomery forms below m at the edges the carry chains, the reduction's multiples, and the final subtraction
    /// meet: 0, 1, 2, single limbs of 1 (so that rows see m = 0: b = 2⁶⁴ makes the first row's t zero), each limb all
    /// ones, the top bit, m − k for small and limb-sized k, and each of those with single bits flipped; then `random`
    /// random values.
    static func values(modulus m: [UInt64], random: Int, seed: UInt64) -> [[UInt64]] {
        let limbs = m.count
        let max = UInt64.max
        func below(_ value: [UInt64]) -> Bool {
            for index in (0..<limbs).reversed() where value[index] != m[index] {
                return value[index] < m[index]
            }
            return false
        }
        func minus(_ k: UInt64) -> [UInt64] {
            var value = m
            var borrow = k
            for index in 0..<limbs {
                let (difference, under) = value[index].subtractingReportingOverflow(borrow)
                value[index] = difference
                borrow = under ? 1 : 0
            }
            return value
        }
        var edges: [[UInt64]] = [[UInt64](repeating: 0, count: limbs)]
        for small: UInt64 in [1, 2, 3] {
            var value = [UInt64](repeating: 0, count: limbs)
            value[0] = small
            edges.append(value)
        }
        for index in 0..<limbs {
            var one = [UInt64](repeating: 0, count: limbs), ones = one
            one[index] = 1
            ones[index] = max
            edges += [one, ones]
        }
        var allOnesBelowTop = [UInt64](repeating: max, count: limbs)
        allOnesBelowTop[limbs - 1] = m[limbs - 1] - 1
        var top = [UInt64](repeating: 0, count: limbs)
        top[limbs - 1] = 1 << 63
        edges += [allOnesBelowTop, top]
        for k: UInt64 in [1, 2, 3, 4, 0xFFFF_FFFF, 0x1_0000_0000, 1 << 63, max] {
            edges.append(minus(k))
        }
        var values = edges
        for edge in edges {
            for bit in stride(from: 0, to: 64 * limbs, by: 37) {
                var flipped = edge
                flipped[bit / 64] ^= 1 << UInt64(bit % 64)
                values.append(flipped)
            }
        }
        var generator = SplitMix64(seed: seed)
        let count = values.count + random
        while values.count < count {
            var value = (0..<limbs).map { _ in generator.next() }
            // Mostly below m on these moduli (their top limbs are near 2⁶⁴); `below` drops the rest.
            value[limbs - 1] >>= generator.next() & 1
            values.append(value)
        }
        return values.filter(below)
    }

    static func limbs(_ value: some ModularArithmetic) -> [UInt64] {
        var limbs: [UInt64] = []
        value.appendMontgomeryLimbs(to: &limbs)
        return limbs
    }

    static func make<F: ModularArithmetic>(_: F.Type, _ limbs: [UInt64]) -> F {
        // Unsafe: `F.limbCount` limbs (the arrays here have exactly that many), read inside the closure.
        limbs.withUnsafeBufferPointer { unsafe F(montgomeryLimbs: $0.baseAddress!) }
    }

    /// F's product and square against `Reference` on every pair of `values`, and a·a⁻¹ = 1 for the nonzero ones.
    static func check<F: ModularArithmetic, M: MontgomeryModulus>(_: F.Type, _: M.Type, random: Int, seed: UInt64) {
        let m = (0..<F.limbCount).map { M.modulus[$0] }
        let values = values(modulus: m, random: random, seed: seed)
        let one = limbs(F.one)
        for a in values {
            let fa = make(F.self, a)
            #expect(limbs(fa.squared) == Reference.product(a, a, modulus: m, negativeInverse: M.negativeInverse), "\(F.self) \(a)²")
            if fa.zeroMask == 0 {
                #expect(limbs(fa * fa.inverted) == one, "\(F.self) \(a)·\(a)⁻¹")
            }
            for b in values {
                let product = limbs(fa * make(F.self, b))
                #expect(product == Reference.product(a, b, modulus: m, negativeInverse: M.negativeInverse), "\(F.self) \(a) × \(b)")
            }
        }
        #expect(values.count > 100, "\(values.count) values")
    }

    @Test func p256Order() { Self.check(P256Scalar.self, P256OrderModulus.self, random: 16, seed: 0x16_0256) }
    @Test func p256OrderGeneric() { Self.check(Residue<4, P256OrderModulus>.self, P256OrderModulus.self, random: 16, seed: 0x16_0256) }
    @Test func p256Field() { Self.check(P256Field.self, P256FieldModulus.self, random: 16, seed: 0x16_0257) }
    @Test func p256FieldGeneric() { Self.check(Residue<4, P256FieldModulus>.self, P256FieldModulus.self, random: 16, seed: 0x16_0257) }
    @Test func p384Field() { Self.check(Residue<6, P384FieldModulus>.self, P384FieldModulus.self, random: 8, seed: 0x16_0384) }
    @Test func p384Order() { Self.check(Residue<6, P384OrderModulus>.self, P384OrderModulus.self, random: 8, seed: 0x16_0385) }

    /// Plain big-integer arithmetic, independent of any Montgomery code: a product of r against the model holds when
    /// r < m and r·R ≡ a·b (mod m), with both sides reduced by shift and subtract.
    enum Model {
        /// a·b, 2 × limbs words.
        static func product(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
            var result = [UInt64](repeating: 0, count: a.count + b.count)
            for row in b.indices {
                var carry: UInt64 = 0
                for column in a.indices {
                    (carry, result[row + column]) = Reference.multiplyAdd(a[column], b[row], result[row + column], carry)
                }
                result[row + a.count] = carry
            }
            return result
        }

        /// x mod m, a bit at a time (most significant first) into a remainder one word wider than m.
        static func reduce(_ x: [UInt64], _ m: [UInt64]) -> [UInt64] {
            let limbs = m.count
            var remainder = [UInt64](repeating: 0, count: limbs + 1)
            for bit in (0..<(64 * x.count)).reversed() {
                var carry = (x[bit / 64] &>> UInt64(bit % 64)) & 1
                for index in 0...limbs {
                    let word = remainder[index]
                    remainder[index] = word &<< 1 | carry
                    carry = word &>> 63
                }
                // remainder ≥ m: subtract (the top word holds at most one bit).
                var difference = remainder
                var borrow: UInt64 = 0
                for index in 0...limbs {
                    let (first, under1) = remainder[index].subtractingReportingOverflow(index < limbs ? m[index] : 0)
                    let (second, under2) = first.subtractingReportingOverflow(borrow)
                    difference[index] = second
                    borrow = under1 || under2 ? 1 : 0
                }
                if borrow == 0 { remainder = difference }
            }
            return Array(remainder.prefix(limbs))
        }

        static func isProduct(_ r: [UInt64], of a: [UInt64], _ b: [UInt64], modulus m: [UInt64]) -> Bool {
            reduce(r, m) == r && reduce([UInt64](repeating: 0, count: m.count) + r, m) == reduce(product(a, b), m)
        }

        /// b for which every CIOS row's reduction factor (t₀·(−m⁻¹) after t += a·bᵢ) is `factors[i]`: 0 (the row adds
        /// no multiple of m), all ones, 1, 2⁶³, or anything. Needs a₀ odd; nil when b isn't below m.
        static func forcingFactors(_ factors: [UInt64], a: [UInt64], modulus m: [UInt64], negativeInverse: UInt64) -> [UInt64]? {
            let limbs = m.count
            var inverse = a[0] // Newton's iteration for a₀⁻¹ mod 2⁶⁴: each step doubles the correct bits.
            for _ in 0..<6 { inverse = inverse &* (2 &- a[0] &* inverse) }
            var t = [UInt64](repeating: 0, count: limbs + 2)
            var b = [UInt64](repeating: 0, count: limbs)
            for row in 0..<limbs {
                // factor = t₀·(−m⁻¹) ⟺ t₀ = factor·(−m₀).
                b[row] = (factors[row] &* (0 &- m[0]) &- t[0]) &* inverse
                addMultiple(of: a, b[row], to: &t)
                precondition(t[0] &* negativeInverse == factors[row])
                addMultiple(of: m, factors[row], to: &t)
                precondition(t[0] == 0)
                t = Array(t.dropFirst()) + [0]
            }
            return reduce(b, m) == b ? b : nil
        }

        /// t += operand·multiplier, t two words wider than operand.
        static func addMultiple(of operand: [UInt64], _ multiplier: UInt64, to t: inout [UInt64]) {
            var carry: UInt64 = 0
            for column in operand.indices {
                (carry, t[column]) = Reference.multiplyAdd(operand[column], multiplier, t[column], carry)
            }
            for column in operand.count..<t.count {
                let (sum, overflow) = t[column].addingReportingOverflow(carry)
                t[column] = sum
                carry = overflow ? 1 : 0
            }
        }
    }

    /// F's product against `Model` on b chosen to force each row's reduction factor: `count` products over `values`'
    /// odd members, a quarter with every row's factor the same edge (0, all ones, 1, 2⁶³), the rest mixed with random
    /// factors. Returns the number of products checked.
    @discardableResult
    static func checkForcedRows<F: ModularArithmetic, M: MontgomeryModulus>(_: F.Type, _: M.Type, count: Int, random: Int, seed: UInt64) -> Int {
        let m = (0..<F.limbCount).map { M.modulus[$0] }
        let operands = values(modulus: m, random: random, seed: seed).filter { $0[0] & 1 == 1 }
        let edges: [UInt64] = [0, .max, 1, 1 << 63]
        var generator = SplitMix64(seed: seed ^ 0xF0F0)
        var checked = 0, attempt = 0
        while checked < count {
            let a = operands[attempt % operands.count]
            let factors = (0..<F.limbCount).map { _ -> UInt64 in
                if attempt % 4 == 0 { return edges[(attempt / 4) % edges.count] }
                return generator.next() & 1 == 0 ? edges[Int(generator.next() % 4)] : generator.next()
            }
            attempt += 1
            guard let b = Model.forcingFactors(factors, a: a, modulus: m, negativeInverse: M.negativeInverse) else { continue }
            let r = limbs(make(F.self, a) * make(F.self, b))
            #expect(Model.isProduct(r, of: a, b, modulus: m), "\(F.self) \(a) × \(b), factors \(factors)")
            checked += 1
        }
        return checked
    }

    @Test(arguments: 0..<5) func forcedRows(modulus: Int) {
        switch modulus {
        case 0: Self.checkForcedRows(P256Scalar.self, P256OrderModulus.self, count: 96, random: 0, seed: 0x16_1000)
        case 1: Self.checkForcedRows(Residue<4, P256OrderModulus>.self, P256OrderModulus.self, count: 48, random: 0, seed: 0x16_1001)
        case 2: Self.checkForcedRows(P256Field.self, P256FieldModulus.self, count: 96, random: 0, seed: 0x16_1002)
        case 3: Self.checkForcedRows(Residue<6, P384FieldModulus>.self, P384FieldModulus.self, count: 48, random: 0, seed: 0x16_1003)
        default: Self.checkForcedRows(Residue<6, P384OrderModulus>.self, P384OrderModulus.self, count: 48, random: 0, seed: 0x16_1004)
        }
    }

    /// The model check is independent of `Reference`: confirm it rejects a wrong product.
    @Test func modelRejectsWrongProduct() {
        let m = (0..<4).map { P256OrderModulus.modulus[$0] }
        let a: [UInt64] = [3, 0, 0, 0], b: [UInt64] = [5, 0, 0, 0]
        let r = Self.limbs(Self.make(P256Scalar.self, a) * Self.make(P256Scalar.self, b))
        #expect(Model.isProduct(r, of: a, b, modulus: m))
        #expect(!Model.isProduct([r[0] ^ 1] + r.dropFirst(), of: a, b, modulus: m))
    }

    /// P256Scalar's other operations against the generic order type, limb for limb.
    @Test func p256OrderMatchesGeneric() {
        typealias Generic = Residue<4, P256OrderModulus>
        let m = (0..<4).map { P256OrderModulus.modulus[$0] }
        let values = Self.values(modulus: m, random: 8, seed: 0x16_0258)
        for a in values {
            let sa = Self.make(P256Scalar.self, a), ga = Self.make(Generic.self, a)
            #expect(Self.limbs(sa.negated) == Self.limbs(ga.negated), "−\(a)")
            #expect(Self.limbs(sa.inverted) == Self.limbs(ga.inverted), "\(a)⁻¹")
            #expect(sa.canonicalWords == ga.canonicalWords, "\(a) canonical")
            for b in values {
                let sb = Self.make(P256Scalar.self, b), gb = Self.make(Generic.self, b)
                #expect(Self.limbs(sa + sb) == Self.limbs(ga + gb), "\(a) + \(b)")
                #expect(Self.limbs(sa - sb) == Self.limbs(ga - gb), "\(a) − \(b)")
            }
        }
    }
}

/// ``ECMontgomeryTests``' checks at sweep sizes: every pair of 200 more random values against `Reference`, and 20,000
/// forced-row products per modulus against `Model`.
@Suite(.bulk) struct ECMontgomeryBulkTests {
    @Test(arguments: 0..<5) func sweep(modulus: Int) {
        switch modulus {
        case 0:
            ECMontgomeryTests.check(P256Scalar.self, P256OrderModulus.self, random: 200, seed: 0x16_2000)
            ECMontgomeryTests.checkForcedRows(P256Scalar.self, P256OrderModulus.self, count: 20000, random: 2000, seed: 0x16_2000)
        case 1:
            ECMontgomeryTests.check(Residue<4, P256OrderModulus>.self, P256OrderModulus.self, random: 200, seed: 0x16_2001)
            ECMontgomeryTests.checkForcedRows(Residue<4, P256OrderModulus>.self, P256OrderModulus.self, count: 20000, random: 2000, seed: 0x16_2001)
        case 2:
            ECMontgomeryTests.check(P256Field.self, P256FieldModulus.self, random: 200, seed: 0x16_2002)
            ECMontgomeryTests.checkForcedRows(P256Field.self, P256FieldModulus.self, count: 20000, random: 2000, seed: 0x16_2002)
        case 3:
            ECMontgomeryTests.check(Residue<6, P384FieldModulus>.self, P384FieldModulus.self, random: 200, seed: 0x16_2003)
            ECMontgomeryTests.checkForcedRows(Residue<6, P384FieldModulus>.self, P384FieldModulus.self, count: 20000, random: 2000, seed: 0x16_2003)
        default:
            ECMontgomeryTests.check(Residue<6, P384OrderModulus>.self, P384OrderModulus.self, random: 200, seed: 0x16_2004)
            ECMontgomeryTests.checkForcedRows(Residue<6, P384OrderModulus>.self, P384OrderModulus.self, count: 20000, random: 2000, seed: 0x16_2004)
        }
    }
}
