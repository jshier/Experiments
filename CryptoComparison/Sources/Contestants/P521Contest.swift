internal import BytesCrypto
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation
internal import Security

/// P-521 rows, as `CurveContest`'s for P-256 and P-384 (the same key and peer in every library, ECDSA with SHA-512).
public final class P521Contest: @unchecked Sendable {
    /// The operations P-521 has rows for.
    public static let operations: [CurveOperation] = [.publicKey, .ecdh, .signDigest, .verifyDigest]

    public var recording = false
    public let output = Buffer(count: 160)
    public private(set) var outputCount = 0

    let message = seededBytes(64, seed: 61)
    let digest: Buffer
    let privateRaw: [UInt8]
    let peerX963: [UInt8]
    let hedge = Buffer(count: 32)

    let ours: BytesCrypto.P521.PrivateKey
    let peer: BytesCrypto.P521.PublicKey
    let signature: BytesCrypto.P521.Signature
    let kitSign: CryptoKit.P521.Signing.PrivateKey
    let kitAgree: CryptoKit.P521.KeyAgreement.PrivateKey
    let kitPeer: CryptoKit.P521.KeyAgreement.PublicKey
    let kitDigest: CryptoKit.SHA512Digest
    let kitSignature: CryptoKit.P521.Signing.ECDSASignature
    let swiftSign: Crypto.P521.Signing.PrivateKey
    let swiftAgree: Crypto.P521.KeyAgreement.PrivateKey
    let swiftPeer: Crypto.P521.KeyAgreement.PublicKey
    let swiftDigest: Crypto.SHA512Digest
    let swiftSignature: Crypto.P521.Signing.ECDSASignature
    let boringKey: OpaquePointer
    let boringPeer: OpaquePointer
    let boringSignature: Buffer
    let securityPrivate: SecKey
    let securityPublic: SecKey
    let securityPeer: SecKey
    let securityDigest: CFData
    let securitySignature: CFData

    public init() {
        // A fixed key and peer from seeded bytes, 521 bits, the top byte cleared (so always below n).
        var raw = seededBytes(66, seed: 62)
        raw[0] = 0
        privateRaw = raw
        var peerRaw = seededBytes(66, seed: 63)
        peerRaw[0] = 0
        ours = try! BytesCrypto.P521.PrivateKey(rawRepresentation: raw.span.bytes)
        let peerKey = try! BytesCrypto.P521.PrivateKey(rawRepresentation: peerRaw.span.bytes)
        peer = peerKey.publicKey
        peerX963 = peer.x963Representation
        let hashed = Array(CryptoKit.SHA512.hash(data: Data(message)))
        digest = Buffer(hashed)
        signature = ours.signature(digest: digest.span(64), hashedWith: BytesCrypto.SHA512.self)
        kitSign = try! CryptoKit.P521.Signing.PrivateKey(rawRepresentation: raw)
        kitAgree = try! CryptoKit.P521.KeyAgreement.PrivateKey(rawRepresentation: raw)
        kitPeer = try! CryptoKit.P521.KeyAgreement.PublicKey(x963Representation: peerX963)
        kitDigest = CryptoKit.SHA512.hash(data: Data(message))
        kitSignature = try! kitSign.signature(for: kitDigest)
        swiftSign = try! Crypto.P521.Signing.PrivateKey(rawRepresentation: raw)
        swiftAgree = try! Crypto.P521.KeyAgreement.PrivateKey(rawRepresentation: raw)
        swiftPeer = try! Crypto.P521.KeyAgreement.PublicKey(x963Representation: peerX963)
        swiftDigest = Crypto.SHA512.hash(data: Data(message))
        swiftSignature = try! swiftSign.signature(for: swiftDigest)
        let ourPublic = ours.publicKey.x963Representation
        let boringKey = CCryptoBoringSSL_EC_KEY_new_by_curve_name(NID_secp521r1)!
        precondition(raw.withUnsafeBufferPointer { CCryptoBoringSSL_EC_KEY_oct2priv(boringKey, $0.baseAddress, $0.count) } == 1)
        precondition(ourPublic.withUnsafeBufferPointer { CCryptoBoringSSL_EC_KEY_oct2key(boringKey, $0.baseAddress, $0.count, nil) } == 1)
        self.boringKey = boringKey
        let boringPeer = CCryptoBoringSSL_EC_KEY_new_by_curve_name(NID_secp521r1)!
        let peerBytes = peerX963
        precondition(peerBytes.withUnsafeBufferPointer { CCryptoBoringSSL_EC_KEY_oct2key(boringPeer, $0.baseAddress, $0.count, nil) } == 1)
        self.boringPeer = boringPeer
        boringSignature = Buffer(count: 132)
        var signatureLength = 0
        precondition(CCryptoBoringSSL_ECDSA_sign_p1363(digest.typed, 64, boringSignature.typed, &signatureLength, 132, boringKey) == 1)
        let privateAttributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: 521] as CFDictionary
        let publicAttributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits: 521] as CFDictionary
        securityPrivate = SecKeyCreateWithData(Data(ourPublic + raw) as CFData, privateAttributes, nil)!
        securityPublic = SecKeyCopyPublicKey(securityPrivate)!
        securityPeer = SecKeyCreateWithData(Data(peerX963) as CFData, publicAttributes, nil)!
        securityDigest = Data(hashed) as CFData
        securitySignature = SecKeyCreateSignature(securityPrivate, .ecdsaSignatureDigestX962SHA512, securityDigest, nil)!
    }

    deinit {
        CCryptoBoringSSL_EC_KEY_free(boringKey)
        CCryptoBoringSSL_EC_KEY_free(boringPeer)
    }

    /// The implementations of each operation (Security can't derive a public key, as for the other curves).
    public static func implementations(_ operation: CurveOperation) -> [Implementation] {
        operation == .publicKey ? [.bytes, .cryptoKit, .boringSSL, .swiftCrypto] : [.bytes, .cryptoKit, .security, .boringSSL, .swiftCrypto]
    }

    public var recorded: [UInt8] { output.bytes(outputCount) }

    /// Our verifier's answer for a recorded signature (raw, or Security's DER) over the fixture's digest.
    public func ourVerification(of signature: [UInt8], der: Bool) -> Bool {
        guard let parsed = der ? try? BytesCrypto.P521.Signature(derRepresentation: signature.span.bytes)
            : try? BytesCrypto.P521.Signature(rawRepresentation: signature.span.bytes) else { return false }
        return ours.publicKey.isValidSignature(parsed, digest: digest.span(64))
    }

    public var expectedPublicKey: [UInt8] { ours.publicKey.x963Representation }
    public var expectedSecret: [UInt8] { let secret = ours.sharedSecret(with: peer); return (0..<66).map { secret[$0] } }

    private func record<let count: Int>(_ bytes: InlineArray<count, UInt8>) {
        guard recording else { return }
        for index in 0..<count {
            output.pointer[index] = bytes[index]
        }
        outputCount = count
    }

    private func record<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        guard recording else { return }
        outputCount = 0
        for byte in bytes {
            output.pointer[outputCount] = byte
            outputCount &+= 1
        }
    }

    @inline(never)
    public func run(_ implementation: Implementation, _ operation: CurveOperation) -> UInt8 {
        let raw = privateRaw
        switch (implementation, operation) {
        case (.bytes, .publicKey): record(try! BytesCrypto.P521.PrivateKey(rawRepresentation: raw.span.bytes).publicKey.x963Bytes)
        case (.bytes, .ecdh): record(ours.sharedSecret(with: peer))
        case (.bytes, .signDigest):
            arc4random_buf(hedge.base, 32)
            record(ours.signature(digest: digest.span(64), hashedWith: BytesCrypto.SHA512.self, additionalData: hedge.span(32)).rawBytes)
        case (.bytes, .verifyDigest): precondition(ours.publicKey.isValidSignature(signature, digest: digest.span(64)))
        case (.cryptoKit, .publicKey): record(try! CryptoKit.P521.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.cryptoKit, .ecdh): try! kitAgree.sharedSecretFromKeyAgreement(with: kitPeer).withUnsafeBytes { record($0) }
        case (.cryptoKit, .signDigest): record(try! kitSign.signature(for: kitDigest).rawRepresentation)
        case (.cryptoKit, .verifyDigest): precondition(kitSign.publicKey.isValidSignature(kitSignature, for: kitDigest))
        case (.swiftCrypto, .publicKey): record(try! Crypto.P521.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.swiftCrypto, .ecdh): try! swiftAgree.sharedSecretFromKeyAgreement(with: swiftPeer).withUnsafeBytes { record($0) }
        case (.swiftCrypto, .signDigest): record(try! swiftSign.signature(for: swiftDigest).rawRepresentation)
        case (.swiftCrypto, .verifyDigest): precondition(swiftSign.publicKey.isValidSignature(swiftSignature, for: swiftDigest))
        case (.boringSSL, .publicKey):
            let key = CCryptoBoringSSL_EC_KEY_new_by_curve_name(NID_secp521r1)!
            precondition(raw.withUnsafeBufferPointer { CCryptoBoringSSL_EC_KEY_oct2priv(key, $0.baseAddress, $0.count) } == 1)
            let group = CCryptoBoringSSL_EC_KEY_get0_group(key)
            let point = CCryptoBoringSSL_EC_POINT_new(group)!
            precondition(CCryptoBoringSSL_EC_POINT_mul(group, point, CCryptoBoringSSL_EC_KEY_get0_private_key(key), nil, nil, nil) == 1)
            outputCount = CCryptoBoringSSL_EC_POINT_point2oct(group, point, POINT_CONVERSION_UNCOMPRESSED, output.typed, output.count, nil)
            CCryptoBoringSSL_EC_POINT_free(point)
            CCryptoBoringSSL_EC_KEY_free(key)
        case (.boringSSL, .ecdh):
            let written = CCryptoBoringSSL_ECDH_compute_key(output.base, 66, CCryptoBoringSSL_EC_KEY_get0_public_key(boringPeer), boringKey, nil)
            precondition(written == 66)
            outputCount = 66
        case (.boringSSL, .signDigest):
            var length = 0
            precondition(CCryptoBoringSSL_ECDSA_sign_p1363(digest.typed, 64, output.typed, &length, 132, boringKey) == 1)
            outputCount = length
        case (.boringSSL, .verifyDigest):
            precondition(CCryptoBoringSSL_ECDSA_verify_p1363(digest.typed, 64, boringSignature.typed, 132, boringKey) == 1)
        case (.security, .ecdh):
            record(SecKeyCopyKeyExchangeResult(securityPrivate, .ecdhKeyExchangeStandard, securityPeer, [:] as CFDictionary, nil)! as Data)
        case (.security, .signDigest): record(SecKeyCreateSignature(securityPrivate, .ecdsaSignatureDigestX962SHA512, securityDigest, nil)! as Data)
        case (.security, .verifyDigest):
            precondition(SecKeyVerifySignature(securityPublic, .ecdsaSignatureDigestX962SHA512, securityDigest, securitySignature, nil))
        default: preconditionFailure("no P-521 \(operation) row for \(implementation)")
        }
        return output.first
    }
}
