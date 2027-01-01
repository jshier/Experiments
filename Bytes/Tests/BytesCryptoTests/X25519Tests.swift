import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Crypto
import Foundation
import Testing

// X25519: RFC 7748's vectors, every one of Wycheproof's, random and edge keys against CryptoKit, and the field at its
// limbs' extremes against schoolbook arithmetic.

private func publicKey(_ bytes: [UInt8]) throws(BytesError) -> X25519.PublicKey { try X25519.PublicKey(rawRepresentation: bytes.span.bytes) }
private func privateKey(_ bytes: [UInt8]) throws(BytesError) -> X25519.PrivateKey { try X25519.PrivateKey(rawRepresentation: bytes.span.bytes) }
private func sharedSecret(_ scalar: [UInt8], _ u: [UInt8]) throws(BytesError) -> [UInt8] {
    try privateKey(scalar).sharedSecret(with: publicKey(u)).array
}

/// 32 bytes, little-endian, holding `value`.
private func small(_ value: UInt8) -> [UInt8] { [value] + [UInt8](repeating: 0, count: 31) }

@Suite struct X25519Tests {
    /// RFC 7748, 5.2: the two single vectors (the second's u has its top bit set, which is ignored).
    @Test func rfc7748Vectors() throws {
        #expect(try sharedSecret(hex("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"),
                                 hex("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c"))
                == hex("c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"))
        #expect(try sharedSecret(hex("4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d"),
                                 hex("e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493"))
                == hex("95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957"))
    }

    /// RFC 7748, 5.2: k and u both 9 at first, then k ← X25519(k, u) and u ← the old k. After one round and, in
    /// `X25519BulkTests`, 1,000.
    static func iterate(_ count: Int) throws -> [UInt8] {
        var k = small(9), u = small(9)
        for _ in 0..<count {
            (k, u) = try (sharedSecret(k, u), k)
        }
        return k
    }

    @Test func rfc7748OneIteration() throws {
        #expect(try Self.iterate(1) == hex("422c8e7a6227d7bca1350b3e2bb7279f7897b87bb6854b783c60e80311ae3079"))
    }

    /// RFC 7748, 6.1: Alice's and Bob's keys and secret.
    @Test func rfc7748Exchange() throws {
        let alice = try privateKey(hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
        let bob = try privateKey(hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
        #expect(alice.publicKey.rawRepresentation == hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
        #expect(bob.publicKey.rawRepresentation == hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"))
        let secret = hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
        #expect(try alice.sharedSecret(with: bob.publicKey).array == secret)
        #expect(try bob.sharedSecret(with: alice.publicKey).array == secret)
    }

    /// Keys come back as they were given, clamped or not, canonical or not; other lengths are refused.
    @Test func representations() throws {
        let bytes = [UInt8](repeating: 0xFF, count: 32)
        let key = try privateKey(bytes)
        #expect(key.rawRepresentation == bytes)
        let copied = key.withRawRepresentation { SecretBytes(copying: $0) }
        #expect(copied.withBytes { $0.byteCount } == 32)
        #expect(try publicKey(bytes).rawRepresentation == bytes)
        #expect(try publicKey(bytes) == publicKey(bytes))
        for index in [0, 7, 8, 15, 16, 24, 31] {
            var other = bytes
            other[index] ^= 0x80
            #expect(try publicKey(other) != publicKey(bytes), "byte \(index)")
        }
        for count in [0, 31, 33, 64] {
            let wrong = [UInt8](repeating: 9, count: count)
            #expect(throws: BytesError.invalidValue) { _ = try publicKey(wrong) }
            #expect(throws: BytesError.invalidValue) { _ = try privateKey(wrong) }
        }
    }

    @Test func randomKeysDiffer() throws {
        let a = X25519.PrivateKey(), b = X25519.PrivateKey()
        #expect(a.rawRepresentation != b.rawRepresentation)
        #expect(try a.sharedSecret(with: b.publicKey).array == b.sharedSecret(with: a.publicKey).array)
    }

    /// Scalars and coordinates at the edges against CryptoKit: all zeros and ones, single words, p ± small.
    @Test func edgesMatchCryptoKit() throws {
        let p = [0xED] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]
        var scalars = [[UInt8](repeating: 0, count: 32), [UInt8](repeating: 0xFF, count: 32), small(8)]
        for word in 0..<4 {
            scalars.append((0..<32).map { $0 / 8 == word ? 0xFF : 0 })
        }
        for scalar in scalars {
            let theirs = try Crypto.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalar)
            #expect(try privateKey(scalar).publicKey.rawRepresentation == Array(theirs.publicKey.rawRepresentation), "\(scalar)")
        }
        // p + 2 is 2, p + 9 is 9; 2²⁵⁵ − 1 is 18.
        for (u, same) in [([0xEF] + p.dropFirst(), small(2)), ([0xF6] + p.dropFirst(), small(9)), ([0xFF] + p.dropFirst(), small(18))] {
            #expect(try sharedSecret(scalars[1], u) == sharedSecret(scalars[1], same))
        }
    }

    @Test(arguments: 0..<8) func matchesCryptoKit(round: Int) throws { try Self.round(round) }

    /// Random keys on both sides, each library's private key with the other's public key.
    static func round(_ round: Int) throws {
        var generator = SplitMix64(seed: 0x2551_9000 + UInt64(round))
        let scalars = (0..<2).map { _ in (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) } }
        let mine = try privateKey(scalars[0]), theirs = try privateKey(scalars[1])
        let referenceMine = try Crypto.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalars[0])
        let referenceTheirs = try Crypto.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalars[1])
        #expect(mine.publicKey.rawRepresentation == Array(referenceMine.publicKey.rawRepresentation), "round \(round)")
        #expect(theirs.publicKey.rawRepresentation == Array(referenceTheirs.publicKey.rawRepresentation), "round \(round)")
        let reference = try referenceMine.sharedSecretFromKeyAgreement(with: referenceTheirs.publicKey).withUnsafeBytes { unsafe Array($0) }
        #expect(try mine.sharedSecret(with: theirs.publicKey).array == reference, "round \(round)")
    }

    // MARK: Wycheproof

    static let shards = 4

    @Test func wycheproofCounts() throws {
        let vectors = try X25519Vectors.vectors.testGroups.flatMap(\.tests)
        #expect(vectors.count == 518)
        #expect(vectors.count { $0.flags.contains("ZeroSharedSecret") } == 31)
    }

    @Test(arguments: 0..<shards) func wycheproof(shard: Int) throws {
        try X25519Vectors.check(VectorSplit.shard(X25519Vectors.split.fast, shard, of: Self.shards))
    }
}

/// Every Wycheproof vector the fast run leaves out, RFC 7748's 1,000 iterations, and more keys against CryptoKit.
@Suite(.bulk) struct X25519BulkTests {
    static let shards = 8

    @Test(arguments: 0..<shards) func wycheproof(shard: Int) throws {
        try X25519Vectors.check(VectorSplit.shard(X25519Vectors.split.bulk, shard, of: Self.shards))
    }

    @Test func rfc7748ThousandIterations() throws {
        #expect(try X25519Tests.iterate(1_000) == hex("684cf59ba83309552800ef566f2f4d3c1c3887c49360e3875f2eb94d99532c51"))
    }

    @Test func matchesCryptoKit() throws {
        for round in 8..<1_000 {
            try X25519Tests.round(round)
        }
    }
}

/// Wycheproof's X25519 vectors.
enum X25519Vectors {
    struct File: Decodable {
        struct Group: Decodable { let tests: [ECDHVectors.Vector] }
        let testGroups: [Group]
    }

    static let name = "x25519_test.json"
    static let file = wycheproofFiles([name], as: File.self)[name]!
    static let classes = Result { try VectorSplit(classes: file.get().testGroups.map { $0.tests.map { vectorClass($0.result, $0.flags) } }, perClass: 1) }

    static var vectors: File { get throws { try file.get() } }
    static var split: VectorSplit { get throws { try classes.get() } }

    /// Checks the vectors at `positions`. The "acceptable" ones (points on the twist, coordinates of p or more, keys of
    /// small order) have one right answer in RFC 7748: the secret, unless it's all zeros, which is refused.
    static func check(_ positions: [VectorPosition]) throws {
        let vectors = try vectors
        for position in positions {
            let vector = vectors.testGroups[position.group].tests[position.test]
            let label = "#\(vector.tcId) \(vector.flags)"
            let scalar = hex(vector.private), u = hex(vector.public)
            if vector.flags.contains("ZeroSharedSecret") {
                #expect(hex(vector.shared).allSatisfy { $0 == 0 }, "\(label)")
                #expect(throws: BytesError.invalidValue, "\(label)") { _ = try sharedSecret(scalar, u) }
            } else {
                #expect(try sharedSecret(scalar, u) == hex(vector.shared), "\(label)")
            }
        }
    }
}

// MARK: - The field

@Suite struct Curve25519FieldTests {
    typealias Field = Curve25519Field

    static let p: [UInt64] = [0xFFFF_FFFF_FFFF_FFED, .max, .max, .max >> 1]

    /// `limbs` (any count) mod p by schoolbook steps: everything from bit 256 up times 38 added back until it's gone,
    /// then p subtracted while it fits.
    static func reduced(_ limbs: [UInt32]) -> [UInt64] {
        var value = limbs
        while value.count > 8 {
            var next = Array(value.prefix(8)) + [0]
            var carry: UInt64 = 0
            for index in 0..<max(9, value.count - 8) {
                let high = index + 8 < value.count ? UInt64(value[index + 8]) : 0
                if index == next.count { next.append(0) }
                let sum = UInt64(next[index]) + high * 38 + carry
                next[index] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            if carry > 0 { next.append(UInt32(carry)) }
            while next.count > 8, next.last == 0 {
                next.removeLast()
            }
            value = next
        }
        var words = (0..<4).map { UInt64(value[2 * $0]) | UInt64(value[2 * $0 + 1]) << 32 }
        while !words.reversed().lexicographicallyPrecedes(p.reversed()) {
            var borrow: UInt64 = 0
            for index in 0..<4 {
                let (first, under) = words[index].subtractingReportingOverflow(p[index])
                let (second, under2) = first.subtractingReportingOverflow(borrow)
                words[index] = second
                borrow = under || under2 ? 1 : 0
            }
        }
        return words
    }

    static func halves(_ words: [UInt64]) -> [UInt32] { words.flatMap { [UInt32(truncatingIfNeeded: $0), UInt32($0 >> 32)] } }

    /// a·b + c, unreduced.
    static func product(_ a: [UInt64], _ b: [UInt64], plus c: [UInt64] = [0]) -> [UInt32] {
        let a = halves(a), b = halves(b)
        var result = halves(c) + [UInt32](repeating: 0, count: a.count + b.count + 1 - 2 * c.count)
        for (i, x) in a.enumerated() {
            var carry: UInt64 = 0
            for (j, y) in b.enumerated() {
                let sum = UInt64(x) * UInt64(y) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var index = i + b.count
            while carry > 0 {
                let sum = UInt64(result[index]) + carry
                result[index] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
                index += 1
            }
        }
        return result
    }

    static func field(_ words: [UInt64]) -> Field { Field(words: [words[0], words[1], words[2], words[3]]) }
    static func words(_ value: Field) -> [UInt64] { let words = value.canonicalWords; return (0..<4).map { words[$0] } }

    /// Limbs where the carries and folds meet their edges: 0, 1, p ± k, 2²⁵⁵ ± k, each limb all ones or alone, and the
    /// largest of all.
    static let edges: [[UInt64]] = {
        let max = UInt64.max, top = UInt64(1) << 63
        return [
            [0, 0, 0, 0], [1, 0, 0, 0], [19, 0, 0, 0], [38, 0, 0, 0], [max, 0, 0, 0], [0, max, 0, 0], [0, 0, max, 0], [0, 0, 0, max >> 1],
            [0, 0, 0, 1 << 62], [p[0] - 1, max, max, max >> 1], p, [p[0] + 1, max, max, max >> 1], [max, max, max, max >> 1],
            [0, 0, 0, top], [18, 0, 0, top], [1 << 24 - 1, 0, 0, top], // The largest tight value.
            [max - 38, max, max, max], [max - 37, max, max, max], [max, max, max, max], [0, max, max, max], [max, max, max, top],
        ]
    }()

    /// The tight ones: below 2²⁵⁵ + 2²⁴.
    static let tight = edges.filter { $0[3] < 1 << 63 || $0[3] == 1 << 63 && $0[1] == 0 && $0[2] == 0 && $0[0] < 1 << 24 }

    @Test func productsAtTheEdges() {
        for a in Self.edges {
            #expect(Self.words(Self.field(a)) == Self.reduced(Self.halves(a)), "\(a)")
            #expect(Self.words(Self.field(a).squared) == Self.reduced(Self.product(a, a)), "\(a)²")
            for b in Self.edges {
                #expect(Self.words(Self.field(a) * Self.field(b)) == Self.reduced(Self.product(a, b)), "\(a) × \(b)")
                for k: UInt64 in [9, 121_665, 1 << 17 - 1] {
                    #expect(Self.words(Self.field(a).adding(Self.field(b), times: k)) == Self.reduced(Self.product(b, [k], plus: a)), "\(a) + \(k) × \(b)")
                }
            }
        }
    }

    /// Sums and differences of tight values, used at once as products' operands (a − b is a + (p − 1)·b).
    @Test func sumsAtTheEdges() {
        let minusOne: [UInt64] = [Self.p[0] - 1, .max, .max, .max >> 1]
        #expect(Self.tight.count == 16)
        for a in Self.tight {
            for b in Self.tight {
                #expect(Self.words(Self.field(a) + Self.field(b)) == Self.reduced(Self.product(b, [1], plus: a)), "\(a) + \(b)")
                #expect(Self.words(Self.field(a) - Self.field(b)) == Self.reduced(Self.product(b, minusOne, plus: a)), "\(a) − \(b)")
            }
        }
    }

    /// a·a⁻¹ is 1, and 0 has the inverse 0.
    @Test func inverses() {
        for a in Self.edges {
            let value = Self.field(a), canonical = Self.words(value)
            #expect(Self.words(value * value.inverted) == (canonical == [0, 0, 0, 0] ? canonical : [1, 0, 0, 0]), "\(a)⁻¹")
        }
    }
}

#if HardwareCrypto && arch(arm64) && !Portable

// MARK: - The field in vector registers, and the ladder that uses it

@Suite struct Curve25519PairTests {
    typealias Words = Curve25519FieldTests
    typealias Limbs = [Int64]

    static let minusOne: [UInt64] = [Words.p[0] - 1, .max, .max, .max >> 1]

    /// Ten limbs' value mod p, limb i counting 2^⌈25.5 i⌉, by schoolbook steps.
    static func value(_ limbs: Limbs) -> [UInt64] {
        // What's positive and what's negative apart, each below 2²⁵⁶ · 2⁶⁴.
        var sums = [[UInt64]](repeating: [0, 0, 0, 0], count: 2)
        for (index, limb) in limbs.enumerated() {
            let place = (51 * index + 1) / 2
            var power: [UInt64] = [0, 0, 0, 0]
            power[place / 64] = 1 << UInt64(place % 64)
            let side = limb < 0 ? 1 : 0
            sums[side] = Words.reduced(Words.product(power, [limb.magnitude], plus: sums[side]))
        }
        return Words.reduced(Words.product(sums[1], minusOne, plus: sums[0]))
    }

    static func times(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] { Words.reduced(Words.product(a, b)) }

    static func pair(_ a: Limbs, _ b: Limbs) -> Curve25519Pair {
        Curve25519Pair(limbs: InlineArray { Int32(a[$0]) }, InlineArray { Int32(b[$0]) })
    }

    static func limbs(_ pair: Curve25519Pair, _ element: Int) -> Limbs { let limbs = pair.limbs(element); return (0..<10).map { Int64(limbs[$0]) } }

    /// Limbs at the ends of −`even`…`even` and −`odd`…`odd`: all at one end, the two in turn, one alone, and the last carries' places (1, 4, 6, 9) apart.
    static func extremes(even: Int64, odd: Int64, negative: Bool = true) -> [Limbs] {
        func limbs(_ sign: (Int) -> Int64) -> Limbs { (0..<10).map { ($0 % 2 == 0 ? even : odd) * (negative ? sign($0) : max(sign($0), 0)) } }
        return [
            limbs { _ in 1 }, limbs { _ in -1 }, limbs { _ in 0 }, limbs { $0 % 2 == 0 ? 1 : -1 }, limbs { $0 % 2 == 0 ? -1 : 1 }, limbs { $0 == 0 ? 1 : 0 },
            limbs { $0 == 9 ? 1 : 0 }, limbs { $0 == 9 ? 1 : -1 }, limbs { $0 == 0 ? -1 : 1 }, limbs { $0 < 5 ? 1 : -1 }, limbs { $0 < 5 ? -1 : 1 },
            limbs { [1, 4, 6, 9].contains($0) ? 1 : -1 }, limbs { $0 % 4 < 2 ? 1 : -1 },
        ]
    }

    /// What a product's and a square's limbs may be (Curve25519Pair.swift), which the next operation's bounds start from.
    static func isReduced(_ limbs: Limbs, least: Int64) -> Bool {
        limbs.enumerated().allSatisfy { index, limb in limb >= least && limb < (1 << (index % 2 == 0 ? 26 : 25)) + 1 << 12 }
    }

    @Test func productsAtTheLimbsExtremes() {
        let first = Self.extremes(even: 1 << 27 + 1 << 13, odd: 1 << 26 + 1 << 13), second = Self.extremes(even: 1 << 26, odd: 1 << 26)
        for (i, f) in first.enumerated() {
            for (j, g) in second.enumerated() {
                // The neighbours beside them, so that neither element's products reach the other's.
                let f2 = first[(i + 1) % first.count], g2 = second[(j + 3) % second.count]
                let product = Self.pair(f, f2) * Self.pair(g, g2)
                #expect(Self.value(Self.limbs(product, 0)) == Self.times(Self.value(f), Self.value(g)), "\(f) × \(g)")
                #expect(Self.value(Self.limbs(product, 1)) == Self.times(Self.value(f2), Self.value(g2)), "\(f2) × \(g2)")
                #expect(Self.isReduced(Self.limbs(product, 0), least: -1 << 12) && Self.isReduced(Self.limbs(product, 1), least: -1 << 12))
            }
        }
    }

    @Test func squaresAtTheLimbsExtremes() {
        let values = Self.extremes(even: 1 << 26 + 1 << 12, odd: 1 << 25 + 1 << 12)
        for (i, f) in values.enumerated() {
            for f2 in [values[(i + 1) % values.count], values[(i + 4) % values.count]] {
                let square = Self.pair(f, f2).squared
                #expect(Self.value(Self.limbs(square, 0)) == Self.times(Self.value(f), Self.value(f)), "\(f)²")
                #expect(Self.value(Self.limbs(square, 1)) == Self.times(Self.value(f2), Self.value(f2)), "\(f2)²")
                #expect(Self.isReduced(Self.limbs(square, 0), least: 0) && Self.isReduced(Self.limbs(square, 1), least: 0))
            }
        }
    }

    @Test func productsByASharedFactor() {
        let values = Self.extremes(even: 1 << 26 + 1 << 12, odd: 1 << 25 + 1 << 12, negative: false)
        for u in Words.edges where u[3] < 1 << 63 {
            let multiplier = Curve25519Multiplier(Words.field(u))
            for (i, t) in values.enumerated() {
                let product = multiplier.timesSecond(of: Self.pair(values[(i + 1) % values.count], t)), limbs = (0..<10).map { product[$0] }
                #expect(Self.value(limbs) == Self.times(u, Self.value(t)), "\(u) × \(t)")
                #expect(limbs.enumerated().allSatisfy { index, limb in limb >= 0 && limb < (1 << (index % 2 == 0 ? 26 : 25)) + 1 << 13 })
            }
        }
    }

    static func words(_ bytes: [UInt64]) -> InlineArray<4, UInt64> { [bytes[0], bytes[1], bytes[2], bytes[3]] }

    /// The two ladders against each other.
    static func laddersAgree(_ scalar: [UInt64], _ u: [UInt64]) -> Bool {
        let lanes = X25519.multiplyAsBuilt(words(u), by: words(scalar)), general = X25519.multiplyInWords(words(u), by: words(scalar))
        return (0..<4).allSatisfy { lanes[$0] == general[$0] }
    }

    /// u at the field's edges (not reduced, and with a top bit that's ignored, too), scalars of all zeros, all ones, and bits in turn.
    @Test func laddersAtTheEdges() {
        let scalars: [[UInt64]] = [[0, 0, 0, 0], [.max, .max, .max, .max], [0x5555_5555_5555_5555, 0xAAAA_AAAA_AAAA_AAAA, 0x3333_3333_3333_3333, 0x0F0F_0F0F_0F0F_0F0F]]
        for (index, u) in Words.edges.enumerated() {
            #expect(Self.laddersAgree(scalars[index % 3], u), "\(u)")
        }
    }

    @Test func laddersOfRandomValues() {
        var generator = SplitMix64(seed: 20_270_101)
        for _ in 0..<8 {
            let scalar = (0..<4).map { _ in generator.next() }, u = (0..<4).map { _ in generator.next() }
            #expect(Self.laddersAgree(scalar, u), "\(scalar), \(u)")
        }
    }
}

@Suite(.bulk) struct Curve25519PairBulkTests {
    @Test func laddersAgree() {
        var generator = SplitMix64(seed: 255_19)
        for turn in 0..<40_000 {
            let scalar = (0..<4).map { _ in generator.next() }
            var u = (0..<4).map { _ in generator.next() }
            // Every fourth with limbs of all ones or all zeros, by a bit of the turn each.
            if turn % 4 == 0 {
                for limb in 0..<4 {
                    u[limb] = turn >> (2 + limb) & 1 == 0 ? 0 : .max
                }
                u[0] ^= UInt64(turn % 128)
            }
            #expect(Curve25519PairTests.laddersAgree(scalar, u), "\(scalar), \(u)")
        }
    }

    /// Limbs at random between their bounds.
    @Test func productsOfRandomLimbs() {
        var generator = SplitMix64(seed: 26_25)
        func limbs(even: Int64, odd: Int64) -> [Int64] { (0..<10).map { $0 % 2 == 0 ? .random(in: -even...even, using: &generator) : .random(in: -odd...odd, using: &generator) } }
        typealias Tests = Curve25519PairTests
        for _ in 0..<20_000 {
            let f = limbs(even: 1 << 27 + 1 << 13, odd: 1 << 26 + 1 << 13), g = limbs(even: 1 << 26, odd: 1 << 26)
            let s = limbs(even: 1 << 26 + 1 << 12, odd: 1 << 25 + 1 << 12)
            #expect(Tests.value(Tests.limbs(Tests.pair(f, s) * Tests.pair(g, s), 0)) == Tests.times(Tests.value(f), Tests.value(g)), "\(f) × \(g)")
            #expect(Tests.value(Tests.limbs(Tests.pair(f.map { $0 / 4 }, s).squared, 1)) == Tests.times(Tests.value(s), Tests.value(s)), "\(s)²")
        }
    }
}
#endif
