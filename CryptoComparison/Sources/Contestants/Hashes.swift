internal import BytesCrypto
internal import CAWSLC
internal import CCryptoBoringSSL
internal import CommonCrypto
internal import Crypto
internal import CryptoExtras
internal import CryptoKit
internal import Foundation

/// SHA-1 and SHA-2.
public enum HashAlgorithm: String, CaseIterable, Sendable {
    case sha1 = "SHA-1", sha224 = "SHA-224", sha256 = "SHA-256", sha384 = "SHA-384", sha512 = "SHA-512"

    public var digestByteCount: Int {
        switch self {
        case .sha1: 20
        case .sha224: 28
        case .sha256: 32
        case .sha384: 48
        case .sha512: 64
        }
    }

    var boringMD: OpaquePointer {
        switch self {
        case .sha1: EVP_sha1()
        case .sha224: EVP_sha224()
        case .sha256: EVP_sha256()
        case .sha384: EVP_sha384()
        case .sha512: EVP_sha512()
        }
    }
}

/// One message hashed: `output` holds the digest.
public final class HashContest: @unchecked Sendable {
    public let algorithm: HashAlgorithm
    public let size: Int
    let message: Buffer
    let messageData: Data
    public let output = Buffer(count: 64)

    public init(_ algorithm: HashAlgorithm, size: Int) {
        self.algorithm = algorithm
        self.size = size
        let bytes = seededBytes(size, seed: 11)
        message = Buffer(bytes)
        messageData = Data(bytes)
    }

    public var digest: [UInt8] { output.bytes(algorithm.digestByteCount) }

    /// Which implementations have this hash.
    public var implementations: [Implementation] {
        algorithm == .sha224 ? [.bytes, .commonCrypto, .boringSSL, .awsLC] : [.bytes, .cryptoKit, .commonCrypto, .boringSSL, .awsLC, .swiftCrypto]
    }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes: bytes()
        case .cryptoKit: cryptoKit()
        case .commonCrypto: commonCrypto()
        case .boringSSL: boringSSL()
        case .awsLC: awslc_hash(Int32(algorithm.digestByteCount), message.typed, size, output.typed)
        case .swiftCrypto: swiftCrypto()
        case .security: preconditionFailure("no Security hash")
        }
        return output.first
    }

    func bytes() {
        let input = message.span(size)
        var out = output.mutableSpan(algorithm.digestByteCount)
        switch algorithm {
        case .sha1:
            var hash = BytesCrypto.SHA1()
            hash.update(input)
            hash.finalize(into: &out)
        case .sha224:
            var hash = BytesCrypto.SHA224()
            hash.update(input)
            hash.finalize(into: &out)
        case .sha256:
            var hash = BytesCrypto.SHA256()
            hash.update(input)
            hash.finalize(into: &out)
        case .sha384:
            var hash = BytesCrypto.SHA384()
            hash.update(input)
            hash.finalize(into: &out)
        case .sha512:
            var hash = BytesCrypto.SHA512()
            hash.update(input)
            hash.finalize(into: &out)
        }
    }

    func cryptoKit() {
        switch algorithm {
        case .sha1: copy(CryptoKit.Insecure.SHA1.hash(data: messageData))
        case .sha256: copy(CryptoKit.SHA256.hash(data: messageData))
        case .sha384: copy(CryptoKit.SHA384.hash(data: messageData))
        case .sha512: copy(CryptoKit.SHA512.hash(data: messageData))
        case .sha224: preconditionFailure("CryptoKit has no SHA-224")
        }
    }

    func swiftCrypto() {
        switch algorithm {
        case .sha1: copy(Crypto.Insecure.SHA1.hash(data: messageData))
        case .sha256: copy(Crypto.SHA256.hash(data: messageData))
        case .sha384: copy(Crypto.SHA384.hash(data: messageData))
        case .sha512: copy(Crypto.SHA512.hash(data: messageData))
        case .sha224: preconditionFailure("swift-crypto has no SHA-224")
        }
    }

    /// The digest's bytes into `output` (the API rows' result, so the tests can read it), through its contiguous
    /// storage: iterating it built an `Array` in swift-crypto (`makeIterator`), mallocs the row then charged to it.
    private func copy(_ digest: some ContiguousBytes) {
        digest.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
    }

    func commonCrypto() {
        let length = CC_LONG(size)
        switch algorithm {
        case .sha1: _ = CC_SHA1(message.base, length, output.typed)
        case .sha224: _ = CC_SHA224(message.base, length, output.typed)
        case .sha256: _ = CC_SHA256(message.base, length, output.typed)
        case .sha384: _ = CC_SHA384(message.base, length, output.typed)
        case .sha512: _ = CC_SHA512(message.base, length, output.typed)
        }
    }

    func boringSSL() {
        let input = message.typed
        switch algorithm {
        case .sha1: _ = SHA1(input, size, output.typed)
        case .sha224: _ = SHA224(input, size, output.typed)
        case .sha256: _ = SHA256(input, size, output.typed)
        case .sha384: _ = SHA384(input, size, output.typed)
        case .sha512: _ = SHA512(input, size, output.typed)
        }
    }
}

/// HMAC of one message under one key: `output` holds the tag.
public final class HMACContest: @unchecked Sendable {
    public let algorithm: HashAlgorithm
    public let size: Int
    let message: Buffer
    let messageData: Data
    let key: Buffer
    let keyBytes: [UInt8]
    let cryptoKitKey: CryptoKit.SymmetricKey
    let swiftCryptoKey: Crypto.SymmetricKey
    public let output = Buffer(count: 64)

    public init(_ algorithm: HashAlgorithm, size: Int) {
        self.algorithm = algorithm
        self.size = size
        let bytes = seededBytes(size, seed: 12)
        message = Buffer(bytes)
        messageData = Data(bytes)
        keyBytes = seededBytes(32, seed: 13)
        key = Buffer(keyBytes)
        cryptoKitKey = CryptoKit.SymmetricKey(data: keyBytes)
        swiftCryptoKey = Crypto.SymmetricKey(data: keyBytes)
    }

    public var tag: [UInt8] { output.bytes(algorithm.digestByteCount) }

    public var implementations: [Implementation] {
        algorithm == .sha224 ? [.bytes, .commonCrypto, .boringSSL, .awsLC] : [.bytes, .cryptoKit, .commonCrypto, .boringSSL, .awsLC, .swiftCrypto]
    }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes: bytes()
        case .cryptoKit: cryptoKit()
        case .commonCrypto: commonCrypto()
        case .boringSSL: boringSSL()
        case .awsLC: awslc_hmac(Int32(algorithm.digestByteCount), key.typed, 32, message.typed, size, output.typed)
        case .swiftCrypto: swiftCrypto()
        case .security: preconditionFailure("no Security HMAC")
        }
        return output.first
    }

    func bytes() {
        let input = message.span(size), keySpan = key.span(32)
        var out = output.mutableSpan(algorithm.digestByteCount)
        switch algorithm {
        case .sha1: BytesCrypto.HMAC<BytesCrypto.SHA1>.authenticationCode(for: input, key: keySpan, into: &out)
        case .sha224: BytesCrypto.HMAC<BytesCrypto.SHA224>.authenticationCode(for: input, key: keySpan, into: &out)
        case .sha256: BytesCrypto.HMAC<BytesCrypto.SHA256>.authenticationCode(for: input, key: keySpan, into: &out)
        case .sha384: BytesCrypto.HMAC<BytesCrypto.SHA384>.authenticationCode(for: input, key: keySpan, into: &out)
        case .sha512: BytesCrypto.HMAC<BytesCrypto.SHA512>.authenticationCode(for: input, key: keySpan, into: &out)
        }
    }

    func cryptoKit() {
        switch algorithm {
        case .sha1: copy(CryptoKit.HMAC<CryptoKit.Insecure.SHA1>.authenticationCode(for: messageData, using: cryptoKitKey))
        case .sha256: copy(CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: messageData, using: cryptoKitKey))
        case .sha384: copy(CryptoKit.HMAC<CryptoKit.SHA384>.authenticationCode(for: messageData, using: cryptoKitKey))
        case .sha512: copy(CryptoKit.HMAC<CryptoKit.SHA512>.authenticationCode(for: messageData, using: cryptoKitKey))
        case .sha224: preconditionFailure("CryptoKit has no SHA-224")
        }
    }

    func swiftCrypto() {
        switch algorithm {
        case .sha1: copy(Crypto.HMAC<Crypto.Insecure.SHA1>.authenticationCode(for: messageData, using: swiftCryptoKey))
        case .sha256: copy(Crypto.HMAC<Crypto.SHA256>.authenticationCode(for: messageData, using: swiftCryptoKey))
        case .sha384: copy(Crypto.HMAC<Crypto.SHA384>.authenticationCode(for: messageData, using: swiftCryptoKey))
        case .sha512: copy(Crypto.HMAC<Crypto.SHA512>.authenticationCode(for: messageData, using: swiftCryptoKey))
        case .sha224: preconditionFailure("swift-crypto has no SHA-224")
        }
    }

    /// The tag's bytes into `output`, through its contiguous storage (iterating it allocated in swift-crypto).
    private func copy(_ tag: some ContiguousBytes) {
        tag.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
    }

    func commonCrypto() {
        let algorithm = switch self.algorithm {
        case .sha1: CCHmacAlgorithm(kCCHmacAlgSHA1)
        case .sha224: CCHmacAlgorithm(kCCHmacAlgSHA224)
        case .sha256: CCHmacAlgorithm(kCCHmacAlgSHA256)
        case .sha384: CCHmacAlgorithm(kCCHmacAlgSHA384)
        case .sha512: CCHmacAlgorithm(kCCHmacAlgSHA512)
        }
        CCHmac(algorithm, key.base, 32, message.base, size, output.base)
    }

    func boringSSL() {
        var length: UInt32 = 0
        _ = HMAC(algorithm.boringMD, key.base, 32, message.typed, size, output.typed, &length)
    }
}

/// HKDF with SHA-256 (extract, then expand to 32 bytes): a TLS-style key derivation.
public final class HKDFContest: @unchecked Sendable {
    let secret = seededBytes(32, seed: 21)
    let salt = seededBytes(32, seed: 22)
    let info = Array("tls13 c hs traffic".utf8)
    let secretBuffer: Buffer, saltBuffer: Buffer, infoBuffer: Buffer
    let saltData: Data, infoData: Data
    /// The secret as CryptoKit and swift-crypto take it, made once (until 2026-12-30 in every call, which nobody else paid).
    let cryptoKitSecret: CryptoKit.SymmetricKey, swiftCryptoSecret: Crypto.SymmetricKey
    let pseudorandomKey = Buffer(count: 32)
    public let output = Buffer(count: 32)

    public init() {
        secretBuffer = Buffer(secret)
        saltBuffer = Buffer(salt)
        infoBuffer = Buffer(info)
        cryptoKitSecret = CryptoKit.SymmetricKey(data: secret)
        swiftCryptoSecret = Crypto.SymmetricKey(data: secret)
        saltData = Data(salt)
        infoData = Data(info)
    }

    public var key: [UInt8] { output.bytes(32) }
    public var implementations: [Implementation] { [.bytes, .cryptoKit, .boringSSL, .swiftCrypto] }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var prk = pseudorandomKey.mutableSpan(32)
            BytesCrypto.HKDF<BytesCrypto.SHA256>.extract(salt: saltBuffer.span(32), inputKeyMaterial: secretBuffer.span(32), into: &prk)
            var out = output.mutableSpan(32)
            BytesCrypto.HKDF<BytesCrypto.SHA256>.expand(pseudorandomKey: pseudorandomKey.span(32), info: infoBuffer.span(info.count), into: &out)
        case .cryptoKit:
            let key = CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(
                inputKeyMaterial: cryptoKitSecret, salt: saltData, info: infoData, outputByteCount: 32
            )
            key.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .swiftCrypto:
            let key = Crypto.HKDF<Crypto.SHA256>.deriveKey(
                inputKeyMaterial: swiftCryptoSecret, salt: saltData, info: infoData, outputByteCount: 32
            )
            key.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .boringSSL:
            _ = HKDF(
                output.typed, 32, EVP_sha256(), secretBuffer.typed, 32, saltBuffer.typed, 32, infoBuffer.typed, info.count
            )
        case .security, .commonCrypto, .awsLC:
            preconditionFailure("no HKDF")
        }
        return output.first
    }
}

/// PBKDF2-HMAC: WinZip AES's (SHA-1, 1,000 iterations, 66 bytes: four SHA-1 blocks) and SHA-256's (1,000, 32 bytes).
public final class PBKDF2Contest: @unchecked Sendable {
    public let algorithm: HashAlgorithm
    public let iterations: Int
    public let outputByteCount: Int
    let password = Array("correct horse battery staple".utf8)
    let salt = seededBytes(16, seed: 31)
    let passwordBuffer: Buffer, saltBuffer: Buffer
    let passwordData: Data, saltData: Data
    public let output = Buffer(count: 128)

    public init(_ algorithm: HashAlgorithm, iterations: Int = 1000, outputByteCount: Int) {
        precondition(algorithm == .sha1 || algorithm == .sha256, "SHA-1 or SHA-256")
        self.algorithm = algorithm
        self.iterations = iterations
        self.outputByteCount = outputByteCount
        passwordBuffer = Buffer(password)
        saltBuffer = Buffer(salt)
        passwordData = Data(password)
        saltData = Data(salt)
    }

    public var key: [UInt8] { output.bytes(outputByteCount) }
    public var implementations: [Implementation] { [.bytes, .commonCrypto, .boringSSL, .swiftCrypto] }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var out = output.mutableSpan(outputByteCount)
            if algorithm == .sha1 {
                BytesCrypto.PBKDF2.deriveKey(BytesCrypto.SHA1.self, password: passwordBuffer.span(password.count), salt: saltBuffer.span(16), iterations: iterations, into: &out)
            } else {
                BytesCrypto.PBKDF2.deriveKey(BytesCrypto.SHA256.self, password: passwordBuffer.span(password.count), salt: saltBuffer.span(16), iterations: iterations, into: &out)
            }
        case .commonCrypto:
            let prf = algorithm == .sha1 ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            _ = CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), passwordBuffer.base.assumingMemoryBound(to: CChar.self), password.count, saltBuffer.typed, 16, prf,
                UInt32(iterations), output.typed, outputByteCount
            )
        case .boringSSL:
            _ = PKCS5_PBKDF2_HMAC(
                passwordBuffer.base.assumingMemoryBound(to: CChar.self), password.count, saltBuffer.typed, 16, UInt32(iterations), algorithm.boringMD,
                outputByteCount, output.typed
            )
        case .swiftCrypto:
            let function: KDF.Insecure.PBKDF2.HashFunction = algorithm == .sha1 ? .insecureSHA1 : .sha256
            let key = try! KDF.Insecure.PBKDF2.deriveKey(
                from: passwordData, salt: saltData, using: function, outputByteCount: outputByteCount, unsafeUncheckedRounds: iterations
            )
            key.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .cryptoKit, .security, .awsLC:
            preconditionFailure("no PBKDF2")
        }
        return output.first
    }
}
