import Foundation
#if canImport(Security)
import Security
#else
import Crypto
import CryptoExtras
#endif

/// Somebody else's RSA for the test servers' signatures, so that BytesCrypto isn't checked against itself: Security's, and BoringSSL's (swift-crypto) on Linux.
/// One key of 2,048 bits for all tests, never in a keychain.
enum RSAReference {
    enum Padding { case pkcs1, pss }
    enum Hash { case sha256, sha384, sha512 }

    #if canImport(Security)
    private nonisolated(unsafe) static let key: SecKey = {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as [CFString: Any]
        return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
    }()

    /// PKCS #1's RSAPrivateKey and RSAPublicKey.
    static let privateKey = [UInt8](SecKeyCopyExternalRepresentation(key, nil)! as Data)
    static let publicKey = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data)

    private static func algorithm(_ padding: Padding, _ hash: Hash) -> SecKeyAlgorithm {
        switch (padding, hash) {
        case (.pkcs1, .sha256): .rsaSignatureMessagePKCS1v15SHA256
        case (.pkcs1, .sha384): .rsaSignatureMessagePKCS1v15SHA384
        case (.pkcs1, .sha512): .rsaSignatureMessagePKCS1v15SHA512
        case (.pss, .sha256): .rsaSignatureMessagePSSSHA256
        case (.pss, .sha384): .rsaSignatureMessagePSSSHA384
        case (.pss, .sha512): .rsaSignatureMessagePSSSHA512
        }
    }

    static func signature(of message: [UInt8], _ padding: Padding, _ hash: Hash) -> [UInt8] {
        [UInt8](SecKeyCreateSignature(key, algorithm(padding, hash), Data(message) as CFData, nil)! as Data)
    }

    static func verifies(_ signature: [UInt8], of message: [UInt8], _ padding: Padding, _ hash: Hash) -> Bool {
        SecKeyVerifySignature(SecKeyCopyPublicKey(key)!, algorithm(padding, hash), Data(message) as CFData, Data(signature) as CFData, nil)
    }
    #else
    private static let key = try! _RSA.Signing.PrivateKey(keySize: .bits2048)

    /// PKCS #1's RSAPrivateKey and RSAPublicKey.
    static let privateKey = [UInt8](key.derRepresentation)
    static let publicKey = [UInt8](key.publicKey.pkcs1DERRepresentation)

    static func signature(of message: [UInt8], _ padding: Padding, _ hash: Hash) -> [UInt8] {
        let padding: _RSA.Signing.Padding = padding == .pss ? .PSS : .insecurePKCS1v1_5
        return switch hash {
        case .sha256: try! [UInt8](key.signature(for: Crypto.SHA256.hash(data: message), padding: padding).rawRepresentation)
        case .sha384: try! [UInt8](key.signature(for: Crypto.SHA384.hash(data: message), padding: padding).rawRepresentation)
        case .sha512: try! [UInt8](key.signature(for: Crypto.SHA512.hash(data: message), padding: padding).rawRepresentation)
        }
    }

    static func verifies(_ signature: [UInt8], of message: [UInt8], _ padding: Padding, _ hash: Hash) -> Bool {
        let signature = _RSA.Signing.RSASignature(rawRepresentation: signature), padding: _RSA.Signing.Padding = padding == .pss ? .PSS : .insecurePKCS1v1_5
        return switch hash {
        case .sha256: key.publicKey.isValidSignature(signature, for: Crypto.SHA256.hash(data: message), padding: padding)
        case .sha384: key.publicKey.isValidSignature(signature, for: Crypto.SHA384.hash(data: message), padding: padding)
        case .sha512: key.publicKey.isValidSignature(signature, for: Crypto.SHA512.hash(data: message), padding: padding)
        }
    }
    #endif
}
