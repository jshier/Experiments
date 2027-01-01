import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing

/// The safegcd inversions (constant and variable time) against Fermat's inverse (the generic `Residue`'s for P-256 and P-384, the x²⁵⁰ chain for Curve25519), limb for
/// limb, on P-256's and P-384's fields and orders and Curve25519's field: values at the edges (0, 1, 2, m − k, single bits, all ones) and
/// random ones from a fixed seed.
@Suite struct SafeGCDTests {
    static let p256: [UInt64] = [0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_FFFF_FFFF, 0, 0xFFFF_FFFF_0000_0001]
    static let n256: [UInt64] = [0xF3B9_CAC2_FC63_2551, 0xBCE6_FAAD_A717_9E84, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000]
    static let p384 = (0..<6).map { P384FieldModulus.modulus[$0] }
    static let n384 = (0..<6).map { P384OrderModulus.modulus[$0] }
    static let p25519: [UInt64] = [0xFFFF_FFFF_FFFF_FFED, .max, .max, 0x7FFF_FFFF_FFFF_FFFF]

    /// Values whose inverses need all ten rounds of the constant-time inversion (nine give a wrong result; review
    /// 2026-12-24): Montgomery limbs for P-256's p and n, canonical words for 2²⁵⁵ − 19.
    static let tenRoundsP256: [[UInt64]] = [
        [0x3179_8E6D_B827_951F, 0x16C5_9366_C01C_772A, 0xE253_8D54_B75A_530F, 0x00CC_9E58_A5C0_0EB0],
        [0xF48A_925D_F6A9_E5F1, 0x24D7_D4FA_8179_D1DD, 0x3912_A6B5_E5C5_432A, 0x91BC_F22B_EA90_96E9],
    ]
    static let tenRoundsN256: [[UInt64]] = [
        [0x9693_6A9C_F3F3_0AEB, 0xC5D3_44D1_A48C_8A83, 0xBFBD_09D6_5FE9_1486, 0xC326_C58F_DE37_0A0C],
        [0x5C46_F345_96D6_6D42, 0xA8CA_FDC0_4588_C276, 0x1A9E_505B_18A9_BE60, 0xE5DF_68E2_08AD_AB39],
    ]
    static let tenRounds25519: [[UInt64]] = [
        [0xD326_560A_25EC_0060, 0xFC81_AB6E_36AE_1E31, 0x006B_EE67_09D6_7C2E, 0x198B_0644_120E_C5A2],
        [0xDC3D_7B69_B157_18C5, 0xAA77_0637_3511_DB4E, 0xB497_692F_4A3B_04DE, 0x1375_CD7D_104B_C85E],
    ]

    /// Whether `limbs` is below `modulus`.
    static func below(_ limbs: [UInt64], _ modulus: [UInt64]) -> Bool {
        for index in modulus.indices.reversed() where limbs[index] != modulus[index] {
            return limbs[index] < modulus[index]
        }
        return false
    }

    /// Edge values and `count` random ones below `modulus`.
    static func values(below modulus: [UInt64], count: Int) -> [[UInt64]] {
        func minus(_ k: UInt64) -> [UInt64] {
            var limbs = modulus
            var borrow = k
            for index in modulus.indices {
                let (difference, under) = limbs[index].subtractingReportingOverflow(borrow)
                limbs[index] = difference
                borrow = under ? 1 : 0
            }
            return limbs
        }
        let max = UInt64.max, zeros = [UInt64](repeating: 0, count: modulus.count - 4)
        // (At the words' low end, and the ones with a top word at the top.)
        let edges: [[UInt64]] = [[0, 0, 0, 0], [1, 0, 0, 0], [2, 0, 0, 0], [3, 0, 0, 0], [max, 0, 0, 0], [max, max, max, 0],
                                 [0, 0, 0, 1 << 62], [0, 0, 0, 1 << 63], [max, max, max, max >> 1], [0, 1, 0, 0], [0, 0, 1, 0]]
        var values = edges.map { $0 + zeros } + (zeros.isEmpty ? [] : edges.map { zeros + $0 })
        for k: UInt64 in [1, 2, 3, 19, 0xFFFF_FFFF, 0x1_0000_0000, 1 << 62, 1 << 63, max] {
            values.append(minus(k))
        }
        for bit in 0..<(64 * modulus.count) {
            var single = [UInt64](repeating: 0, count: modulus.count)
            single[bit / 64] = 1 << UInt64(bit % 64)
            values.append(single)
        }
        var generator = SplitMix64(seed: 0x5AFE_6CD)
        let total = values.count + count
        while values.count < total {
            values.append(modulus.map { _ in UInt64.random(in: 0...max, using: &generator) })
        }
        return values.filter { below($0, modulus) }
    }

    static func limbs(_ value: some ModularArithmetic) -> [UInt64] {
        var limbs: [UInt64] = []
        value.appendStoredLimbs(to: &limbs)
        return limbs
    }

    static func make<F: ModularArithmetic>(_: F.Type, _ limbs: [UInt64]) -> F {
        // Unsafe: `F.limbCount` limbs, read inside the closure.
        limbs.withUnsafeBufferPointer { unsafe F(storedLimbs: $0.baseAddress!) }
    }

    @Test func p256Field() {
        let values = Self.values(below: Self.p256, count: 2000) + Self.tenRoundsP256
        #expect(values.count > 2000)
        for value in values {
            let x = Self.make(P256Field.self, value)
            let fermat = Self.limbs(Self.make(Residue<4, P256FieldModulus>.self, value).inverted)
            #expect(Self.limbs(x.inverted) == fermat, "\(value)⁻¹")
            #expect(Self.limbs(x.invertedVariableTime) == fermat, "\(value)⁻¹, variable time")
        }
    }

    @Test func p256Order() {
        let values = Self.values(below: Self.n256, count: 2000) + Self.tenRoundsN256
        #expect(values.count > 2000)
        for value in values {
            let x = Self.make(P256Scalar.self, value)
            let fermat = Self.limbs(Self.make(Residue<4, P256OrderModulus>.self, value).inverted)
            #expect(Self.limbs(x.inverted) == fermat, "\(value)⁻¹")
            #expect(Self.limbs(x.invertedVariableTime) == fermat, "\(value)⁻¹, variable time")
        }
    }

    /// `F`'s inversions, seven limbs and fifteen rounds, against Fermat's, the generic type's.
    /// (`montgomery`: whether F stores Montgomery's form, as the generic type does; P-384's field stores the value.)
    static func check384<F: ModularArithmetic, M: MontgomeryModulus>(_: F.Type, _: M.Type, modulus: [UInt64], montgomery: Bool = true, count: Int) {
        let values = values(below: modulus, count: count)
        #expect(values.count > 384 + count)
        for value in values {
            let x = make(F.self, value)
            let generic = montgomery ? make(Residue<6, M>.self, value) : Residue<6, M>(canonicalWords: x.canonicalWords)!
            let inverse = generic.inverted
            let fermat = montgomery ? limbs(inverse) : (0..<6).map { inverse.canonicalWords[$0] }
            #expect(limbs(x.inverted) == fermat, "\(value)⁻¹")
            #expect(limbs(x.invertedVariableTime) == fermat, "\(value)⁻¹, variable time")
        }
    }

    @Test func p384Field() { Self.check384(P384Field.self, P384FieldModulus.self, modulus: Self.p384, montgomery: false, count: 200) }
    @Test func p384Order() { Self.check384(P384Scalar.self, P384OrderModulus.self, modulus: Self.n384, count: 200) }

    /// The proven bounds: 885 steps for 384 bits and 1,201 for 521, 59 a round.
    @Test func wideRoundsReachTheBound() {
        #expect(WideSafeGCDRounds.count(bitCount: 384) == 15)
        #expect(WideSafeGCDRounds.count(bitCount: 521) == 21)
    }

    /// 59 divsteps one by one on whole words: what `Divsteps.halfDelta` does twenty at a time on packed ones, its matrix negated.
    static func plainRound(_ zeta: inout Int64, _ f0: UInt64, _ g0: UInt64) -> (UInt64, UInt64, UInt64, UInt64) {
        var u: UInt64 = 8, v: UInt64 = 0, q: UInt64 = 0, r: UInt64 = 8, f = f0, g = g0
        for _ in 0..<59 {
            let isOdd = g & 1 == 1
            if zeta < 0, isOdd {
                (f, g) = (g, g &- f)
                (u, q) = (q, q &- u)
                (v, r) = (r, r &- v)
                zeta = -zeta - 2
            } else {
                if isOdd {
                    g &+= f
                    q &+= u
                    r &+= v
                }
                zeta -= 1
            }
            g >>= 1
            u <<= 1
            v <<= 1
        }
        return (0 &- u, 0 &- v, 0 &- q, 0 &- r)
    }

    /// Every round's matrix and zeta: f and g at the packed fields' edges against each other, from every zeta that matters, and random ones.
    @Test func packedDivstepsMatchPlainOnes() {
        let edges: [UInt64] = [0, 1, 2, 3, 0xF_FFFF, 0xF_FFFE, 0x10_0000, 0x10_0001, 0x8_0000, 0x7_FFFF, 0xFF_FFFF_FFFF, 0x55_5555_5555_5555, .max, .max - 1,
                               .max >> 2, 1 << 61, 1 << 62, 1 << 63, 0xAAAA_AAAA_AAAA_AAAA]
        var pairs = edges.flatMap { f in edges.map { (f | 1, $0) } }
        var generator = SplitMix64(seed: 0xD175)
        for _ in 0..<2000 {
            pairs.append((UInt64.random(in: 0...UInt64.max, using: &generator) | 1, UInt64.random(in: 0...UInt64.max, using: &generator)))
        }
        var mismatches = 0
        for (index, (f, g)) in pairs.enumerated() {
            for start in index < edges.count * edges.count ? Array(-60...60) : [-1, Int(index % 1181) - 590] {
                var zeta = Int64(start), plainZeta = zeta
                let matrix = Divsteps.halfDelta(&zeta, f, g), plain = Self.plainRound(&plainZeta, f, g)
                if zeta != plainZeta || UInt64(bitPattern: matrix.u) != plain.0 || UInt64(bitPattern: matrix.v) != plain.1
                    || UInt64(bitPattern: matrix.q) != plain.2 || UInt64(bitPattern: matrix.r) != plain.3 { mismatches += 1 }
            }
        }
        #expect(mismatches == 0)
    }

    /// Curve25519's field takes any four limbs (values up to 2²⁵⁶ − 1, not reduced): the edges and random values
    /// unfiltered, so values from p to 2²⁵⁶ − 1 are inverted too.
    @Test func curve25519Field() {
        var values = Self.values(below: [.max, .max, .max, .max], count: 2000)
        values += Self.tenRounds25519
        values += [Self.p25519, [0xFFFF_FFFF_FFFF_FFEE, .max, .max, 0x7FFF_FFFF_FFFF_FFFF], [.max, .max, .max, .max]]
        for value in values {
            let x = Curve25519Field(words: [value[0], value[1], value[2], value[3]])
            let inverse = x.inverted.canonicalWords, fermat = x.invertedByFermat.canonicalWords
            #expect([inverse[0], inverse[1], inverse[2], inverse[3]] == [fermat[0], fermat[1], fermat[2], fermat[3]], "\(value)⁻¹")
        }
    }
}

/// ``SafeGCDTests``' P-384 checks over 200,000 random values each.
@Suite(.bulk) struct SafeGCDBulkTests {
    @Test func p384Field() { SafeGCDTests.check384(P384Field.self, P384FieldModulus.self, modulus: SafeGCDTests.p384, montgomery: false, count: 200_000) }
    @Test func p384Order() { SafeGCDTests.check384(P384Scalar.self, P384OrderModulus.self, modulus: SafeGCDTests.n384, count: 200_000) }
}
