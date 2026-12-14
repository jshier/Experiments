import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import Testing
#if canImport(Security)
import Security
#endif

// RSASSA-PSS verification: every vector of Wycheproof's 16 PSS sets (keys of 2048 to 4096 bits; every hash with every
// MGF1 hash in the misc sets; salts of 0 to 64 bytes; `id-RSASSA-PSS` keys with parameters, which must match), Security's
// signatures over random messages, and the restrictions an `id-RSASSA-PSS` key carries.

struct PSSVectors: Decodable {
    struct Group: Decodable {
        let keySize: Int
        let sha, mgf, mgfSha: String
        let sLen: Int
        let publicKeyDer: String
        let tests: [RSAVectors.Vector]
    }

    let testGroups: [Group]
}

enum PSSFile: String, CaseIterable, Sendable {
    case p2048sha256s0 = "rsa_pss_2048_sha256_mgf1_0_test.json"
    case p2048sha256s0params = "rsa_pss_2048_sha256_mgf1_0_params_test.json"
    case p2048sha256s32 = "rsa_pss_2048_sha256_mgf1_32_test.json"
    case p2048sha256s32params = "rsa_pss_2048_sha256_mgf1_32_params_test.json"
    case p2048sha384s48 = "rsa_pss_2048_sha384_mgf1_48_test.json"
    case p2048sha512mgf256params = "rsa_pss_2048_sha512_mgf1sha256_32_params_test.json"
    case p3072sha256s32 = "rsa_pss_3072_sha256_mgf1_32_test.json"
    case p3072sha256s32params = "rsa_pss_3072_sha256_mgf1_32_params_test.json"
    case p4096sha256s32 = "rsa_pss_4096_sha256_mgf1_32_test.json"
    case p4096sha384s48 = "rsa_pss_4096_sha384_mgf1_48_test.json"
    case p4096sha512s32 = "rsa_pss_4096_sha512_mgf1_32_test.json"
    case p4096sha512s32params = "rsa_pss_4096_sha512_mgf1_32_params_test.json"
    case p4096sha512s64 = "rsa_pss_4096_sha512_mgf1_64_test.json"
    case p4096sha512s64params = "rsa_pss_4096_sha512_mgf1_64_params_test.json"
    case misc = "rsa_pss_misc_test.json"
    case miscParams = "rsa_pss_misc_params_test.json"

    /// Whether the set's keys are `id-RSASSA-PSS` with parameters.
    var hasParameters: Bool { rawValue.hasSuffix("_params_test.json") }
}

extension RSA.PublicKey {
    func verifiesPSS(_ signature: [UInt8], message: [UInt8], _ parameters: RSA.PSSParameters) -> Bool {
        isValidPSSSignature(signature.span.bytes, for: message.span.bytes, parameters: parameters)
    }
}

@Suite struct RSAPSSTests {
    /// Every vector: valid ones verify, invalid ones (modified paddings, a PKCS #1 v1.5 signature) don't. Keys with
    /// parameters carry the group's; they refuse PKCS #1 v1.5 and other parameters.
    @Test(arguments: PSSFile.allCases)
    func wycheproof(_ file: PSSFile) throws {
        let vectors = try BytesCryptoTests.wycheproof(file.rawValue, as: PSSVectors.self)
        var checked = 0
        for group in vectors.testGroups {
            #expect(group.mgf == "MGF1")
            let digestAlgorithm = try #require(rsaDigestAlgorithm(group.sha))
            let maskAlgorithm = try #require(rsaDigestAlgorithm(group.mgfSha))
            let parameters = RSA.PSSParameters(digestAlgorithm: digestAlgorithm, maskDigestAlgorithm: maskAlgorithm, saltByteCount: group.sLen)
            let key = try RSA.PublicKey(der: hex(group.publicKeyDer))
            #expect(key.modulusBitCount == group.keySize)
            #expect(key.isPSSOnly == file.hasParameters, "\(file.rawValue)")
            if file.hasParameters {
                #expect(key.pssParameters == parameters, "\(file.rawValue): the key's parameters")
            }
            for vector in group.tests {
                let message = hex(vector.msg), signature = hex(vector.sig)
                let verified = key.verifiesPSS(signature, message: message, parameters)
                #expect(verified == (vector.result == "valid"), "\(file.rawValue) #\(vector.tcId) \(vector.comment) \(vector.flags)")
                if file.hasParameters {
                    // RFC 4055: such a key never verifies PKCS #1 v1.5 (its parameters: `keyRestrictions`).
                    #expect(!key.verifies(signature, message: message, parameters.digestAlgorithm))
                }
                checked += 1
            }
        }
        #expect(checked > 0)
    }

    /// Every set is whole, and each vector's result is valid or invalid (no "acceptable" ones to decide).
    @Test func wycheproofCounts() throws {
        var counts: [String: Int] = [:]
        for file in PSSFile.allCases {
            for group in try BytesCryptoTests.wycheproof(file.rawValue, as: PSSVectors.self).testGroups {
                for vector in group.tests {
                    counts[vector.result, default: 0] += 1
                }
            }
        }
        #expect(Set(counts.keys) == ["valid", "invalid"], "\(counts)")
    }

    /// Security's PSS signatures (salt as long as the digest, MGF1 over the same hash) verify; a changed message,
    /// signature, salt length, or hash doesn't.
    @Test(.appleReference("Security's RSA signatures"), arguments: [2048, 3072])
    func security(bits: Int) throws {
        #if canImport(Security)
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: bits] as CFDictionary
        let privateKey = try #require(SecKeyCreateRandomKey(attributes, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let pkcs1 = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        let key = try RSA.PublicKey(der: Array(pkcs1))
        var rng = SplitMix64(seed: UInt64(bits))
        let cases: [(RSA.DigestAlgorithm, SecKeyAlgorithm)] = [
            (.sha1, .rsaSignatureMessagePSSSHA1), (.sha224, .rsaSignatureMessagePSSSHA224),
            (.sha256, .rsaSignatureMessagePSSSHA256), (.sha384, .rsaSignatureMessagePSSSHA384),
            (.sha512, .rsaSignatureMessagePSSSHA512),
        ]
        for (index, (algorithm, securityAlgorithm)) in cases.enumerated() {
            let message = rng.bytes(index * 61)
            let signed = try #require(SecKeyCreateSignature(privateKey, securityAlgorithm, Data(message) as CFData, nil) as Data?)
            let signature = Array(signed)
            let parameters = RSA.PSSParameters(digestAlgorithm: algorithm)
            #expect(key.verifiesPSS(signature, message: message, parameters), "\(algorithm)")
            var changed = signature
            changed[changed.count / 2] ^= 1
            #expect(!key.verifiesPSS(changed, message: message, parameters))
            #expect(!key.verifiesPSS(signature, message: message + [0], parameters))
            #expect(!key.verifiesPSS(signature, message: message, RSA.PSSParameters(digestAlgorithm: algorithm, saltByteCount: 0)))
            let otherHash: RSA.DigestAlgorithm = algorithm == .sha256 ? .sha384 : .sha256
            #expect(!key.verifiesPSS(signature, message: message, RSA.PSSParameters(digestAlgorithm: otherHash)))
            // A PKCS #1 v1.5 check of a PSS signature fails, and an ordinary key isn't PSS-only.
            #expect(!key.verifies(signature, message: message, algorithm))
            #expect(!key.isPSSOnly)
        }
        #endif
    }

    /// A DER element: tag, definite length, contents.
    static func der(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
        let count = contents.count
        let length: [UInt8] = count < 0x80 ? [UInt8(count)] : count < 0x100 ? [0x81, UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
        return [tag] + length + contents
    }

    /// An `id-RSASSA-PSS` SubjectPublicKeyInfo for a PKCS #1 key, with RSASSA-PSS-params when `parameters` is given:
    /// SHA-256 or SHA-384 (MGF1 over the same) and the salt length.
    static func pssKey(_ pkcs1: [UInt8], parameters: (sha384: Bool, salt: Int)?) -> [UInt8] {
        var algorithm = der(0x06, hex("2a864886f70d01010a"))
        if let parameters {
            let hash = der(0x30, der(0x06, hex(parameters.sha384 ? "608648016503040202" : "608648016503040201")) + [0x05, 0x00])
            let mask = der(0x30, der(0x06, hex("2a864886f70d010108")) + hash)
            algorithm += der(0x30, der(0xA0, hash) + der(0xA1, mask) + der(0xA2, der(0x02, [UInt8(parameters.salt)])))
        }
        return der(0x30, der(0x30, algorithm) + der(0x03, [0] + pkcs1))
    }

    /// An `id-RSASSA-PSS` key's parameters bind the hashes exactly and the salt as a minimum (RFC 4055, 3.3): Security's
    /// signatures (SHA-256, salt 32) verify with keys stating salt 20 or 32, not 48, nor SHA-384; a key without
    /// parameters takes any.
    @Test(.appleReference("Security's RSA signatures"))
    func keyRestrictions() throws {
        #if canImport(Security)
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let privateKey = try #require(SecKeyCreateRandomKey(attributes, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let pkcs1 = try Array(#require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?))
        let message = Array("restricted".utf8)
        let signature = try Array(#require(
            SecKeyCreateSignature(privateKey, .rsaSignatureMessagePSSSHA256, Data(message) as CFData, nil) as Data?
        ))
        let used = RSA.PSSParameters(digestAlgorithm: .sha256)
        for (salt, verifies) in [(20, true), (32, true), (48, false)] {
            let key = try RSA.PublicKey(der: Self.pssKey(pkcs1, parameters: (false, salt)))
            #expect(key.isPSSOnly)
            #expect(key.pssParameters == RSA.PSSParameters(digestAlgorithm: .sha256, saltByteCount: salt))
            #expect(key.verifiesPSS(signature, message: message, used) == verifies, "the key's salt \(salt)")
            #expect(!key.verifies(signature, message: message, .sha256))
        }
        let sha384Key = try RSA.PublicKey(der: Self.pssKey(pkcs1, parameters: (true, 32)))
        #expect(!sha384Key.verifiesPSS(signature, message: message, used))
        let anyKey = try RSA.PublicKey(der: Self.pssKey(pkcs1, parameters: nil))
        #expect(anyKey.isPSSOnly && anyKey.pssParameters == nil)
        #expect(anyKey.verifiesPSS(signature, message: message, used))
        // A salt length past anything a modulus holds is false, not a trap.
        #expect(!anyKey.verifiesPSS(signature, message: message, RSA.PSSParameters(digestAlgorithm: .sha256, saltByteCount: .max)))
        #endif
    }

    /// RSASSA-PSS-params: defaults (SHA-1, MGF1-SHA-1, salt 20), every field, and malformed ones.
    @Test func parameters() throws {
        // SEQUENCE {} : every default.
        #expect(try RSA.PSSParameters(der: [UInt8]().span.bytes) == RSA.PSSParameters(digestAlgorithm: .sha1, saltByteCount: 20))
        // [0] SHA-256, [1] MGF1-SHA-256, [2] 32: what certificates write.
        let sha256 = hex("300d06096086480165030402010500")
        let mgf = hex("301a06092a864886f70d010108") + sha256
        let fields = [0xA0, UInt8(sha256.count)] + sha256 + [0xA1, UInt8(mgf.count)] + mgf + hex("a203020120")
        #expect(try RSA.PSSParameters(der: fields.span.bytes) == RSA.PSSParameters(digestAlgorithm: .sha256))
        // A trailer field of 1 is accepted; 2 isn't.
        #expect(throws: Never.self) { _ = try RSA.PSSParameters(der: (fields + hex("a303020101")).span.bytes) }
        #expect(throws: BytesError.invalidValue) { _ = try RSA.PSSParameters(der: (fields + hex("a303020102")).span.bytes) }
        // A hash without its NULL is accepted (RFC 4055, 2.1).
        let bare = hex("300b0609608648016503040201")
        #expect(try RSA.PSSParameters(der: ([0xA0, UInt8(bare.count)] + bare).span.bytes).digestAlgorithm == .sha256)
        // An unknown hash, a mask function other than MGF1, a negative salt length, and trailing bytes are refused.
        let md5 = hex("300c06082a864886f70d02050500")
        #expect(throws: BytesError.self) { _ = try RSA.PSSParameters(der: ([0xA0, UInt8(md5.count)] + md5).span.bytes) }
        let notMGF1 = hex("301a06092a864886f70d010109") + sha256
        #expect(throws: BytesError.self) { _ = try RSA.PSSParameters(der: ([0xA1, UInt8(notMGF1.count)] + notMGF1).span.bytes) }
        #expect(throws: BytesError.self) { _ = try RSA.PSSParameters(der: hex("a2030201ff").span.bytes) }
        #expect(throws: BytesError.self) { _ = try RSA.PSSParameters(der: (fields + [0x05, 0x00]).span.bytes) }
    }
}
