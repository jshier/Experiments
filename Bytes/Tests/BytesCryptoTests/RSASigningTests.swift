import Bytes
import BytesCrypto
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
