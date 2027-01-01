internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation
internal import Security

/// P-256 or P-384.
public enum CurveName: String, CaseIterable, Sendable {
    case p256 = "P-256", p384 = "P-384"

    public var byteCount: Int { self == .p256 ? 32 : 48 }
    var nid: Int32 { self == .p256 ? NID_X9_62_prime256v1 : NID_secp384r1 }
}

/// What a curve row does.
public enum CurveOperation: String, CaseIterable, Sendable {
    /// A new random key pair.
    case keyGeneration = "key generation"
    /// The public key of a given private key (a fixed-base multiplication).
    case publicKey = "public key from private"
    /// The shared secret with a peer's public key.
    case ecdh = "ECDH"
    /// ECDSA over a digest given (core: hashing outside), the signature raw (r ‖ s) where the library allows.
    case signDigest = "sign digest"
    /// ECDSA over a 64-byte message, as each library's one-shot call (hashing inside).
    case signMessage = "sign message"
    /// Verification of a signature over a digest given.
    case verifyDigest = "verify digest"
    /// Verification over a 64-byte message, as each library's one-shot call.
    case verifyMessage = "verify message"
}

/// One curve's keys for every library (the same private key and peer everywhere), and its operations.
public final class CurveContest: @unchecked Sendable {
    public let curve: CurveName
    /// When set, operations store their result in `output` (the tests'; timed runs don't).
    public var recording = false
    public let output = Buffer(count: 160)
    public private(set) var outputCount = 0

    let message = seededBytes(64, seed: 61)
    let messageData: Data
    let digest: Buffer
    let digestCount: Int
    let privateRaw: [UInt8]
    let peerX963: [UInt8]
    let hedge = Buffer(count: 32)
    let messageBuffer: Buffer
    let hashScratch = Buffer(count: 48)

    // Bytes.
    let ours256: BytesCrypto.P256.PrivateKey?
    let ours384: BytesCrypto.P384.PrivateKey?
    let peer256: BytesCrypto.P256.PublicKey?
    let peer384: BytesCrypto.P384.PublicKey?
    let signature256: BytesCrypto.P256.Signature?
    let signature384: BytesCrypto.P384.Signature?
    // CryptoKit.
    let kitSign256: CryptoKit.P256.Signing.PrivateKey?
    let kitSign384: CryptoKit.P384.Signing.PrivateKey?
    let kitAgree256: CryptoKit.P256.KeyAgreement.PrivateKey?
    let kitAgree384: CryptoKit.P384.KeyAgreement.PrivateKey?
    let kitPeer256: CryptoKit.P256.KeyAgreement.PublicKey?
    let kitPeer384: CryptoKit.P384.KeyAgreement.PublicKey?
    let kitDigest256: CryptoKit.SHA256Digest?
    let kitDigest384: CryptoKit.SHA384Digest?
    let kitSignature256: CryptoKit.P256.Signing.ECDSASignature?
    let kitSignature384: CryptoKit.P384.Signing.ECDSASignature?
    // swift-crypto.
    let swiftSign256: Crypto.P256.Signing.PrivateKey?
    let swiftSign384: Crypto.P384.Signing.PrivateKey?
    let swiftAgree256: Crypto.P256.KeyAgreement.PrivateKey?
    let swiftAgree384: Crypto.P384.KeyAgreement.PrivateKey?
    let swiftPeer256: Crypto.P256.KeyAgreement.PublicKey?
    let swiftPeer384: Crypto.P384.KeyAgreement.PublicKey?
    let swiftDigest256: Crypto.SHA256Digest?
    let swiftDigest384: Crypto.SHA384Digest?
    let swiftSignature256: Crypto.P256.Signing.ECDSASignature?
    let swiftSignature384: Crypto.P384.Signing.ECDSASignature?
    // BoringSSL.
    let boringKey: OpaquePointer
    let boringPeer: OpaquePointer
    let boringSignature: Buffer
    // AWS-LC, its signature in DER.
    let awsKey: UnsafeMutableRawPointer
    let awsPeer: UnsafeMutableRawPointer
    let awsSignature = Buffer(count: 112)
    let awsSignatureCount: Int
    let privateBuffer: Buffer
    // Security.
    let securityPrivate: SecKey
    let securityPublic: SecKey
    let securityPeer: SecKey
    let securityDigest: CFData
    let securityMessage: CFData
    let securitySignatureDigest: CFData
    let securitySignatureMessage: CFData

    public init(_ curve: CurveName) {
        self.curve = curve
        messageData = Data(message)
        messageBuffer = Buffer(message)
        let n = curve.byteCount
        // A fixed private key and peer, from seeded scalars (below the order with overwhelming probability).
        var raw = seededBytes(n, seed: 62)
        raw[0] &= 0x7F
        privateRaw = raw
        var peerRaw = seededBytes(n, seed: 63)
        peerRaw[0] &= 0x7F
        let hashed: [UInt8]
        switch curve {
        case .p256:
            let key = try! BytesCrypto.P256.PrivateKey(rawRepresentation: raw.span.bytes)
            let peer = try! BytesCrypto.P256.PrivateKey(rawRepresentation: peerRaw.span.bytes).publicKey
            ours256 = key
            peer256 = peer
            ours384 = nil
            peer384 = nil
            peerX963 = peer.x963Representation
            hashed = Array(CryptoKit.SHA256.hash(data: Data(message)))
            signature256 = key.signature(for: messageBuffer.span(64))
            signature384 = nil
            kitSign256 = try! CryptoKit.P256.Signing.PrivateKey(rawRepresentation: raw)
            kitAgree256 = try! CryptoKit.P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
            kitPeer256 = try! CryptoKit.P256.KeyAgreement.PublicKey(x963Representation: peerX963)
            kitDigest256 = CryptoKit.SHA256.hash(data: Data(message))
            kitSignature256 = try! kitSign256!.signature(for: Data(message))
            kitSign384 = nil; kitAgree384 = nil; kitPeer384 = nil; kitDigest384 = nil; kitSignature384 = nil
            swiftSign256 = try! Crypto.P256.Signing.PrivateKey(rawRepresentation: raw)
            swiftAgree256 = try! Crypto.P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
            swiftPeer256 = try! Crypto.P256.KeyAgreement.PublicKey(x963Representation: peerX963)
            swiftDigest256 = Crypto.SHA256.hash(data: Data(message))
            swiftSignature256 = try! swiftSign256!.signature(for: Data(message))
            swiftSign384 = nil; swiftAgree384 = nil; swiftPeer384 = nil; swiftDigest384 = nil; swiftSignature384 = nil
        case .p384:
            let key = try! BytesCrypto.P384.PrivateKey(rawRepresentation: raw.span.bytes)
            let peer = try! BytesCrypto.P384.PrivateKey(rawRepresentation: peerRaw.span.bytes).publicKey
            ours384 = key
            peer384 = peer
            ours256 = nil
            peer256 = nil
            peerX963 = peer.x963Representation
            hashed = Array(CryptoKit.SHA384.hash(data: Data(message)))
            signature384 = key.signature(for: messageBuffer.span(64))
            signature256 = nil
            kitSign384 = try! CryptoKit.P384.Signing.PrivateKey(rawRepresentation: raw)
            kitAgree384 = try! CryptoKit.P384.KeyAgreement.PrivateKey(rawRepresentation: raw)
            kitPeer384 = try! CryptoKit.P384.KeyAgreement.PublicKey(x963Representation: peerX963)
            kitDigest384 = CryptoKit.SHA384.hash(data: Data(message))
            kitSignature384 = try! kitSign384!.signature(for: Data(message))
            kitSign256 = nil; kitAgree256 = nil; kitPeer256 = nil; kitDigest256 = nil; kitSignature256 = nil
            swiftSign384 = try! Crypto.P384.Signing.PrivateKey(rawRepresentation: raw)
            swiftAgree384 = try! Crypto.P384.KeyAgreement.PrivateKey(rawRepresentation: raw)
            swiftPeer384 = try! Crypto.P384.KeyAgreement.PublicKey(x963Representation: peerX963)
            swiftDigest384 = Crypto.SHA384.hash(data: Data(message))
            swiftSignature384 = try! swiftSign384!.signature(for: Data(message))
            swiftSign256 = nil; swiftAgree256 = nil; swiftPeer256 = nil; swiftDigest256 = nil; swiftSignature256 = nil
        }
        digest = Buffer(hashed)
        digestCount = hashed.count
        // BoringSSL: the same key and peer.
        let boringKey = EC_KEY_new_by_curve_name(curve.nid)!
        let ourPublic: [UInt8] = curve == .p256 ? ours256!.publicKey.x963Representation : ours384!.publicKey.x963Representation
        precondition(raw.withUnsafeBufferPointer { EC_KEY_oct2priv(boringKey, $0.baseAddress, $0.count) } == 1)
        precondition(ourPublic.withUnsafeBufferPointer { EC_KEY_oct2key(boringKey, $0.baseAddress, $0.count, nil) } == 1)
        self.boringKey = boringKey
        let boringPeer = EC_KEY_new_by_curve_name(curve.nid)!
        let peer = peerX963
        precondition(peer.withUnsafeBufferPointer { EC_KEY_oct2key(boringPeer, $0.baseAddress, $0.count, nil) } == 1)
        self.boringPeer = boringPeer
        boringSignature = Buffer(count: 2 * n)
        var signatureLength = 0
        precondition(ECDSA_sign_p1363(digest.typed, digestCount, boringSignature.typed, &signatureLength, 2 * n, boringKey) == 1)
        privateBuffer = Buffer(raw)
        awsKey = awslc_ec_new(Int32(n), raw, ourPublic)
        awsPeer = awslc_ec_new(Int32(n), nil, peerX963)
        var awsCount = 0
        precondition(awslc_ecdsa_sign(awsKey, digest.typed, digestCount, awsSignature.typed, &awsCount) == 1)
        awsSignatureCount = awsCount
        // Security: X9.63 private keys (04 ‖ x ‖ y ‖ d).
        let bits = n * 8
        let privateAttributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: bits] as CFDictionary
        let publicAttributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits: bits] as CFDictionary
        securityPrivate = SecKeyCreateWithData(Data(ourPublic + raw) as CFData, privateAttributes, nil)!
        securityPublic = SecKeyCopyPublicKey(securityPrivate)!
        securityPeer = SecKeyCreateWithData(Data(peerX963) as CFData, publicAttributes, nil)!
        securityDigest = Data(hashed) as CFData
        securityMessage = Data(message) as CFData
        let digestAlgorithm: SecKeyAlgorithm = curve == .p256 ? .ecdsaSignatureDigestX962SHA256 : .ecdsaSignatureDigestX962SHA384
        let messageAlgorithm: SecKeyAlgorithm = curve == .p256 ? .ecdsaSignatureMessageX962SHA256 : .ecdsaSignatureMessageX962SHA384
        securitySignatureDigest = SecKeyCreateSignature(securityPrivate, digestAlgorithm, securityDigest, nil)!
        securitySignatureMessage = SecKeyCreateSignature(securityPrivate, messageAlgorithm, securityMessage, nil)!
    }

    deinit {
        EC_KEY_free(boringKey)
        EC_KEY_free(boringPeer)
        awslc_ec_free(awsKey)
        awslc_ec_free(awsPeer)
    }

    /// The implementations of each operation.
    /// (Security can't derive a public key: its private form with the scalar carries the point, which it copies: 6 µs for either curve. Its row would
    /// compare nothing.)
    public static func implementations(_ operation: CurveOperation) -> [Implementation] {
        operation == .publicKey ? [.bytes, .cryptoKit, .boringSSL, .awsLC, .swiftCrypto] : [.bytes, .cryptoKit, .security, .boringSSL, .awsLC, .swiftCrypto]
    }

    /// Whether an implementation's signatures are in DER: the only form its API has.
    public static func signsInDER(_ implementation: Implementation) -> Bool { implementation == .security || implementation == .awsLC }

    /// The result `recording` stored: a public key (X9.63), a secret, or a signature (raw, or DER from Security and AWS-LC).
    public var recorded: [UInt8] { output.bytes(outputCount) }

    /// Our verifier's answer for a recorded signature (raw r ‖ s, or Security's DER), over the fixture's message.
    public func ourVerification(of signature: [UInt8], der: Bool) -> Bool {
        switch curve {
        case .p256:
            guard let parsed = der ? try? BytesCrypto.P256.Signature(derRepresentation: signature.span.bytes)
                : try? BytesCrypto.P256.Signature(rawRepresentation: signature.span.bytes) else { return false }
            return ours256!.publicKey.isValidSignature(parsed, for: messageBuffer.span(64))
        case .p384:
            guard let parsed = der ? try? BytesCrypto.P384.Signature(derRepresentation: signature.span.bytes)
                : try? BytesCrypto.P384.Signature(rawRepresentation: signature.span.bytes) else { return false }
            return ours384!.publicKey.isValidSignature(parsed, for: messageBuffer.span(64))
        }
    }

    /// Our public key (X9.63) and the shared secret with the peer, for the tests.
    public var expectedPublicKey: [UInt8] { curve == .p256 ? ours256!.publicKey.x963Representation : ours384!.publicKey.x963Representation }
    public var expectedSecret: [UInt8] {
        switch curve {
        case .p256: let secret = ours256!.sharedSecret(with: peer256!); return (0..<32).map { secret[$0] }
        case .p384: let secret = ours384!.sharedSecret(with: peer384!); return (0..<48).map { secret[$0] }
        }
    }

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
        switch implementation {
        case .bytes: bytes(operation)
        case .cryptoKit: cryptoKit(operation)
        case .swiftCrypto: swiftCrypto(operation)
        case .boringSSL: boringSSL(operation)
        case .awsLC: awsLC(operation)
        case .security: security(operation)
        case .commonCrypto: preconditionFailure("no CommonCrypto curves")
        }
        return output.first
    }

    func bytes(_ operation: CurveOperation) {
        let raw = privateRaw
        switch (curve, operation) {
        case (.p256, .keyGeneration): keep(BytesCrypto.P256.PrivateKey())
        case (.p384, .keyGeneration): keep(BytesCrypto.P384.PrivateKey())
        case (.p256, .publicKey): record(try! BytesCrypto.P256.PrivateKey(rawRepresentation: raw.span.bytes).publicKey.x963Bytes)
        case (.p384, .publicKey): record(try! BytesCrypto.P384.PrivateKey(rawRepresentation: raw.span.bytes).publicKey.x963Bytes)
        case (.p256, .ecdh): record(ours256!.sharedSecret(with: peer256!))
        case (.p384, .ecdh): record(ours384!.sharedSecret(with: peer384!))
        case (.p256, .signDigest):
            // Hedged as BoringSSL's is: 32 fresh random bytes into RFC 6979's HMAC_DRBG.
            arc4random_buf(hedge.base, 32)
            record(ours256!.signature(digest: digest.span(32), hashedWith: BytesCrypto.SHA256.self, additionalData: hedge.span(32)).rawBytes)
        case (.p384, .signDigest):
            arc4random_buf(hedge.base, 32)
            record(ours384!.signature(digest: digest.span(48), hashedWith: BytesCrypto.SHA384.self, additionalData: hedge.span(32)).rawBytes)
        case (.p256, .signMessage): record(ours256!.signature(for: messageBuffer.span(64)).rawBytes)
        case (.p384, .signMessage): record(ours384!.signature(for: messageBuffer.span(64)).rawBytes)
        case (.p256, .verifyDigest): precondition(ours256!.publicKey.isValidSignature(signature256!, digest: digest.span(32)))
        case (.p384, .verifyDigest): precondition(ours384!.publicKey.isValidSignature(signature384!, digest: digest.span(48)))
        case (.p256, .verifyMessage): precondition(ours256!.publicKey.isValidSignature(signature256!, for: messageBuffer.span(64)))
        case (.p384, .verifyMessage): precondition(ours384!.publicKey.isValidSignature(signature384!, for: messageBuffer.span(64)))
        }
    }

    func cryptoKit(_ operation: CurveOperation) {
        let raw = privateRaw
        switch (curve, operation) {
        case (.p256, .keyGeneration): keep(CryptoKit.P256.Signing.PrivateKey())
        case (.p384, .keyGeneration): keep(CryptoKit.P384.Signing.PrivateKey())
        case (.p256, .publicKey): record(try! CryptoKit.P256.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.p384, .publicKey): record(try! CryptoKit.P384.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.p256, .ecdh): try! kitAgree256!.sharedSecretFromKeyAgreement(with: kitPeer256!).withUnsafeBytes { record($0) }
        case (.p384, .ecdh): try! kitAgree384!.sharedSecretFromKeyAgreement(with: kitPeer384!).withUnsafeBytes { record($0) }
        case (.p256, .signDigest): recordSignature(try! kitSign256!.signature(for: kitDigest256!).rawRepresentation)
        case (.p384, .signDigest): recordSignature(try! kitSign384!.signature(for: kitDigest384!).rawRepresentation)
        case (.p256, .signMessage): recordSignature(try! kitSign256!.signature(for: messageData).rawRepresentation)
        case (.p384, .signMessage): recordSignature(try! kitSign384!.signature(for: messageData).rawRepresentation)
        case (.p256, .verifyDigest): precondition(kitSign256!.publicKey.isValidSignature(kitSignature256!, for: kitDigest256!))
        case (.p384, .verifyDigest): precondition(kitSign384!.publicKey.isValidSignature(kitSignature384!, for: kitDigest384!))
        case (.p256, .verifyMessage): precondition(kitSign256!.publicKey.isValidSignature(kitSignature256!, for: messageData))
        case (.p384, .verifyMessage): precondition(kitSign384!.publicKey.isValidSignature(kitSignature384!, for: messageData))
        }
    }

    func swiftCrypto(_ operation: CurveOperation) {
        let raw = privateRaw
        switch (curve, operation) {
        case (.p256, .keyGeneration): keep(Crypto.P256.Signing.PrivateKey())
        case (.p384, .keyGeneration): keep(Crypto.P384.Signing.PrivateKey())
        case (.p256, .publicKey): record(try! Crypto.P256.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.p384, .publicKey): record(try! Crypto.P384.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation)
        case (.p256, .ecdh): try! swiftAgree256!.sharedSecretFromKeyAgreement(with: swiftPeer256!).withUnsafeBytes { record($0) }
        case (.p384, .ecdh): try! swiftAgree384!.sharedSecretFromKeyAgreement(with: swiftPeer384!).withUnsafeBytes { record($0) }
        case (.p256, .signDigest): recordSignature(try! swiftSign256!.signature(for: swiftDigest256!).rawRepresentation)
        case (.p384, .signDigest): recordSignature(try! swiftSign384!.signature(for: swiftDigest384!).rawRepresentation)
        case (.p256, .signMessage): recordSignature(try! swiftSign256!.signature(for: messageData).rawRepresentation)
        case (.p384, .signMessage): recordSignature(try! swiftSign384!.signature(for: messageData).rawRepresentation)
        case (.p256, .verifyDigest): precondition(swiftSign256!.publicKey.isValidSignature(swiftSignature256!, for: swiftDigest256!))
        case (.p384, .verifyDigest): precondition(swiftSign384!.publicKey.isValidSignature(swiftSignature384!, for: swiftDigest384!))
        case (.p256, .verifyMessage): precondition(swiftSign256!.publicKey.isValidSignature(swiftSignature256!, for: messageData))
        case (.p384, .verifyMessage): precondition(swiftSign384!.publicKey.isValidSignature(swiftSignature384!, for: messageData))
        }
    }

    private func recordSignature(_ raw: Data) { record(raw) }

    func boringSSL(_ operation: CurveOperation) {
        let n = curve.byteCount
        switch operation {
        case .keyGeneration:
            // The public point encoded, as the other libraries' keys are (BoringSSL leaves it in Jacobian form until
            // asked: without this its row skipped the inversion the others pay).
            let key = EC_KEY_new_by_curve_name(curve.nid)!
            precondition(EC_KEY_generate_key(key) == 1)
            let group = EC_KEY_get0_group(key)
            let written = EC_POINT_point2oct(
                group, EC_KEY_get0_public_key(key), POINT_CONVERSION_UNCOMPRESSED, output.typed, output.count, nil
            )
            precondition(written == 1 + 2 * n)
            EC_KEY_free(key)
        case .publicKey:
            // A key from the raw scalar, then its point: what a caller with only the private key does.
            let key = EC_KEY_new_by_curve_name(curve.nid)!
            precondition(privateRaw.withUnsafeBufferPointer { EC_KEY_oct2priv(key, $0.baseAddress, $0.count) } == 1)
            let group = EC_KEY_get0_group(key)
            let point = EC_POINT_new(group)!
            precondition(EC_POINT_mul(group, point, EC_KEY_get0_private_key(key), nil, nil, nil) == 1)
            // Encoded every time (the inversion to affine is part of the work; the others' rows encode too).
            outputCount = EC_POINT_point2oct(group, point, POINT_CONVERSION_UNCOMPRESSED, output.typed, output.count, nil)
            EC_POINT_free(point)
            EC_KEY_free(key)
        case .ecdh:
            let written = ECDH_compute_key(output.base, n, EC_KEY_get0_public_key(boringPeer), boringKey, nil)
            precondition(written == Int32(n))
            outputCount = n
        case .signDigest:
            var length = 0
            precondition(ECDSA_sign_p1363(digest.typed, digestCount, output.typed, &length, 2 * n, boringKey) == 1)
            outputCount = length
        case .signMessage:
            // BoringSSL signs digests: the message hashed first, as a caller does (into memory of the fixture's).
            boringHash()
            var length = 0
            precondition(ECDSA_sign_p1363(hashScratch.typed, digestCount, output.typed, &length, 2 * n, boringKey) == 1)
            outputCount = length
        case .verifyDigest:
            precondition(ECDSA_verify_p1363(digest.typed, digestCount, boringSignature.typed, 2 * n, boringKey) == 1)
        case .verifyMessage:
            boringHash()
            precondition(ECDSA_verify_p1363(hashScratch.typed, digestCount, boringSignature.typed, 2 * n, boringKey) == 1)
        }
    }

    /// BoringSSL's rows, with AWS-LC's functions.
    func awsLC(_ operation: CurveOperation) {
        let n = curve.byteCount
        switch operation {
        case .keyGeneration: precondition(awslc_ec_generate(Int32(n), output.typed) == 1)
        case .publicKey:
            precondition(awslc_ec_public(Int32(n), privateBuffer.typed, output.typed) == 1)
            outputCount = 1 + 2 * n
        case .ecdh:
            precondition(awslc_ecdh(awsKey, awsPeer, output.typed, n) == 1)
            outputCount = n
        case .signDigest: precondition(awslc_ecdsa_sign(awsKey, digest.typed, digestCount, output.typed, &outputCount) == 1)
        case .signMessage:
            awslc_hash(Int32(digestCount), messageBuffer.typed, 64, hashScratch.typed)
            precondition(awslc_ecdsa_sign(awsKey, hashScratch.typed, digestCount, output.typed, &outputCount) == 1)
        case .verifyDigest: precondition(awslc_ecdsa_verify(awsKey, digest.typed, digestCount, awsSignature.typed, awsSignatureCount) == 1)
        case .verifyMessage:
            awslc_hash(Int32(digestCount), messageBuffer.typed, 64, hashScratch.typed)
            precondition(awslc_ecdsa_verify(awsKey, hashScratch.typed, digestCount, awsSignature.typed, awsSignatureCount) == 1)
        }
    }

    /// The message's digest into `hashScratch`, with BoringSSL's hash.
    private func boringHash() {
        if curve == .p256 {
            _ = SHA256(messageBuffer.typed, 64, hashScratch.typed)
        } else {
            _ = SHA384(messageBuffer.typed, 64, hashScratch.typed)
        }
    }

    func security(_ operation: CurveOperation) {
        let digestAlgorithm: SecKeyAlgorithm = curve == .p256 ? .ecdsaSignatureDigestX962SHA256 : .ecdsaSignatureDigestX962SHA384
        let messageAlgorithm: SecKeyAlgorithm = curve == .p256 ? .ecdsaSignatureMessageX962SHA256 : .ecdsaSignatureMessageX962SHA384
        switch operation {
        case .keyGeneration:
            let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: curve.byteCount * 8] as CFDictionary
            keep(SecKeyCreateRandomKey(attributes, nil)!)
        case .publicKey:
            // From the X9.63 private form (04 ‖ x ‖ y ‖ d): Security has no form with the scalar alone.
            let bits = curve.byteCount * 8
            let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: bits] as CFDictionary
            let key = SecKeyCreateWithData(Data(expectedPublicKey + privateRaw) as CFData, attributes, nil)!
            let point = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
            record(point)
        case .ecdh:
            let secret = SecKeyCopyKeyExchangeResult(securityPrivate, .ecdhKeyExchangeStandard, securityPeer, [:] as CFDictionary, nil)! as Data
            record(secret)
        case .signDigest: record(SecKeyCreateSignature(securityPrivate, digestAlgorithm, securityDigest, nil)! as Data)
        case .signMessage: record(SecKeyCreateSignature(securityPrivate, messageAlgorithm, securityMessage, nil)! as Data)
        case .verifyDigest: precondition(SecKeyVerifySignature(securityPublic, digestAlgorithm, securityDigest, securitySignatureDigest, nil))
        case .verifyMessage: precondition(SecKeyVerifySignature(securityPublic, messageAlgorithm, securityMessage, securitySignatureMessage, nil))
        }
    }
}

/// Keeps `value` from being optimized away (Benchmark's `blackHole` isn't available here).
@inline(never)
func keep<T>(_ value: T) {
    withExtendedLifetime(value) {}
}
