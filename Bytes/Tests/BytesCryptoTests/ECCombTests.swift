import BytesCrypto
import BytesTesting
import Crypto
import Foundation
import Testing

/// The generator's precomputed tables and the comb that multiplies by them, and the variable-base ladder: the literal
/// tables are what the curves' arithmetic makes, and k·G through the comb and k·P through the ladder are CryptoKit's
/// for scalars that reach every digit and window case.
@Suite struct ECCombTests {
    @Test func generatorTablesMatch() {
        let computed = ECGeneratorTables.all, literal = ECGeneratorTables.literal
        #expect(computed.count == literal.count)
        for (made, written) in zip(computed, literal) {
            #expect(made.name == written.name)
            #expect(made.values == written.values, "\(made.name): regenerate with `swift run -c release CryptoTables`")
        }
    }

    /// P-256's order n.
    static let order: [UInt8] = Array(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    /// P-384's order n.
    static let order384: [UInt8] = Array(
        hex: "ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973"
    )

    static let scalars = edgeScalars(order: order)
    static let scalars384 = edgeScalars(order: order384)

    /// Scalars for the comb and the ladder: small ones, ones near n (k = n − 2|d|, the only candidates for the ladder's
    /// doubling case, which both curves' orders keep from happening: see `JacobianPoint.multiply`),
    /// every power of two, and patterns whose Booth digits are at the recodings' extremes or alternate sign in every
    /// window.
    static func edgeScalars(order: [UInt8]) -> [[UInt8]] {
        let size = order.count
        var scalars: [[UInt8]] = []
        for value in 1...70 {
            scalars.append(bigEndian(UInt64(value), size: size))
        }
        for offset in 1...70 {
            scalars.append(subtract(order, UInt64(offset)))
        }
        for bit in 0..<(8 * size) {
            var bytes = [UInt8](repeating: 0, count: size)
            bytes[size - 1 - bit / 8] = 1 << (bit % 8)
            scalars.append(bytes)
        }
        // 0x7F…, 0x80…, alternating 0x55/0xAA and 0x40/0xBF patterns: digits at the recoding's extremes, every window.
        for pattern: UInt8 in [0x7F, 0x80, 0x55, 0xAA, 0x40, 0xBF, 0x3F, 0xC0, 0x1F, 0xE0] {
            var bytes = [UInt8](repeating: pattern, count: size)
            bytes[0] = pattern & 0x7F // below n
            scalars.append(bytes)
        }
        // Around (n − 1) / 2, where the combs turn from k to n − k.
        for offset in 0..<4 {
            scalars.append(subtract(half(order), UInt64(offset)))
            scalars.append(subtract(half(order, plus: 4), UInt64(offset)))
        }
        var state: UInt64 = 0x1234_5678
        for _ in 0..<64 {
            var bytes = [UInt8](repeating: 0, count: size)
            for index in 0..<size {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index] = UInt8(truncatingIfNeeded: state >> 56)
            }
            bytes[0] &= 0x7F
            scalars.append(bytes)
        }
        return scalars
    }

    /// (n − 1) / 2 + `plus`, for an odd n.
    static func half(_ order: [UInt8], plus: UInt8 = 0) -> [UInt8] {
        var carry: UInt8 = 0
        var result = order.map { byte in
            defer { carry = byte << 7 }
            return byte >> 1 | carry
        }
        // (No carry: both orders' halves end in a low byte below 0xFC.)
        result[result.count - 1] += plus
        return result
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    @Test func publicKeysMatchCryptoKit() throws {
        for scalar in Self.scalars {
            let ours = try BytesCrypto.P256.PrivateKey(rawRepresentation: scalar.span.bytes).publicKey.x963Representation
            let theirs = try Crypto.P256.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation
            #expect(ours == Array(theirs), "\(Self.hex(scalar))")
        }
    }

    /// The variable-base ladder (ECDH) over the edge scalars, against a fixed peer.
    @Test func p256SharedSecretsMatchCryptoKit() throws {
        let peer = try Crypto.P256.KeyAgreement.PrivateKey(rawRepresentation: Self.scalars[Self.scalars.count - 1]).publicKey
        let ourPeer = try BytesCrypto.P256.PublicKey(x963Representation: Array(peer.x963Representation).span.bytes)
        for scalar in Self.scalars {
            let ours = try BytesCrypto.P256.PrivateKey(rawRepresentation: scalar.span.bytes).sharedSecret(with: ourPeer).array
            let theirs = try Crypto.P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
                .sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Array($0) }
            #expect(ours == theirs, "\(Self.hex(scalar))")
        }
    }

    /// P-384's edge scalars a debug build gets through quickly (its ladder takes about 150 ms there): k = n − 2|d| at
    /// |d| = 1 and 16 (the doubling case's only candidates, which P-384's order rules out) and their neighbors, the
    /// smallest, the top bit, a pattern, a random one.
    /// ``ECCombBulkTests`` runs all of them.
    static var fastScalars384: [[UInt8]] {
        let near = [1, 2, 3, 4, 32, 33].map { subtract(order384, UInt64($0)) }
        let middle = (0...4).map { half(order384, plus: $0) } + (1...2).map { subtract(half(order384), $0) }
        return near + middle + [scalars384[0], scalars384[1], scalars384[70 + 70 + 383], scalars384[scalars384.count - 70],
                                scalars384[scalars384.count - 1]]
    }

    @Test func p384PublicKeysAndSharedSecretsMatchCryptoKit() throws { try Self.p384Check(Self.fastScalars384) }

    /// Every scalar for a signed comb, `scalars` first: the edges, n − 1 and 0 (which keys refuse), the scalars whose digits are a block's
    /// first and last entries alone (the others' at their extremes), and random ones.
    static func combScalars(_ scalars: [[UInt8]], size: Int) -> [[UInt8]] {
        var scalars = scalars
        for block in 0..<((size + 2) / 3) {
            for pattern: UInt64 in [0x00_0001, 0xFF_FFFF, 0x11_1111, 0x88_8888, 0xEE_EEEE, 0x77_7777, 0xF0_0000, 0x0F_FFFF] {
                var bytes = [UInt8](repeating: 0, count: size)
                for byte in 0..<3 where size - 1 - 3 * block - byte >= 0 {
                    bytes[size - 1 - 3 * block - byte] = UInt8(truncatingIfNeeded: pattern >> UInt64(8 * byte))
                }
                // Below n, and not the 0 that a pattern cut off at the top leaves (`combCheck` checks 0 by itself).
                if bytes[0] < 0xFF, bytes.contains(where: { $0 != 0 }) { scalars.append(bytes) }
            }
        }
        return scalars
    }

    /// k·G by the comb against the ladder's, and that no addition in it met equal points, which the comb's formula can't add; 0 too.
    static func combCheck(_ scalars: [[UInt8]], size: Int, _ check: (RawSpan) -> (comb: [UInt8]?, ladder: [UInt8]?, metEqualPoints: Bool)) {
        for scalar in scalars {
            let result = check(scalar.span.bytes)
            #expect(result.comb != nil && result.comb == result.ladder, "\(hex(scalar))")
            #expect(!result.metEqualPoints, "\(hex(scalar))")
        }
        let zero = check([UInt8](repeating: 0, count: size).span.bytes)
        #expect(zero.comb == nil && zero.ladder == nil && !zero.metEqualPoints)
    }

    @Test func p256CombMatchesLadder() {
        let scalars = Self.edgeScalars(order: Self.order)
        Self.combCheck(stride(from: 0, to: scalars.count, by: 7).map { scalars[$0] }, size: 32, ECGeneratorTables.checkP256Comb)
    }

    @Test func p384CombMatchesLadder() { Self.combCheck(Self.fastScalars384, size: 48, ECGeneratorTables.checkP384Comb) }

    static func p384Check(_ scalars: [[UInt8]]) throws {
        let peer = try Crypto.P384.KeyAgreement.PrivateKey(rawRepresentation: Self.scalars384[Self.scalars384.count - 1])
            .publicKey
        let ourPeer = try BytesCrypto.P384.PublicKey(x963Representation: Array(peer.x963Representation).span.bytes)
        for scalar in scalars {
            let ours = try BytesCrypto.P384.PrivateKey(rawRepresentation: scalar.span.bytes)
            let theirs = try Crypto.P384.KeyAgreement.PrivateKey(rawRepresentation: scalar)
            #expect(ours.publicKey.x963Representation == Array(theirs.publicKey.x963Representation), "\(Self.hex(scalar))")
            let secret = try theirs.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Array($0) }
            #expect(ours.sharedSecret(with: ourPeer).array == secret, "\(Self.hex(scalar))")
        }
    }

    static func bigEndian(_ value: UInt64, size: Int) -> [UInt8] {
        [UInt8](repeating: 0, count: size - 8) + (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) }
    }

    static func subtract(_ value: [UInt8], _ amount: UInt64) -> [UInt8] {
        var result = value
        var borrow = amount
        for index in (0..<value.count).reversed() where borrow > 0 {
            let difference = Int(result[index]) - Int(borrow & 0xFF)
            result[index] = UInt8(truncatingIfNeeded: difference)
            borrow = (borrow >> 8) + (difference < 0 ? 1 : 0)
        }
        return result
    }
}

/// The combs and P-384's ladder over every edge scalar (about 600 a curve: minutes in a debug build).
@Suite(.bulk) struct ECCombBulkTests {
    @Test func p384PublicKeysAndSharedSecretsMatchCryptoKit() throws { try ECCombTests.p384Check(ECCombTests.scalars384) }
    @Test func p256CombMatchesLadder() {
        let scalars = ECCombTests.combScalars(ECCombTests.edgeScalars(order: ECCombTests.order), size: 32)
        ECCombTests.combCheck(scalars, size: 32, ECGeneratorTables.checkP256Comb)
    }

    @Test func p384CombMatchesLadder() {
        ECCombTests.combCheck(ECCombTests.combScalars(ECCombTests.scalars384, size: 48), size: 48, ECGeneratorTables.checkP384Comb)
    }
}

extension [UInt8] {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self = bytes
    }
}
