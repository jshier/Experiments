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
