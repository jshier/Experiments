internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation

/// What an Ed25519 row does.
public enum Ed25519Operation: String, CaseIterable, Sendable {
    /// A signature over a 64-byte message, with a key made from its seed beforehand.
    case sign
    /// Verification of a signature over a 64-byte message, with a key made beforehand.
    case verify
}

/// Ed25519's keys for every library (the same seed and message everywhere), and its operations.
public final class Ed25519Contest: @unchecked Sendable {
    public let output = Buffer(count: 64)

    let seed = seededBytes(32, seed: 81)
    let message = seededBytes(64, seed: 82)
    let messageData: Data
    let messageBuffer: Buffer
    let signature: [UInt8]
    let signatureData: Data
    let signatureBuffer: Buffer
    /// BoringSSL's 64-byte private key (seed ‖ public key) and public key.
    let boringPrivate = Buffer(count: 64)
    let boringPublic = Buffer(count: 32)

    let ours: BytesCrypto.Ed25519.PrivateKey
    let oursPublic: BytesCrypto.Ed25519.PublicKey
    let kit: CryptoKit.Curve25519.Signing.PrivateKey
    let kitPublic: CryptoKit.Curve25519.Signing.PublicKey
    let swift: Crypto.Curve25519.Signing.PrivateKey
    let swiftPublic: Crypto.Curve25519.Signing.PublicKey

    public init() {
        let seed = seed, message = message
        messageData = Data(message)
        messageBuffer = Buffer(message)
        ours = try! BytesCrypto.Ed25519.PrivateKey(rawRepresentation: seed.span.bytes)
        oursPublic = ours.publicKey
        kit = try! CryptoKit.Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        kitPublic = kit.publicKey
        swift = try! Crypto.Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        swiftPublic = swift.publicKey
        // Ed25519 is deterministic: every library's signature is these bytes.
        let signed = ours.signature(for: message.span.bytes)
        signature = (0..<64).map { signed[$0] }
        signatureData = Data(signature)
        signatureBuffer = Buffer(signature)
        seed.withUnsafeBufferPointer { ED25519_keypair_from_seed(boringPublic.typed, boringPrivate.typed, $0.baseAddress) }
    }

    public static let implementations: [Implementation] = [.bytes, .cryptoKit, .boringSSL, .awsLC, .swiftCrypto]

    /// The fixture's signature (ours), for the tests.
    public var expectedSignature: [UInt8] { signature }

    /// What `sign` wrote.
    public var recorded: [UInt8] { output.bytes(64) }

    /// Signs (the signature into `output`), or verifies (1 for valid).
    @inline(never)
    public func run(_ implementation: Implementation, _ operation: Ed25519Operation) -> UInt8 {
        switch (implementation, operation) {
        case (.bytes, .sign):
            let message = message
            let signed = ours.signature(for: message.span.bytes)
            for index in 0..<64 {
                output.pointer[index] = signed[index]
            }
            return signed[0]
        case (.bytes, .verify):
            let message = message, signature = signature
            return oursPublic.isValidSignature(signature.span.bytes, for: message.span.bytes) ? 1 : 0
        case (.cryptoKit, .sign):
            // CryptoKit's signatures are randomized (hedged): not comparable bytes, only valid ones.
            let signed = try! kit.signature(for: messageData)
            signed.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
            return output.first
        case (.cryptoKit, .verify):
            return kitPublic.isValidSignature(signatureData, for: messageData) ? 1 : 0
        case (.swiftCrypto, .sign):
            let signed = try! swift.signature(for: messageData)
            signed.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
            return output.first
        case (.swiftCrypto, .verify):
            return swiftPublic.isValidSignature(signatureData, for: messageData) ? 1 : 0
        case (.boringSSL, .sign):
            precondition(ED25519_sign(output.typed, messageBuffer.typed, 64, boringPrivate.typed) == 1)
            return output.first
        case (.boringSSL, .verify):
            return UInt8(ED25519_verify(messageBuffer.typed, 64, signatureBuffer.typed, boringPublic.typed))
        // (BoringSSL's form of the private key is AWS-LC's too: seed ‖ public key.)
        case (.awsLC, .sign):
            precondition(awslc_ed25519_sign(output.typed, messageBuffer.typed, 64, boringPrivate.typed) == 1)
            return output.first
        case (.awsLC, .verify):
            return UInt8(awslc_ed25519_verify(signatureBuffer.typed, messageBuffer.typed, 64, boringPublic.typed))
        default:
            preconditionFailure("no Ed25519 in \(implementation.rawValue)")
        }
    }

    /// Whether ours verifies what `sign` recorded.
    public func ourVerification(of signature: [UInt8]) -> Bool {
        let message = message
        return oursPublic.isValidSignature(signature.span.bytes, for: message.span.bytes)
    }
}
