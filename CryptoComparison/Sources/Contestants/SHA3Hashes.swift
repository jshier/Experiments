internal import BytesCrypto
internal import CCryptoBoringSSL
internal import Crypto
internal import CryptoKit
internal import Foundation

/// SHA-3, SHAKE, and MD5: the hashes whose libraries differ from SHA-2's. BoringSSL's Keccak is internal (ML-KEM's), so the
/// SHA-3 rows have CryptoKit and swift-crypto (XKCP's portable C); MD5 has CryptoKit's `Insecure.MD5` and BoringSSL's
/// (CommonCrypto's `CC_MD5` is deprecated: a warning in every build).
public enum OtherHashAlgorithm: String, CaseIterable, Sendable {
    case sha3_256 = "SHA3-256", sha3_512 = "SHA3-512", shake128 = "SHAKE128", shake256 = "SHAKE256", md5 = "MD5"

    /// The digest, or the output the SHAKE rows read: 32 and 64 bytes, as ML-KEM's XOF and PRF read at a time.
    public var digestByteCount: Int {
        switch self {
        case .sha3_256, .shake128: 32
        case .sha3_512, .shake256: 64
        case .md5: 16
        }
    }

    /// Which implementations have this hash.
    public var implementations: [Implementation] {
        switch self {
        case .sha3_256, .sha3_512: [.bytes, .cryptoKit, .swiftCrypto]
        case .shake128, .shake256: [.bytes]
        case .md5: [.bytes, .cryptoKit, .boringSSL, .swiftCrypto]
        }
    }
}

/// One message hashed: `output` holds the digest.
public final class OtherHashContest: @unchecked Sendable {
    public let algorithm: OtherHashAlgorithm
    public let size: Int
    let message: Buffer
    let messageData: Data
    public let output = Buffer(count: 64)

    public init(_ algorithm: OtherHashAlgorithm, size: Int) {
        self.algorithm = algorithm
        self.size = size
        let bytes = seededBytes(size, seed: 14)
        message = Buffer(bytes)
        messageData = Data(bytes)
    }

    public var digest: [UInt8] { output.bytes(algorithm.digestByteCount) }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes: bytes()
        case .cryptoKit: cryptoKit()
        case .boringSSL: boringSSL()
        case .swiftCrypto: swiftCrypto()
        case .commonCrypto, .security: preconditionFailure("not in \(implementation.rawValue)")
        }
        return output.first
    }

    func bytes() {
        let input = message.span(size)
        var out = output.mutableSpan(algorithm.digestByteCount)
        switch algorithm {
        case .sha3_256:
            var hash = BytesCrypto.SHA3_256()
            hash.update(input)
            hash.finalize(into: &out)
        case .sha3_512:
            var hash = BytesCrypto.SHA3_512()
            hash.update(input)
            hash.finalize(into: &out)
        case .shake128: SHAKE128.hash(input, into: &out)
        case .shake256: SHAKE256.hash(input, into: &out)
        case .md5:
            var hash = BytesCrypto.MD5()
            hash.update(input)
            hash.finalize(into: &out)
        }
    }

    func cryptoKit() {
        switch algorithm {
        case .sha3_256: copy(CryptoKit.SHA3_256.hash(data: messageData))
        case .sha3_512: copy(CryptoKit.SHA3_512.hash(data: messageData))
        case .md5: copy(CryptoKit.Insecure.MD5.hash(data: messageData))
        case .shake128, .shake256: preconditionFailure("CryptoKit has no SHAKE")
        }
    }

    func swiftCrypto() {
        switch algorithm {
        case .sha3_256: copy(Crypto.SHA3_256.hash(data: messageData))
        case .sha3_512: copy(Crypto.SHA3_512.hash(data: messageData))
        case .md5: copy(Crypto.Insecure.MD5.hash(data: messageData))
        case .shake128, .shake256: preconditionFailure("swift-crypto has no SHAKE")
        }
    }

    func boringSSL() {
        switch algorithm {
        case .md5: _ = CCryptoBoringSSL_MD5(message.typed, size, output.typed)
        default: preconditionFailure("BoringSSL's Keccak is internal")
        }
    }

    /// The digest's bytes into `output`, through its contiguous storage (as `HashContest.copy`).
    private func copy(_ digest: some ContiguousBytes) {
        digest.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
    }
}
