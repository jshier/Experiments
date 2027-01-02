import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import Testing
#if canImport(Security)
import Security
#endif

// RSA private keys and signing: keys Security generates (PKCS #1, and wrapped here in PKCS #8), PKCS #1 v1.5
// signatures byte for byte against Security's (the scheme is deterministic), PSS signatures verified by Security and by
// our verifier both ways, a wrong CRT exponent caught by the check against the public key, and malformed keys.

@Suite struct RSASigningTests {
    /// DER of an element: tag, length (short or long form), contents.
    static func element(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
        let count = contents.count
        if count < 128 { return [tag, UInt8(count)] + contents }
        if count < 256 { return [tag, 0x81, UInt8(count)] + contents }
        return [tag, 0x82, UInt8(count >> 8), UInt8(count & 0xFF)] + contents
    }

    /// An unsigned INTEGER's DER from a big-endian magnitude.
    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop { $0 == 0 })
        if bytes.isEmpty || bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return element(0x02, bytes)
    }

    /// The magnitudes of a SEQUENCE of INTEGERs (an RSAPrivateKey's).
    static func integers(_ der: [UInt8]) -> [[UInt8]] {
        func length(_ at: inout Int) -> Int {
            let first = Int(der[at]); at += 1
            if first < 128 { return first }
            var value = 0
            for _ in 0..<(first & 0x7F) {
                value = value << 8 | Int(der[at]); at += 1
            }
            return value
        }
        var at = 1
        _ = length(&at)
        var values: [[UInt8]] = []
        while at < der.count {
            at += 1
            let count = length(&at)
            values.append(Array(der[at..<(at + count)]))
            at += count
        }
        return values
    }

    /// PKCS #8 around a PKCS #1 key.
    static func pkcs8(_ pkcs1: [UInt8]) -> [UInt8] {
        let algorithm = element(0x30, element(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + [0x05, 0x00])
        return element(0x30, [0x02, 0x01, 0x00] + algorithm + element(0x04, pkcs1))
    }

    static func privateKey(_ der: [UInt8]) throws(BytesError) -> RSA.PrivateKey { try RSA.PrivateKey(derRepresentation: der.span.bytes) }

    #if canImport(Security)
    /// A Security key pair and its PKCS #1 DER.
    static func securityKey(bits: Int) throws -> (SecKey, [UInt8]) {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: bits] as CFDictionary
        let key = try #require(SecKeyCreateRandomKey(attributes, nil))
        let der = try #require(SecKeyCopyExternalRepresentation(key, nil)) as Data
        return (key, [UInt8](der))
    }

    @Test(arguments: [2048, 3072, 4096])
    func againstSecurity(bits: Int) throws {
        let (secKey, der) = try Self.securityKey(bits: bits)
        let key = try Self.privateKey(der)
        let fromPKCS8 = try Self.privateKey(Self.pkcs8(der))
        #expect(key.publicKey == fromPKCS8.publicKey)
        let secPublic = try #require(SecKeyCopyPublicKey(secKey))
        let publicDER = try #require(SecKeyCopyExternalRepresentation(secPublic, nil)) as Data
        #expect(key.publicKey.pkcs1DERRepresentation == [UInt8](publicDER))
        for (index, algorithm) in [RSA.DigestAlgorithm.sha256, .sha384, .sha512].enumerated() {
            let message = [UInt8](repeating: UInt8(index), count: 100 + bits / 64)
            // PKCS #1 v1.5: deterministic, so byte for byte.
            let ours = try key.signature(for: message.span.bytes, digestAlgorithm: algorithm)
            let pkcs1: SecKeyAlgorithm = [.rsaSignatureMessagePKCS1v15SHA256, .rsaSignatureMessagePKCS1v15SHA384, .rsaSignatureMessagePKCS1v15SHA512][index]
            let theirs = try #require(SecKeyCreateSignature(secKey, pkcs1, Data(message) as CFData, nil)) as Data
            #expect(ours == [UInt8](theirs), "PKCS #1 v1.5 \(algorithm) at \(bits) bits")
            // PSS: random salts, so each verifies the other's.
            let parameters = RSA.PSSParameters(digestAlgorithm: algorithm)
            let pss = try key.pssSignature(for: message.span.bytes, parameters: parameters)
            let pssAlgorithm: SecKeyAlgorithm = [.rsaSignatureMessagePSSSHA256, .rsaSignatureMessagePSSSHA384, .rsaSignatureMessagePSSSHA512][index]
            #expect(SecKeyVerifySignature(secPublic, pssAlgorithm, Data(message) as CFData, Data(pss) as CFData, nil), "PSS \(algorithm) at \(bits) bits")
            #expect(Self.verifiesPSS(key.publicKey, pss, message, parameters))
            let theirPSS = try #require(SecKeyCreateSignature(secKey, pssAlgorithm, Data(message) as CFData, nil)) as Data
            #expect(Self.verifiesPSS(key.publicKey, [UInt8](theirPSS), message, parameters))
            // A changed message fails.
            var other = message
            other[0] ^= 1
            #expect(!Self.verifiesPSS(key.publicKey, pss, other, parameters))
        }
        // A salt of 0 and the longest the modulus allows.
        let message = [UInt8](repeating: 7, count: 33)
        let k = key.publicKey.modulusByteCount
        for salt in [0, k - 32 - 2 - 1] {
            let parameters = RSA.PSSParameters(digestAlgorithm: .sha256, saltByteCount: salt)
            let pss = try key.pssSignature(for: message.span.bytes, parameters: parameters)
            #expect(Self.verifiesPSS(key.publicKey, pss, message, parameters), "salt \(salt)")
        }
        let tooLong = RSA.PSSParameters(digestAlgorithm: .sha256, saltByteCount: k)
        #expect(throws: BytesError.self) { _ = try key.pssSignature(for: message.span.bytes, parameters: tooLong) }
    }

    static func verifiesPSS(_ key: RSA.PublicKey, _ signature: [UInt8], _ message: [UInt8], _ parameters: RSA.PSSParameters) -> Bool {
        key.isValidPSSSignature(signature.span.bytes, for: message.span.bytes, parameters: parameters)
    }

    /// A wrong dp (still below p) makes a wrong half of the CRT: the check against the public key refuses it.
    @Test func faultCaught() throws {
        let (_, der) = try Self.securityKey(bits: 2048)
        var values = Self.integers(der)
        values[6][values[6].count - 1] ^= 2 // dp
        let broken = Self.element(0x30, values.flatMap { Self.integer($0) })
        let key = try Self.privateKey(broken)
        #expect(throws: BytesError.invalidValue) { _ = try key.signature(for: [UInt8](repeating: 1, count: 5).span.bytes, digestAlgorithm: .sha256) }
    }

    @Test func malformedKeys() throws {
        let (_, der) = try Self.securityKey(bits: 2048)
        for cut in stride(from: 0, to: der.count, by: 7) {
            #expect(throws: BytesError.self) { _ = try Self.privateKey(Array(der[0..<cut])) }
        }
        var values = Self.integers(der)
        // p·q ≠ n.
        var wrongP = values
        wrongP[4][wrongP[4].count - 1] ^= 2
        #expect(throws: BytesError.self) { _ = try Self.privateKey(Self.element(0x30, wrongP.flatMap { Self.integer($0) })) }
        // A multi-prime version.
        values[0] = [1]
        #expect(throws: BytesError.self) { _ = try Self.privateKey(Self.element(0x30, values.flatMap { Self.integer($0) })) }
        // A 1024-bit key isn't one signing supports.
        let (_, small) = try Self.securityKey(bits: 1024)
        #expect(throws: BytesError.self) { _ = try Self.privateKey(small) }
    }
    #endif
}

/// A signature's two exponentiations in lanes against the same in the general registers, modulo any odd numbers.
@Suite struct RSALanesTests {
    static func agree(_ value: [UInt64], _ p: [UInt64], _ q: [UInt64], _ dp: [UInt64], _ dq: [UInt64]) -> Bool {
        RSALimbs.powers(inLanes: true, of: value, p: p, q: q, dp: dp, dq: dq) == RSALimbs.powers(inLanes: false, of: value, p: p, q: q, dp: dp, dq: dq)
    }

    /// Of `count` limbs: random, or at an end: all ones, the least with that many bits, and runs of ones and zeros that carry through the lanes' limbs.
    static func modulus(_ kind: Int, _ count: Int, _ generator: inout SplitMix64) -> [UInt64] {
        var limbs: [UInt64] = switch kind {
        case 0: [UInt64](repeating: .max, count: count)
        case 1: [1] + [UInt64](repeating: 0, count: count - 2) + [1 << 63]
        case 2: (0..<count).map { $0 % 2 == 0 ? .max : 0 }
        case 3: (0..<count).map { $0 < count / 2 ? .max : $0 == count - 1 ? 1 : 0 }
        default: (0..<count).map { _ in generator.next() }
        }
        limbs[0] |= 1
        limbs[count - 1] = max(limbs[count - 1], 1)
        return limbs
    }

    /// Below the modulus times 2^(64 · count): its upper half is below the modulus's top limb.
    static func value(_ kind: Int, _ p: [UInt64], _ q: [UInt64], _ generator: inout SplitMix64) -> [UInt64] {
        let count = p.count, top = min(p[count - 1], q[count - 1])
        switch kind {
        case 0: return [UInt64](repeating: 0, count: 2 * count)
        case 1: return [1] + [UInt64](repeating: 0, count: 2 * count - 1)
        case 2: return p + [UInt64](repeating: 0, count: count) // 0 modulo p.
        case 3: return [UInt64](repeating: .max, count: 2 * count - 1) + [top - 1]
        default: return (0..<(2 * count - 1)).map { _ in generator.next() } + [top > 1 ? generator.next() % (top - 1) : 0]
        }
    }

    static func exponent(_ kind: Int, _ count: Int, _ generator: inout SplitMix64) -> [UInt64] {
        switch kind {
        case 0: [UInt64](repeating: 0, count: count)
        case 1: [UInt64](repeating: .max, count: count)
        case 2: [1] + [UInt64](repeating: 0, count: count - 1)
        default: (0..<count).map { _ in generator.next() }
        }
    }

    @Test func aFewOfEach() {
        var generator = SplitMix64(seed: 2048)
        for kind in 0..<5 {
            let p = Self.modulus(kind, 16, &generator), q = Self.modulus((kind + 2) % 5, 16, &generator)
            let value = Self.value(kind, p, q, &generator)
            #expect(Self.agree(value, p, q, Self.exponent(kind, 16, &generator), Self.exponent((kind + 1) % 4, 16, &generator)), "\(kind): \(p), \(q)")
        }
    }
}

@Suite(.bulk) struct RSALanesBulkTests {
    @Test(arguments: [16, 24, 32]) func everyCombination(count: Int) {
        var generator = SplitMix64(seed: UInt64(count))
        typealias Tests = RSALanesTests
        for modulus in 0..<8 {
            for value in 0..<8 {
                for exponent in 0..<6 {
                    let p = Tests.modulus(modulus, count, &generator), q = Tests.modulus((modulus + value) % 8, count, &generator)
                    let dp = Tests.exponent(exponent, count, &generator), dq = Tests.exponent((exponent + value) % 6, count, &generator)
                    #expect(Tests.agree(Tests.value(value, p, q, &generator), p, q, dp, dq), "\(count) limbs: \(modulus), \(value), \(exponent)")
                }
            }
        }
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// The lanes' products and squares at their limbs' extremes, against the same in 128-bit integers: what whole exponentiations meet by chance only.
    @Test(arguments: [(40, 29, 38), (60, 28, 57), (80, 28, 76)]) func productsAtTheExtremes(count: Int, bits: Int, top: Int) {
        var generator = SplitMix64(seed: UInt64(count))
        let edge = 1 << (bits - 1), mask: Int128 = 1 << bits - 1
        /// A number of a kind: `extra` past the edges, zeros in its first limbs, and nothing past `top`, so that products fit as an exponentiation's do.
        func number(_ kind: Int, extra: Int, zeros: Int) -> [Int] {
            (0..<count).map { k in
                if k < zeros || k > top { return 0 }
                return switch kind {
                case 0: edge + extra
                case 1: -edge - extra
                case 2: generator.next() & 1 == 0 ? edge + extra : -edge - extra
                case 3: k % 2 == 0 ? edge + extra : -edge - extra
                case 4: generator.next() % 3 == 0 ? 0 : edge + extra
                default: Int.random(in: (-edge - extra)...(edge + extra), using: &generator)
                }
            }
        }
        /// Limbs between 0 and 2^bits, but the last.
        func normal(_ limbs: [Int128]) -> [Int128] {
            var limbs = limbs
            for k in 0..<(count - 1) {
                limbs[k + 1] += limbs[k] >> bits
                limbs[k] &= mask
            }
            return limbs
        }
        /// Montgomery's product, a limb of the multiple at a time; `multiple` is P + 1, and P is −1 modulo the first limbs.
        func product(_ a: [Int], _ b: [Int], _ multiple: [Int]) -> [Int128] {
            var t = [Int128](repeating: 0, count: 2 * count + 1)
            for i in 0..<count { for j in 0..<count { t[i + j] += Int128(a[i]) * Int128(b[j]) } }
            for i in 0..<count {
                let m = t[i] & mask
                for j in 0..<count { t[i + j] += m * Int128(multiple[j]) }
                t[i] -= m
                t[i + 1] += t[i] >> bits
            }
            return normal(Array(t[count..<(2 * count)]))
        }
        func lanes(_ p: [Int], _ q: [Int]) -> [SIMD4<Int32>] {
            stride(from: 0, to: count + 4, by: 2).map { k in
                k < count ? SIMD4(Int32(p[k]), Int32(q[k]), Int32(p[k + 1]), Int32(q[k + 1])) : .zero
            }
        }
        for turn in 0..<216 {
            let kinds = (turn % 6, turn / 6 % 6, turn / 36)
            let a = [number(kinds.0, extra: 64, zeros: 0), number((kinds.0 + 1) % 6, extra: 64, zeros: 0)]
            let b = [number(kinds.1, extra: 64, zeros: 0), number((kinds.1 + 2) % 6, extra: 64, zeros: 0)]
            var multiple = [number(kinds.2, extra: 0, zeros: 4), number((kinds.2 + 1) % 6, extra: 0, zeros: 4)]
            multiple[0][top] = 1
            multiple[1][top] = 1
            for isSquare in [false, true] {
                let result = RSALaneProducts.product(count, lanes(a[0], a[1]), isSquare ? nil : lanes(b[0], b[1]), multiple: lanes(multiple[0], multiple[1]))
                for lane in 0..<2 {
                    let limbs = (0..<count).map { Int128(result[$0 / 2][2 * ($0 % 2) + lane]) }
                    #expect(normal(limbs) == product(a[lane], isSquare ? a[lane] : b[lane], multiple[lane]), "turn \(turn), lane \(lane), square: \(isSquare)")
                    #expect(limbs.allSatisfy { abs($0) <= Int128(edge + 64) }, "turn \(turn), lane \(lane), square: \(isSquare)")
                }
                #expect(result[(count / 2)...].allSatisfy { $0 == .zero })
            }
        }
    }
    #endif

    @Test(arguments: [16, 24, 32]) func random(count: Int) {
        var generator = SplitMix64(seed: UInt64(1_000 + count))
        typealias Tests = RSALanesTests
        for _ in 0..<(count == 16 ? 2_000 : 400) {
            let p = Tests.modulus(9, count, &generator), q = Tests.modulus(9, count, &generator)
            #expect(Tests.agree(Tests.value(9, p, q, &generator), p, q, Tests.exponent(9, count, &generator), Tests.exponent(9, count, &generator)))
        }
    }
}
