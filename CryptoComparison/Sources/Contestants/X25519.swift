internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation

/// What an X25519 row does.
public enum X25519Operation: String, CaseIterable, Sendable {
    /// The public key of a given private key (X25519 of the base point).
    case publicKey = "public key from private"
    /// The shared secret with a peer's public key.
    case sharedSecret = "shared secret"
}

/// X25519's keys for every library (the same private key and peer everywhere), and its operations.
public final class X25519Contest: @unchecked Sendable {
    /// When set, operations store their result in `output` (the tests'; timed runs don't).
    public var recording = false
    public let output = Buffer(count: 32)

    let privateRaw = seededBytes(32, seed: 71)
    let peerRaw: [UInt8]
    let privateBuffer: Buffer
    let peerBuffer: Buffer

    let ours: BytesCrypto.X25519.PrivateKey
    let oursPeer: BytesCrypto.X25519.PublicKey
    let kit: CryptoKit.Curve25519.KeyAgreement.PrivateKey
    let kitPeer: CryptoKit.Curve25519.KeyAgreement.PublicKey
    let swift: Crypto.Curve25519.KeyAgreement.PrivateKey
    let swiftPeer: Crypto.Curve25519.KeyAgreement.PublicKey

    public init() {
        let peerPrivate = try! CryptoKit.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seededBytes(32, seed: 72))
        peerRaw = [UInt8](peerPrivate.publicKey.rawRepresentation)
        privateBuffer = Buffer(privateRaw)
        peerBuffer = Buffer(peerRaw)
        let raw = privateRaw, peer = peerRaw
        ours = try! BytesCrypto.X25519.PrivateKey(rawRepresentation: raw.span.bytes)
        oursPeer = try! BytesCrypto.X25519.PublicKey(rawRepresentation: peer.span.bytes)
        kit = try! CryptoKit.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw)
        kitPeer = try! CryptoKit.Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw)
        swift = try! Crypto.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw)
        swiftPeer = try! Crypto.Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw)
    }

    public static let implementations: [Implementation] = [.bytes, .cryptoKit, .boringSSL, .awsLC, .swiftCrypto]

    /// The result `recording` stored.
    public var recorded: [UInt8] { output.bytes(32) }

    /// CryptoKit's answer, for the tests.
    public func expected(_ operation: X25519Operation) -> [UInt8] {
        switch operation {
        case .publicKey: [UInt8](kit.publicKey.rawRepresentation)
        case .sharedSecret: try! kit.sharedSecretFromKeyAgreement(with: kitPeer).withUnsafeBytes { [UInt8]($0) }
        }
    }

    private func record<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        guard recording else { return }
        var index = 0
        for byte in bytes {
            output.pointer[index] = byte
            index &+= 1
        }
    }

    @inline(never)
    public func run(_ implementation: Implementation, _ operation: X25519Operation) -> UInt8 {
        switch (implementation, operation) {
        case (.bytes, .publicKey):
            let raw = privateRaw
            let key = try! BytesCrypto.X25519.PrivateKey(rawRepresentation: raw.span.bytes)
            let bytes = key.publicKey.rawBytes
            record(bytes.span.bytes.withUnsafeBytes { [UInt8]($0) })
            return bytes[0]
        case (.bytes, .sharedSecret):
            let secret = try! ours.sharedSecret(with: oursPeer)
            record(secret.span.bytes.withUnsafeBytes { [UInt8]($0) })
            return secret[0]
        case (.cryptoKit, .publicKey):
            let bytes = try! CryptoKit.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw).publicKey.rawRepresentation
            record(bytes)
            return bytes.first!
        case (.cryptoKit, .sharedSecret):
            return try! kit.sharedSecretFromKeyAgreement(with: kitPeer).withUnsafeBytes { record($0); return $0[0] }
        case (.swiftCrypto, .publicKey):
            let bytes = try! Crypto.Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw).publicKey.rawRepresentation
            record(bytes)
            return bytes.first!
        case (.swiftCrypto, .sharedSecret):
            return try! swift.sharedSecretFromKeyAgreement(with: swiftPeer).withUnsafeBytes { record($0); return $0[0] }
        case (.boringSSL, .publicKey):
            X25519_public_from_private(output.typed, privateBuffer.typed)
            return output.first
        case (.boringSSL, .sharedSecret):
            precondition(X25519(output.typed, privateBuffer.typed, peerBuffer.typed) == 1)
            return output.first
        case (.awsLC, .publicKey):
            awslc_x25519_public(output.typed, privateBuffer.typed)
            return output.first
        case (.awsLC, .sharedSecret):
            precondition(awslc_x25519(output.typed, privateBuffer.typed, peerBuffer.typed) == 1)
            return output.first
        default:
            preconditionFailure("no X25519 in \(implementation.rawValue)")
        }
    }
}
