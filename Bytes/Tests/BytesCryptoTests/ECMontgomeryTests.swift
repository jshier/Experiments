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
        value.appendStoredLimbs(to: &limbs)
        return limbs
    }

    static func make<F: ModularArithmetic>(_: F.Type, _ limbs: [UInt64]) -> F {
        // Unsafe: `F.limbCount` limbs (the arrays here have exactly that many), read inside the closure.
        limbs.withUnsafeBufferPointer { unsafe F(storedLimbs: $0.baseAddress!) }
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
    @Test func p384Field() { Self.checkP384Field(random: 8, step: 4, seed: 0x16_0384) }

    /// `P384Field`, which holds values and not their Montgomery form: its product and square against `Reference` on every `step`th pair, another set for each
    /// left side, and a·a⁻¹ = 1. (`Model`, which divides a bit at a time, checks the reduction alone: ``checkP384Reduction(random:seed:)``.)
    static func checkP384Field(random: Int, step: Int = 1, seed: UInt64) {
        let p = (0..<6).map { P384FieldModulus.modulus[$0] }
        let rSquared = (0..<6).map { P384FieldModulus.rSquared[$0] }
        /// ab mod p: abR⁻¹, and that times R², by R⁻¹ again.
        func expected(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
            let reduced = Reference.product(a, b, modulus: p, negativeInverse: P384FieldModulus.negativeInverse)
            return Reference.product(reduced, rSquared, modulus: p, negativeInverse: P384FieldModulus.negativeInverse)
        }
        let values = values(modulus: p, random: random, seed: seed)
        for (index, a) in values.enumerated() {
            let fa = make(P384Field.self, a)
            #expect(limbs(fa.squared) == expected(a, a), "\(a)²")
            if fa.zeroMask == 0 {
                #expect(limbs(fa * fa.inverted) == [1, 0, 0, 0, 0, 0], "\(a)·\(a)⁻¹")
            }
            for other in stride(from: index % step, to: values.count, by: step) {
                let b = values[other]
                #expect(limbs(fa * make(P384Field.self, b)) == expected(a, b), "\(a) × \(b)")
            }
        }
        #expect(values.count > 100, "\(values.count) values")
    }

    /// `P384Field`'s reduction of any 768 bits, products or not, against `Model`: words of zeros, ones, and halves of them in every place,
    /// where its chains' carries and borrows run far, what's just around multiples of p, and random words.
    static func checkP384Reduction(random: Int, seed: UInt64) {
        let p = (0..<6).map { P384FieldModulus.modulus[$0] }
        let edges: [UInt64] = [0, 1, .max, .max - 1, 1 << 63, 1 << 32, 0xFFFF_FFFF, 0xFFFF_FFFF_0000_0000]
        var generator = SplitMix64(seed: seed)
        var inputs: [[UInt64]] = edges.map { [UInt64](repeating: $0, count: 12) }
        for edge in edges {
            for index in 0..<12 {
                var alone = [UInt64](repeating: 0, count: 12), hole = [UInt64](repeating: .max, count: 12)
                alone[index] = edge
                hole[index] = edge
                inputs += [alone, hole]
            }
        }
        // k·p and its neighbours, for k of ones, of one bit, and random.
        for k in [[1, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 1 << 63], [UInt64](repeating: .max, count: 6), p, (0..<6).map { _ in generator.next() }] {
            let multiple = Model.product(p, k)
            var above = multiple, below = multiple
            above[0] &+= 1
            below[0] &-= 1
            inputs += [multiple, above, below]
        }
        for index in 0..<random {
            // Half of them all random, half with edges among the words.
            inputs.append((0..<12).map { _ in
                index % 2 == 0 || generator.next() & 1 == 0 ? generator.next() : edges[Int(generator.next() % UInt64(edges.count))]
            })
        }
        for input in inputs {
            var words = InlineArray<12, UInt64>(repeating: 0)
            for index in 0..<12 {
                words[index] = input[index]
            }
            #expect(limbs(P384Field.reducing(words)) == Model.reduce(input, p), "\(input)")
        }
    }

    @Test func p384Reduction() { Self.checkP384Reduction(random: 500, seed: 0x16_1384) }

    @Test func p384FieldGeneric() { Self.check(Residue<6, P384FieldModulus>.self, P384FieldModulus.self, random: 8, seed: 0x16_0384) }
    @Test func p384Order() { Self.check(P384Scalar.self, P384OrderModulus.self, random: 8, seed: 0x16_0385) }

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
                return generator.next() & 1 == 0 ? edges[Int(generator.next() % UInt64(edges.count))] : generator.next()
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
        default: Self.checkForcedRows(P384Scalar.self, P384OrderModulus.self, count: 48, random: 0, seed: 0x16_1004)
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

    /// F's other operations against the generic type's, limb for limb. (Sums and differences are the same in Montgomery's form as without it; with
    /// `sameForm` false, F holds the values themselves.)
    static func checkOperations<F: ModularArithmetic, Generic: ModularArithmetic, M: MontgomeryModulus>(
        _: F.Type, _: Generic.Type, _: M.Type, sameForm: Bool = true, seed: UInt64
    ) {
        let m = (0..<F.limbCount).map { M.modulus[$0] }
        let values = values(modulus: m, random: 8, seed: seed)
        for a in values {
            let fa = make(F.self, a), ga = make(Generic.self, a)
            #expect(limbs(fa.negated) == limbs(ga.negated), "−\(a)")
            #expect(limbs(fa.doubled) == limbs(ga.doubled), "2·\(a)")
            if sameForm {
                #expect(fa.canonicalWords == ga.canonicalWords, "\(a) canonical")
                #expect(fa.isOdd == ga.isOdd, "\(a) parity")
            } else {
                #expect((0..<F.limbCount).map { fa.canonicalWords[$0] } == a, "\(a) canonical")
                #expect(fa.isOdd == (a[0] & 1 == 1), "\(a) parity")
            }
            for b in values {
                let fb = make(F.self, b), gb = make(Generic.self, b)
                #expect(limbs(fa + fb) == limbs(ga + gb), "\(a) + \(b)")
                #expect(limbs(fa - fb) == limbs(ga - gb), "\(a) − \(b)")
            }
        }
    }

    @Test func p256OrderMatchesGeneric() {
        typealias Generic = Residue<4, P256OrderModulus>
        Self.checkOperations(P256Scalar.self, Generic.self, P256OrderModulus.self, seed: 0x16_0258)
        for a in Self.values(modulus: (0..<4).map { P256OrderModulus.modulus[$0] }, random: 8, seed: 0x16_0258) {
            #expect(Self.limbs(Self.make(P256Scalar.self, a).inverted) == Self.limbs(Self.make(Generic.self, a).inverted), "\(a)⁻¹")
        }
    }

    @Test func p384FieldMatchesGeneric() {
        Self.checkOperations(P384Field.self, Residue<6, P384FieldModulus>.self, P384FieldModulus.self, sameForm: false, seed: 0x16_0386)
    }

    /// Reading: the last value below p, p itself, and what's above it, which only `reducingBigEndian` takes; and writing what was read.
    @Test func p384FieldReadsAndWrites() {
        let p = (0..<6).map { P384FieldModulus.modulus[$0] }
        func bytes(_ words: [UInt64]) -> [UInt8] { words.reversed().flatMap { word in (0..<8).map { UInt8(truncatingIfNeeded: word >> UInt64(56 - 8 * $0)) } } }
        for value in Self.values(modulus: p, random: 8, seed: 0x16_0388) {
            let read = P384Field(bigEndian: bytes(value).span.bytes)
            #expect(read.map { Self.limbs($0) } == value)
            var written = [UInt8](repeating: 0, count: 50)
            var output = written.mutableBytes
            read?.write(bigEndianTo: &output, at: 1)
            #expect(written == [0] + bytes(value) + [0])
        }
        for excess: UInt64 in [0, 1, 2, 0xFFFF_FFFF, 1 << 63] {
            let above = [p[0] &+ excess, p[1] &+ (p[0] > UInt64.max - excess ? 1 : 0)] + p[2...]
            #expect(P384Field(bigEndian: bytes(above).span.bytes) == nil)
            #expect(Self.limbs(P384Field(reducingBigEndian: bytes(above).span.bytes)) == [excess, 0, 0, 0, 0, 0])
        }
        let ones = [UInt8](repeating: 0xFF, count: 48)
        #expect(P384Field(bigEndian: ones.span.bytes) == nil)
        #expect(Self.limbs(P384Field(reducingBigEndian: ones.span.bytes)) == Model.reduce([UInt64](repeating: .max, count: 6), p))
        #expect(P384Field(bigEndian: [UInt8](repeating: 0, count: 47).span.bytes) == nil)
    }

    @Test func p384OrderMatchesGeneric() {
        Self.checkOperations(P384Scalar.self, Residue<6, P384OrderModulus>.self, P384OrderModulus.self, seed: 0x16_0387)
    }
}

/// ``ECMontgomeryTests``' checks at sweep sizes: every pair of 200 more random values against `Reference`, and 20,000
/// forced-row products per modulus against `Model`.
@Suite(.bulk) struct ECMontgomeryBulkTests {
    @Test(arguments: 0..<6) func sweep(modulus: Int) {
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
        case 4:
            ECMontgomeryTests.checkP384Field(random: 200, seed: 0x16_2003)
            ECMontgomeryTests.checkP384Reduction(random: 200_000, seed: 0x16_2003)
        default:
            ECMontgomeryTests.check(P384Scalar.self, P384OrderModulus.self, random: 200, seed: 0x16_2004)
            ECMontgomeryTests.checkForcedRows(P384Scalar.self, P384OrderModulus.self, count: 20000, random: 2000, seed: 0x16_2004)
        }
    }
}
