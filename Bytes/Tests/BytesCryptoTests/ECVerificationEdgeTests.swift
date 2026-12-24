import BytesCrypto
import Testing

/// ECDSA verification with chosen u₁ = e/s and u₂ = r/s and a chosen private key d: small and colliding values, so
/// that u₁G + u₂Q's accumulator equals or is opposite to a table entry (the mixed additions' doubling and identity
/// cases) and the sum is the identity (review 2026-12-24). The signature for each is made from the scalars:
/// R = (u₁ + u₂d)G, r = x(R) mod n, s = r/u₂, e = u₁s.
@Suite struct ECVerificationEdgeTests {
    static let order: [UInt64] = [0xF3B9_CAC2_FC63_2551, 0xBCE6_FAAD_A717_9E84, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000]

    /// k, or n − (−k) for negative k, as a scalar.
    static func scalar(_ k: Int) -> P256Scalar {
        var words: InlineArray<6, UInt64> = [UInt64(k.magnitude), 0, 0, 0, 0, 0]
        if k < 0 {
            var borrow: UInt64 = 0
            for index in 0..<4 {
                let (first, under1) = order[index].subtractingReportingOverflow(words[index])
                let (second, under2) = first.subtractingReportingOverflow(borrow)
                words[index] = second
                borrow = under1 || under2 ? 1 : 0
            }
        }
        return P256Scalar(canonicalWords: words)!
    }

    /// The scalar's 32 big-endian bytes.
    static func bytes(_ value: P256Scalar) -> [UInt8] {
        let words = value.canonicalWords
        return (0..<4).reversed().flatMap { index in (0..<8).reversed().map { UInt8(truncatingIfNeeded: words[index] &>> UInt64($0 * 8)) } }
    }

    static func isZero(_ value: P256Scalar) -> Bool {
        let words = value.canonicalWords
        return words[0] | words[1] | words[2] | words[3] == 0
    }

    /// (signature, digest) with the given u₁ and u₂ for the key d; nil when R is the identity (no such signature).
    static func signature(u1: P256Scalar, u2: P256Scalar, d: P256Scalar) throws -> (raw: [UInt8], digest: [UInt8])? {
        let k = u1 + u2 * d
        guard !isZero(k) else { return nil }
        let point = try Array(P256.PrivateKey(rawRepresentation: bytes(k).span.bytes).publicKey.x963Representation)
        var xWords: InlineArray<6, UInt64> = [0, 0, 0, 0, 0, 0]
        for index in 0..<4 {
            xWords[3 &- index] = point[1 + index * 8..<9 + index * 8].reduce(0) { $0 &<< 8 | UInt64($1) }
        }
        // x ≥ n has probability about 2⁻¹²⁸: none of these points.
        let r = try #require(P256Scalar(canonicalWords: xWords))
        let s = r * u2.inverted
        return (bytes(r) + bytes(s), bytes(u1 * s))
    }

    @Test func smallAndCollidingCombinations() throws {
        let multipliers = [1, 2, 3, 15, 16, 127, 128, -1, -2, -3]
        var verified = 0, identities = 0
        for dValue in [1, 2, 3, -1, -3] {
            let d = Self.scalar(dValue)
            let publicKey = try P256.PrivateKey(rawRepresentation: Self.bytes(d).span.bytes).publicKey
            for u1Value in multipliers {
                for u2Value in multipliers {
                    let u1 = Self.scalar(u1Value), u2 = Self.scalar(u2Value)
                    if let (raw, digest) = try Self.signature(u1: u1, u2: u2, d: d) {
                        let signature = try P256.Signature(rawRepresentation: raw.span.bytes)
                        let valid = publicKey.isValidSignature(signature, digest: digest.span.bytes)
                        #expect(valid, "u₁ \(u1Value), u₂ \(u2Value), d \(dValue)")
                        var wrong = digest
                        wrong[31] ^= 1
                        let validWrong = publicKey.isValidSignature(signature, digest: wrong.span.bytes)
                        #expect(!validWrong, "u₁ \(u1Value) + 1/s, u₂ \(u2Value), d \(dValue)")
                        verified += 1
                    } else {
                        // u₁G + u₂Q is the identity: any r and s = r/u₂, e = u₁s gives these u's, and must fail.
                        let r = Self.scalar(1), s = r * u2.inverted
                        let signature = try P256.Signature(rawRepresentation: (Self.bytes(r) + Self.bytes(s)).span.bytes)
                        let validIdentity = publicKey.isValidSignature(signature, digest: Self.bytes(u1 * s).span.bytes)
                        #expect(!validIdentity, "identity: u₁ \(u1Value), u₂ \(u2Value), d \(dValue)")
                        identities += 1
                    }
                }
            }
        }
        #expect(identities > 0 && verified > 400)
    }
}
