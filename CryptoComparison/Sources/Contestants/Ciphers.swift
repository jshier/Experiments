internal import Bytes
internal import BytesCrypto
internal import CCryptoBoringSSL
internal import CommonCrypto
internal import Crypto
internal import CryptoExtras
internal import CryptoKit
internal import Foundation

/// AES-128 or AES-256 in counter mode (a 96-bit nonce and a 32-bit big-endian counter from 0, so every library's counter
/// layout agrees: none carries past 32 bits here): `output` holds the ciphertext.
public final class AESCTRContest: @unchecked Sendable {
    public let keyBits: Int
    public let size: Int
    let message: Buffer
    let messageData: Data
    let keyBytes: [UInt8]
    let key: Buffer
    let iv: Buffer
    let ivBytes: [UInt8]
    let aes: BytesCrypto.AES
    var boringKey = AES_KEY()
    let boringCounter = Buffer(count: 16), boringStream = Buffer(count: 16)
    let swiftCryptoKey: Crypto.SymmetricKey
    let swiftCryptoNonce: Crypto.AES._CTR.Nonce
    public let output: Buffer

    public init(keyBits: Int, size: Int) {
        self.keyBits = keyBits
        self.size = size
        let bytes = seededBytes(size, seed: 41)
        message = Buffer(bytes)
        messageData = Data(bytes)
        keyBytes = seededBytes(keyBits / 8, seed: 42)
        key = Buffer(keyBytes)
        ivBytes = seededBytes(12, seed: 43) + [0, 0, 0, 0]
        iv = Buffer(ivBytes)
        aes = BytesCrypto.AES(key: key.span(keyBits / 8))
        _ = CCryptoBoringSSL_AES_set_encrypt_key(key.typed, UInt32(keyBits), &boringKey)
        swiftCryptoKey = Crypto.SymmetricKey(data: keyBytes)
        swiftCryptoNonce = try! Crypto.AES._CTR.Nonce(nonceBytes: ivBytes)
        output = Buffer(count: size)
    }

    public var ciphertext: [UInt8] { output.bytes(size) }
    public var implementations: [Implementation] { [.bytes, .commonCrypto, .boringSSL, .swiftCrypto] }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var counter = BytesCrypto.AES.Counter(bigEndian32BitCounterIn: iv.span(16))
            var out = output.mutableSpan(size)
            aes.counterMode(message.span(size), into: &out, counter: &counter)
        case .commonCrypto:
            // A cryptor per message, as a one-shot caller makes (CommonCrypto has no one-shot CTR).
            var cryptor: CCCryptorRef?
            _ = CCCryptorCreateWithMode(
                CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), iv.base, key.base, keyBits / 8,
                nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor
            )
            var moved = 0
            _ = CCCryptorUpdate(cryptor, message.base, size, output.base, size, &moved)
            CCCryptorRelease(cryptor)
        case .boringSSL:
            // The counter and keystream block in fixture memory: arrays made here cost two mallocs a call (the row's
            // earlier "Malloc 2"), harness work the others don't pay.
            boringCounter.base.copyMemory(from: iv.base, byteCount: 16)
            var used: UInt32 = 0
            CCryptoBoringSSL_AES_ctr128_encrypt(message.typed, output.typed, size, &boringKey, boringCounter.typed, boringStream.typed, &used)
        case .swiftCrypto:
            let ciphertext = try! Crypto.AES._CTR.encrypt(messageData, using: swiftCryptoKey, nonce: swiftCryptoNonce)
            ciphertext.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .cryptoKit, .security:
            preconditionFailure("no AES-CTR")
        }
        return output.first
    }

    /// Bytes' multi-core form, in place over `output` (each run encrypts what the last left: the same work).
    @inline(never)
    public func runLanes(_ lanes: Int) -> UInt8 {
        var counter = BytesCrypto.AES.Counter(bigEndian32BitCounterIn: iv.span(16))
        var out = output.mutableSpan(size)
        aes.counterMode(&out, counter: &counter, lanes: lanes)
        return output.first
    }
}

/// An AEAD: AES-128-GCM, AES-256-GCM, or ChaCha20-Poly1305.
public enum AEADAlgorithm: String, CaseIterable, Sendable {
    case aes128GCM = "AES-128-GCM", aes256GCM = "AES-256-GCM", chaCha20Poly1305 = "ChaCha20-Poly1305"

    public var keyByteCount: Int { self == .aes128GCM ? 16 : 32 }

    var boringAEAD: OpaquePointer {
        switch self {
        case .aes128GCM: CCryptoBoringSSL_EVP_aead_aes_128_gcm()
        case .aes256GCM: CCryptoBoringSSL_EVP_aead_aes_256_gcm()
        case .chaCha20Poly1305: CCryptoBoringSSL_EVP_aead_chacha20_poly1305()
        }
    }
}

/// One AEAD message: sealed in place (core rows) or by each library's one-shot call (API rows), and opened from a
/// ciphertext restored before each open (every implementation pays the same copy). `work` holds the message (and the
/// tag after it, for BoringSSL); `tag` the tag; `opened` the result of an open.
public final class AEADContest: @unchecked Sendable {
    public let algorithm: AEADAlgorithm
    public let size: Int
    public let aadSize: Int
    let plaintext: [UInt8]
    let plaintextData: Data
    let aad: Buffer
    let aadData: Data
    let keyBytes: [UInt8]
    let nonceBytes: [UInt8]
    let nonce: Buffer
    let aesGCM: BytesCrypto.AESGCM?
    let chaCha: BytesCrypto.ChaCha20Poly1305?
    let boring: UnsafeMutablePointer<EVP_AEAD_CTX>
    let cryptoKitKey: CryptoKit.SymmetricKey
    let swiftCryptoKey: Crypto.SymmetricKey
    /// The sealed message (BoringSSL's), for the open rows.
    let sealed: Buffer
    let sealedData: Data
    let sealedTag: [UInt8]
    let sealedTagData: Data
    public let work: Buffer
    public let tag = Buffer(count: 16)

    public init(_ algorithm: AEADAlgorithm, size: Int, aadSize: Int = 13) {
        self.algorithm = algorithm
        self.size = size
        self.aadSize = aadSize
        plaintext = seededBytes(size, seed: 51)
        plaintextData = Data(plaintext)
        let aadBytes = seededBytes(aadSize, seed: 52)
        aad = Buffer(aadBytes)
        aadData = Data(aadBytes)
        keyBytes = seededBytes(algorithm.keyByteCount, seed: 53)
        nonceBytes = seededBytes(12, seed: 54)
        nonce = Buffer(nonceBytes)
        let key = keyBytes
        aesGCM = algorithm == .chaCha20Poly1305 ? nil : BytesCrypto.AESGCM(key: key.span.bytes)
        chaCha = algorithm == .chaCha20Poly1305 ? BytesCrypto.ChaCha20Poly1305(key: key.span.bytes) : nil
        boring = key.withUnsafeBufferPointer { CCryptoBoringSSL_EVP_AEAD_CTX_new(algorithm.boringAEAD, $0.baseAddress, $0.count, 16)! }
        cryptoKitKey = CryptoKit.SymmetricKey(data: keyBytes)
        swiftCryptoKey = Crypto.SymmetricKey(data: keyBytes)
        work = Buffer(count: size + 16)
        // The reference sealing, BoringSSL's: ciphertext ‖ tag.
        sealed = Buffer(count: size + 16)
        var length = 0
        let plain = Buffer(plaintext, capacity: max(size, 1))
        precondition(CCryptoBoringSSL_EVP_AEAD_CTX_seal(
            boring, sealed.typed, &length, size + 16, nonce.typed, 12, plain.typed, size, aad.typed, aadSize
        ) == 1)
        let all = sealed.bytes(size + 16)
        sealedData = Data(all[0..<size])
        sealedTag = Array(all[size...])
        sealedTagData = Data(sealedTag)
    }

    deinit { CCryptoBoringSSL_EVP_AEAD_CTX_free(boring) }

    /// The ciphertext and tag a seal wrote (`work` for in-place sealing; the tag in `tag`).
    public var sealedOutput: [UInt8] { work.bytes(size) + tag.bytes(16) }
    /// The reference: BoringSSL's ciphertext and tag.
    public var reference: [UInt8] { sealed.bytes(size + 16) }
    public var openedOutput: [UInt8] { work.bytes(size) }
    public var expectedPlaintext: [UInt8] { plaintext }

    public var implementations: [Implementation] { [.bytes, .cryptoKit, .boringSSL, .swiftCrypto] }

    /// The plaintext into `work`, for a seal to start from (tests; a timed seal runs over whatever `work` holds).
    public func resetPlaintext() { work.set(plaintext) }

    /// Seals `work` in place (BoringSSL appends its tag; the others' tags go to `tag`).
    @inline(never)
    public func seal(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var message = work.mutableSpan(size)
            let result = aesGCM.map { $0.seal(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize)) }
                ?? chaCha!.seal(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize))
            for index in 0..<16 {
                tag.pointer[index] = result[index]
            }
        case .boringSSL:
            var length = 0
            _ = CCryptoBoringSSL_EVP_AEAD_CTX_seal(boring, work.typed, &length, size + 16, nonce.typed, 12, work.typed, size, aad.typed, aadSize)
            UnsafeMutableRawBufferPointer(rebasing: tag.pointer[0..<16]).copyMemory(from: UnsafeRawBufferPointer(rebasing: work.pointer[size..<(size + 16)]))
        case .cryptoKit:
            let message = Data(bytesNoCopy: work.base, count: size, deallocator: .none)
            switch algorithm {
            case .chaCha20Poly1305:
                let box = try! CryptoKit.ChaChaPoly.seal(message, using: cryptoKitKey, nonce: try! CryptoKit.ChaChaPoly.Nonce(data: nonceBytes), authenticating: aadData)
                store(box.ciphertext, box.tag)
            default:
                let box = try! CryptoKit.AES.GCM.seal(message, using: cryptoKitKey, nonce: try! CryptoKit.AES.GCM.Nonce(data: nonceBytes), authenticating: aadData)
                store(box.ciphertext, box.tag)
            }
        case .swiftCrypto:
            let message = Data(bytesNoCopy: work.base, count: size, deallocator: .none)
            switch algorithm {
            case .chaCha20Poly1305:
                let box = try! Crypto.ChaChaPoly.seal(message, using: swiftCryptoKey, nonce: try! Crypto.ChaChaPoly.Nonce(data: nonceBytes), authenticating: aadData)
                store(box.ciphertext, box.tag)
            default:
                let box = try! Crypto.AES.GCM.seal(message, using: swiftCryptoKey, nonce: try! Crypto.AES.GCM.Nonce(data: nonceBytes), authenticating: aadData)
                store(box.ciphertext, box.tag)
            }
        case .security, .commonCrypto:
            preconditionFailure("no AEAD")
        }
        return tag.first
    }

    /// The API rows' sealed ciphertext and tag, back into `work` and `tag`.
    private func store(_ ciphertext: Data, _ sealedTag: Data) {
        ciphertext.withUnsafeBytes { if $0.count > 0 { work.pointer.copyMemory(from: $0) } }
        sealedTag.withUnsafeBytes { tag.pointer.copyMemory(from: $0) }
    }

    /// Restores the ciphertext into `work`, then opens it (in place where the library can; CryptoKit's and
    /// swift-crypto's into new `Data`, copied back). Returns 1 when the tag checked.
    @inline(never)
    public func open(_ implementation: Implementation) -> UInt8 {
        UnsafeMutableRawBufferPointer(rebasing: work.pointer[0..<(size + 16)]).copyMemory(from: UnsafeRawBufferPointer(sealed.pointer))
        switch implementation {
        case .bytes:
            var message = work.mutableSpan(size)
            let tagSpan = UnsafeRawBufferPointer(rebasing: sealed.pointer[size..<(size + 16)])
            do throws(BytesError) {
                if let aesGCM {
                    try aesGCM.open(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), tag: RawSpan(_unsafeBytes: tagSpan))
                } else {
                    try chaCha!.open(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), tag: RawSpan(_unsafeBytes: tagSpan))
                }
                return 1
            } catch {
                return 0
            }
        case .boringSSL:
            var length = 0
            return CCryptoBoringSSL_EVP_AEAD_CTX_open(boring, work.typed, &length, size, nonce.typed, 12, work.typed, size + 16, aad.typed, aadSize) == 1 ? 1 : 0
        case .cryptoKit:
            let opened: Data
            switch algorithm {
            case .chaCha20Poly1305:
                let box = try! CryptoKit.ChaChaPoly.SealedBox(nonce: CryptoKit.ChaChaPoly.Nonce(data: nonceBytes), ciphertext: sealedData, tag: sealedTagData)
                guard let plain = try? CryptoKit.ChaChaPoly.open(box, using: cryptoKitKey, authenticating: aadData) else { return 0 }
                opened = plain
            default:
                let box = try! CryptoKit.AES.GCM.SealedBox(nonce: CryptoKit.AES.GCM.Nonce(data: nonceBytes), ciphertext: sealedData, tag: sealedTagData)
                guard let plain = try? CryptoKit.AES.GCM.open(box, using: cryptoKitKey, authenticating: aadData) else { return 0 }
                opened = plain
            }
            opened.withUnsafeBytes { if $0.count > 0 { work.pointer.copyMemory(from: $0) } }
            return 1
        case .swiftCrypto:
            let opened: Data
            switch algorithm {
            case .chaCha20Poly1305:
                let box = try! Crypto.ChaChaPoly.SealedBox(nonce: Crypto.ChaChaPoly.Nonce(data: nonceBytes), ciphertext: sealedData, tag: sealedTagData)
                guard let plain = try? Crypto.ChaChaPoly.open(box, using: swiftCryptoKey, authenticating: aadData) else { return 0 }
                opened = plain
            default:
                let box = try! Crypto.AES.GCM.SealedBox(nonce: Crypto.AES.GCM.Nonce(data: nonceBytes), ciphertext: sealedData, tag: sealedTagData)
                guard let plain = try? Crypto.AES.GCM.open(box, using: swiftCryptoKey, authenticating: aadData) else { return 0 }
                opened = plain
            }
            opened.withUnsafeBytes { if $0.count > 0 { work.pointer.copyMemory(from: $0) } }
            return 1
        case .security, .commonCrypto:
            preconditionFailure("no AEAD")
        }
    }

    /// Bytes' multi-core seal, in place over `work` (each run seals what the last left: the same work).
    @inline(never)
    public func sealLanes(_ lanes: Int) -> UInt8 {
        var message = work.mutableSpan(size)
        let result = aesGCM.map { $0.seal(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), lanes: lanes) }
            ?? chaCha!.seal(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), lanes: lanes)
        for index in 0..<16 {
            tag.pointer[index] = result[index]
        }
        return tag.first
    }

    /// Bytes' multi-core open of the reference ciphertext, restored into `work` first as for the other rows.
    @inline(never)
    public func openLanes(_ lanes: Int) -> UInt8 {
        UnsafeMutableRawBufferPointer(rebasing: work.pointer[0..<(size + 16)]).copyMemory(from: UnsafeRawBufferPointer(sealed.pointer))
        var message = work.mutableSpan(size)
        let tagSpan = UnsafeRawBufferPointer(rebasing: sealed.pointer[size..<(size + 16)])
        do throws(BytesError) {
            if let aesGCM {
                try aesGCM.open(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), tag: RawSpan(_unsafeBytes: tagSpan), lanes: lanes)
            } else {
                try chaCha!.open(&message, nonce: nonce.span(12), authenticating: aad.span(aadSize), tag: RawSpan(_unsafeBytes: tagSpan), lanes: lanes)
            }
            return 1
        } catch {
            return 0
        }
    }
}

/// scrypt (N, r = 8, p), 32 bytes out: Bytes with its scratch made once (the core row) and allocating it per call.
public final class ScryptContest: @unchecked Sendable {
    public let cost: Int, parallelism: Int, lanes: Int
    let password = Array("pleaseletmein".utf8)
    let salt = Array("SodiumChloride".utf8)
    let passwordBuffer: Buffer, saltBuffer: Buffer
    let passwordData: Data, saltData: Data
    let scratch: Buffer
    public let output = Buffer(count: 32)

    public init(cost: Int, parallelism: Int, lanes: Int = 1) {
        self.cost = cost
        self.parallelism = parallelism
        self.lanes = lanes
        passwordBuffer = Buffer(password)
        saltBuffer = Buffer(salt)
        passwordData = Data(password)
        saltData = Data(salt)
        scratch = Buffer(count: try! BytesCrypto.Scrypt.scratchByteCount(cost: cost, blockSize: 8, parallelism: parallelism, lanes: lanes))
    }

    public var key: [UInt8] { output.bytes(32) }
    public var implementations: [Implementation] { [.bytes, .boringSSL, .swiftCrypto] }

    @inline(never)
    public func run(_ implementation: Implementation) -> UInt8 {
        switch implementation {
        case .bytes:
            var room = scratch.mutableSpan(scratch.count)
            var out = output.mutableSpan(32)
            try! BytesCrypto.Scrypt.deriveKey(
                password: passwordBuffer.span(password.count), salt: saltBuffer.span(salt.count), cost: cost, blockSize: 8, parallelism: parallelism,
                lanes: lanes, scratch: &room, into: &out
            )
        case .boringSSL:
            precondition(CCryptoBoringSSL_EVP_PBE_scrypt(
                passwordBuffer.base.assumingMemoryBound(to: CChar.self), password.count, saltBuffer.typed, salt.count, UInt64(cost), 8,
                UInt64(parallelism), 1 << 31, output.typed, 32
            ) == 1)
        case .swiftCrypto:
            let key = try! KDF.Scrypt.deriveKey(
                from: passwordData, salt: saltData, outputByteCount: 32, rounds: cost, blockSize: 8, parallelism: parallelism, maxMemory: 1 << 31
            )
            key.withUnsafeBytes { output.pointer.copyMemory(from: $0) }
        case .cryptoKit, .security, .commonCrypto:
            preconditionFailure("no scrypt")
        }
        return output.first
    }
}
