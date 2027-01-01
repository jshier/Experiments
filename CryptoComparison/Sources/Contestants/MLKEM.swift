internal import Bytes
internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation

/// What an ML-KEM-768 row does.
public enum MLKEMOperation: String, CaseIterable, Sendable {
    /// A new random key and its public key's 1,184 bytes.
    case generate = "generate key"
    /// A public key read from its bytes, which every library checks and expands, and a new secret encapsulated to it.
    case encapsulate = "parse key and encapsulate"
    /// A ciphertext decapsulated with a private key that's kept.
    case decapsulate
}

/// ML-KEM-768 with one key, from a fixed seed, in every library.
public final class MLKEMContest: @unchecked Sendable {
    let ours: BytesCrypto.MLKEM768.PrivateKey
    let kit: CryptoKit.MLKEM768.PrivateKey
    let swift: Crypto.MLKEM768.PrivateKey
    let boring = UnsafeMutablePointer<MLKEM768_private_key>.allocate(capacity: 1)
    let aws: UnsafeMutableRawPointer
    let publicKey: Buffer
    let publicData: Data
    let ciphertext: Buffer
    let ciphertextData: Data
    /// The last secret, and the last ciphertext or public key.
    let secret = Buffer(count: 32)
    let output = Buffer(count: 1184)

    public init() {
        let seed = seededBytes(64, seed: 768)
        ours = try! BytesCrypto.MLKEM768.PrivateKey(seedRepresentation: seed.span.bytes)
        kit = try! CryptoKit.MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil)
        swift = try! Crypto.MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil)
        precondition(MLKEM768_private_key_from_seed(boring, seed, 64) == 1)
        aws = awslc_mlkem768_new(seed)
        let bytes = ours.publicKey.rawRepresentation
        publicKey = Buffer(bytes)
        publicData = Data(bytes)
        let result = try! kit.publicKey.encapsulate()
        ciphertext = Buffer(Array(result.encapsulated))
        ciphertextData = result.encapsulated
        expectedSecret = result.sharedSecret.withUnsafeBytes { Array($0) }
    }

    deinit {
        boring.deallocate()
        awslc_mlkem768_free(aws)
    }

    public static let implementations: [Implementation] = [.bytes, .cryptoKit, .boringSSL, .awsLC, .swiftCrypto]
    /// The secret in the ciphertext the decapsulation row takes.
    public let expectedSecret: [UInt8]
    public var lastSecret: [UInt8] { secret.bytes(32) }
    public func poison() {
        secret.poison()
        output.poison()
    }

    /// The secret in the ciphertext the last encapsulation wrote, by BoringSSL.
    public func openLastCiphertext() -> [UInt8] {
        var opened = [UInt8](repeating: 0, count: 32)
        precondition(MLKEM768_decap(&opened, output.typed, 1088, boring) == 1)
        return opened
    }

    @inline(never)
    public func run(_ implementation: Implementation, _ operation: MLKEMOperation) -> UInt8 {
        switch (implementation, operation) {
        case (.bytes, .generate):
            output.pointer.storeBytes(of: BytesCrypto.MLKEM768.PrivateKey().publicKey.rawBytes, as: InlineArray<1184, UInt8>.self)
        case (.bytes, .encapsulate):
            let result = try! BytesCrypto.MLKEM768.PublicKey(rawRepresentation: publicKey.span(1184)).encapsulate()
            output.pointer.storeBytes(of: result.ciphertext, as: InlineArray<1088, UInt8>.self)
            secret.pointer.storeBytes(of: result.sharedSecret, as: InlineArray<32, UInt8>.self)
        case (.bytes, .decapsulate):
            secret.pointer.storeBytes(of: try! ours.decapsulate(ciphertext.span(1088)), as: InlineArray<32, UInt8>.self)
        case (.cryptoKit, .generate):
            try! CryptoKit.MLKEM768.PrivateKey().publicKey.rawRepresentation.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case (.cryptoKit, .encapsulate):
            let result = try! CryptoKit.MLKEM768.PublicKey(rawRepresentation: publicData).encapsulate()
            result.encapsulated.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
            result.sharedSecret.withUnsafeBytes { secret.pointer.copyMemory(from: $0) }
        case (.cryptoKit, .decapsulate):
            try! kit.decapsulate(ciphertextData).withUnsafeBytes { secret.pointer.copyMemory(from: $0) }
        case (.swiftCrypto, .generate):
            try! Crypto.MLKEM768.PrivateKey().publicKey.rawRepresentation.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case (.swiftCrypto, .encapsulate):
            let result = try! Crypto.MLKEM768.PublicKey(rawRepresentation: publicData).encapsulate()
            result.encapsulated.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
            result.sharedSecret.withUnsafeBytes { secret.pointer.copyMemory(from: $0) }
        case (.swiftCrypto, .decapsulate):
            try! swift.decapsulate(ciphertextData).withUnsafeBytes { secret.pointer.copyMemory(from: $0) }
        case (.boringSSL, .generate):
            withUnsafeTemporaryAllocation(of: MLKEM768_private_key.self, capacity: 1) {
                MLKEM768_generate_key(output.typed, nil, $0.baseAddress!)
            }
        case (.boringSSL, .encapsulate):
            withUnsafeTemporaryAllocation(of: MLKEM768_public_key.self, capacity: 1) { key in
                var bytes = CBS()
                CBS_init(&bytes, publicKey.typed, 1184)
                precondition(MLKEM768_parse_public_key(key.baseAddress!, &bytes) == 1)
                MLKEM768_encap(output.typed, secret.typed, key.baseAddress!)
            }
        case (.boringSSL, .decapsulate):
            precondition(MLKEM768_decap(secret.typed, ciphertext.typed, 1088, boring) == 1)
        case (.awsLC, .generate): precondition(awslc_mlkem768_generate(output.typed) == 1)
        case (.awsLC, .encapsulate): precondition(awslc_mlkem768_encapsulate(publicKey.typed, output.typed, secret.typed) == 1)
        case (.awsLC, .decapsulate): precondition(awslc_mlkem768_decapsulate(aws, ciphertext.typed, secret.typed) == 1)
        default:
            preconditionFailure("no ML-KEM in \(implementation)")
        }
        return operation == .decapsulate ? secret.first : output.first
    }
}
