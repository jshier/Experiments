internal import Bytes
internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoExtras
internal import Foundation
internal import Security

/// What an RSA signing row does: a SHA-256 digest signed with the same private key in every library.
public enum RSASignOperation: String, CaseIterable, Sendable {
    /// RSASSA-PKCS1-v1_5 of a SHA-256 digest.
    case pkcs1 = "sign PKCS #1 v1.5 SHA-256"
    /// RSASSA-PSS of a SHA-256 digest, MGF1-SHA-256, a 32-byte random salt.
    case pss = "sign PSS SHA-256"
}

/// RSA signing rows: one key (`RSAKeys`), its PKCS #1 DER handed to each library.
public final class RSASignContest: @unchecked Sendable {
    public let bits: Int
    let digest: Buffer
    let digestData: Data
    let output: Buffer
    let ours: BytesCrypto.RSA.PrivateKey
    let security: SecKey
    let boring: OpaquePointer
    let aws: UnsafeMutableRawPointer
    let swift: _RSA.Signing.PrivateKey
    let swiftDigest: Crypto.SHA256Digest

    public init(bits: Int) {
        self.bits = bits
        // The digest of seeded bytes, so that swift-crypto (which signs a `Digest`, never bytes) signs the same one.
        swiftDigest = Crypto.SHA256.hash(data: Data(seededBytes(100, seed: 71)))
        let bytes = Array(swiftDigest)
        digest = Buffer(bytes)
        digestData = Data(bytes)
        output = Buffer(count: bits / 8)
        security = RSAKeys.security(bits: bits)
        let der = RSAKeys.der(bits: bits)
        ours = try! BytesCrypto.RSA.PrivateKey(derRepresentation: der.span.bytes)
        boring = der.withUnsafeBufferPointer { RSA_private_key_from_bytes($0.baseAddress, $0.count)! }
        aws = awslc_rsa_private_new(der, der.count)!
        swift = try! _RSA.Signing.PrivateKey(derRepresentation: Data(der))
    }

    deinit {
        RSA_free(boring)
        awslc_rsa_free(aws)
    }

    public static let implementations: [Implementation] = [.bytes, .security, .boringSSL, .awsLC, .swiftCrypto]

    /// Whether `signature` verifies with our public key over the digest (the tests' check of each library's row).
    public func ourVerification(of signature: [UInt8], _ operation: RSASignOperation) -> Bool {
        switch operation {
        case .pkcs1: ours.publicKey.isValidSignature(signature.span.bytes, digest: digest.span(32), digestAlgorithm: .sha256)
        case .pss: ours.publicKey.isValidPSSSignature(signature.span.bytes, digest: digest.span(32), parameters: .init(digestAlgorithm: .sha256))
        }
    }

    /// The signature `implementation` makes.
    public func signature(_ implementation: Implementation, _ operation: RSASignOperation) -> [UInt8] {
        _ = run(implementation, operation)
        return output.bytes(bits / 8)
    }

    @inline(never)
    public func run(_ implementation: Implementation, _ operation: RSASignOperation) -> UInt8 {
        let n = bits / 8
        switch (implementation, operation) {
        case (.bytes, .pkcs1): store(try! ours.signature(digest: digest.span(32), digestAlgorithm: .sha256))
        case (.bytes, .pss): store(try! ours.pssSignature(digest: digest.span(32), parameters: .init(digestAlgorithm: .sha256)))
        case (.security, .pkcs1): store(SecKeyCreateSignature(security, .rsaSignatureDigestPKCS1v15SHA256, digestData as CFData, nil)! as Data)
        case (.security, .pss): store(SecKeyCreateSignature(security, .rsaSignatureDigestPSSSHA256, digestData as CFData, nil)! as Data)
        case (.boringSSL, .pkcs1):
            var length: UInt32 = 0
            precondition(RSA_sign(NID_sha256, digest.typed, 32, output.typed, &length, boring) == 1)
        case (.boringSSL, .pss):
            var length = 0
            precondition(RSA_sign_pss_mgf1(boring, &length, output.typed, n, digest.typed, 32, EVP_sha256(), nil, 32) == 1)
        case (.awsLC, _): precondition(awslc_rsa_sign(aws, operation == .pss ? 1 : 0, digest.typed, output.typed, n) == 1)
        case (.swiftCrypto, .pkcs1):
            store(try! swift.signature(for: swiftDigest, padding: .insecurePKCS1v1_5).rawRepresentation)
        case (.swiftCrypto, .pss): store(try! swift.signature(for: swiftDigest, padding: .PSS).rawRepresentation)
        default: preconditionFailure("no RSA signing row for \(implementation)")
        }
        return output.first
    }

    private func store<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        var index = 0
        for byte in bytes {
            output.pointer[index] = byte
            index &+= 1
        }
    }
}
