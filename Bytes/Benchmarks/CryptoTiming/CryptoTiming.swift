import Bytes
import BytesCommandLine
import BytesCrypto
import BytesTestSupport
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#else
import Glibc
#endif

// Runs one of BytesCrypto's secret-handling operations many times with a chosen secret and prints what the loop
// retired (`count NAME VALUE` lines, from `proc_pid_rusage`): `Tools/ct-check` runs it once per secret and compares.
// Constant-time code retires the same instructions for every secret; a difference per operation is a secret-dependent
// branch or loop. (Decision 3 of Writeups/Codecs-Crypto-Plan-2026-11-28.md.)

@main
struct CryptoTiming {
    // Read without swift-argument-parser, which a package's clients would all depend on, with the traits it asks for.
    static let usage = """
    Runs a BytesCrypto operation with a chosen secret, printing the instructions and cycles it retired.
    usage: CryptoTiming OPERATION --secret SECRET [--iterations N] [--dit]
      OPERATION       \(Operation.allCases.map(\.rawValue).joined(separator: ", "))
      --secret        1, 2, n-1, n-2, low-ones (2^(bits-1) - 1), top (2^(bits-1)), random:SEED, or hex
      --iterations    how many times to run the operation (1000)
      --dit           set PSTATE.DIT (data-independent timing) around the loops, to measure what it costs
    """

    struct UsageError: Error {
        let message: String

        init(_ message: String) { self.message = message }
    }

    enum Operation: String, CaseIterable {
        /// ECDSA signing with a given nonce k (the secret), the key fixed.
        case p256Sign = "p256-sign", p384Sign = "p384-sign"
        /// P-521: signing with a given nonce (the secret), ECDH and a public key with d the secret, the key and peer
        /// fixed; verification of a fixed signature (public: for counting).
        case p521Sign = "p521-sign", p521ECDH = "p521-ecdh", p521PublicKey = "p521-public-key", p521Verify = "p521-verify"
        /// ECDSA signing with RFC 6979's nonce, the key d the secret.
        case p256SignKey = "p256-sign-key", p384SignKey = "p384-sign-key", p521SignKey = "p521-sign-key"
        /// ECDH with the private key d the secret.
        case p256ECDH = "p256-ecdh", p384ECDH = "p384-ecdh"
        /// A private key made from d (the secret): its public key dG.
        case p256PublicKey = "p256-public-key", p384PublicKey = "p384-public-key"
        /// X25519 with the private key the secret (any 32 bytes are one), the peer's key fixed; and a private key made from
        /// the secret, with its public key.
        case x25519, x25519PublicKey = "x25519-public-key"
        /// Ed25519 signing of a fixed message with the private key (a 32-byte seed) the secret.
        case ed25519Sign = "ed25519-sign", ed25519PublicKey = "ed25519-public-key"
        /// ML-KEM-768: a key made from the secret as σ, what its noise comes from (ρ, which is public, fixed); encapsulating the
        /// secret as the message; decapsulating with the key of the first; and with a fixed key a ciphertext whose first 32
        /// bytes the secret is XORed into (0…0 leaves it valid).
        case mlkemGenerate = "mlkem768-generate", mlkemEncapsulate = "mlkem768-encapsulate"
        case mlkemDecapsulate = "mlkem768-decapsulate", mlkemDecapsulateCiphertext = "mlkem768-decapsulate-ciphertext"
        /// The positive control: ECDSA verification of a digest (the "secret"), which is variable-time by design (it
        /// handles public values): `Tools/ct-check` must report it as differing.
        case p256VerifyControl = "p256-verify-control"
        /// RSA's public operation s^e mod n (e = 65537) on a fixed modulus, s from the secret's seed (public data:
        /// for counting, not a constant-time check).
        case rsa2048Public = "rsa2048-public", rsa4096Public = "rsa4096-public"
        /// Making an RSA-2048 key from its modulus and exponent.
        case rsa2048Key = "rsa2048-key"
        /// RSA PKCS #1 v1.5 signing (CRT, constant time) of a SHA-256 digest (the secret's first 32 bytes), with one of two
        /// fixed keys (the secret's last bit chooses): the counts must not depend on the key either.
        case rsa2048Sign = "rsa2048-sign", rsa4096Sign = "rsa4096-sign"
        /// RSA decryption with one of the same keys (chosen as for signing) of a ciphertext whose block the secret is: never OAEP's, and refused,
        /// whether its first byte is 0 (1, 2: what Manger's attack asks for) or not; for PKCS #1 v1.5, one that's padded right where the secret's
        /// first byte is 0.
        case rsa2048DecryptOAEP = "rsa2048-decrypt-oaep", rsa4096DecryptOAEP = "rsa4096-decrypt-oaep", rsa2048DecryptPKCS1 = "rsa2048-decrypt-pkcs1"
        /// RSA encryption (OAEP) of the secret's last 32 bytes, the public key fixed.
        case rsa2048Encrypt = "rsa2048-encrypt"
        /// Hashing 1 MB (public data: for counting, not a constant-time check).
        case sha1Megabyte = "sha1-1mb", sha256Megabyte = "sha256-1mb", sha512Megabyte = "sha512-1mb", md5Megabyte = "md5-1mb"
        case sha3Megabyte = "sha3-256-1mb", shake128Megabyte = "shake128-1mb"
        /// One hash of 64 bytes.
        case sha1Short = "sha1-64", sha256Short = "sha256-64", sha512Short = "sha512-64", md5Short = "md5-64", sha3Short = "sha3-256-64"
        /// Keccak-f[1600] on one state, on two at once, and on one in plain Swift.
        case keccak, keccakPair = "keccak-pair", keccakPortable = "keccak-portable"
        /// SHA-3 and SHAKE of a 32-byte secret, and the two-stream SHAKE of the secret and another message: ML-KEM's use.
        case sha3Key = "sha3-key"
        /// AES-128-GCM and ChaCha20-Poly1305 sealing a 0- or 64-byte message with 13 bytes of AAD (TLS's record), the key
        /// and nonce fixed: for counting only. The secret is just the message's fill byte (none for the empty one), so
        /// `Tools/ct-check` over these checks nothing about the key.
        case gcmSeal0 = "gcm-seal-0", gcmSeal64 = "gcm-seal-64", chachaSeal0 = "chacha-seal-0", chachaSeal64 = "chacha-seal-64"
        /// The same at 1,350 bytes (a TLS record of an Ethernet frame's payload).
        case gcmSeal1350 = "gcm-seal-1350", chachaSeal1350 = "chacha-seal-1350"
        /// AES-128-GCM opening a 64-byte message: the ciphertext restored before each open (64 bytes copied, the same
        /// in every comparison).
        case gcmOpen64 = "gcm-open-64"
        /// AES-GCM sealing or opening 16 KiB or 1 MiB with 13 bytes of AAD, the key (AES-128, -192, or -256) and nonce
        /// fixed: for counting the batch loops. Opening copies the ciphertext back before each open (a `memcpy`, the
        /// same in every comparison); the secret is the message's fill byte.
        case gcmSeal16K = "gcm-seal-16kb", gcmSeal1M = "gcm-seal-1mb", gcmOpen16K = "gcm-open-16kb", gcmOpen1M = "gcm-open-1mb"
        case gcm192Seal1M = "gcm192-seal-1mb", gcm192Open1M = "gcm192-open-1mb"
        case gcm256Seal1M = "gcm256-seal-1mb", gcm256Open1M = "gcm256-open-1mb"
        /// AES-128-GCM opening 1,350 bytes (ten groups and a tail) the same way: `gcm-seal-1350`'s twin without the key
        /// schedule `gcm-open-key` carries.
        case gcmOpen1350 = "gcm-open-1350"
        /// AES-128-GCM and ChaCha20-Poly1305 with the secret as the key and nonce: AES-128's 16-byte key then the
        /// 12-byte nonce (28 bytes), ChaCha20's 32-byte key then the nonce (44). Each iteration makes the cipher from
        /// the key (the key schedule, GCM's powers of H) and seals or opens 1,350 bytes with 13 bytes of AAD, from the
        /// same plaintext or ciphertext (1,350 bytes copied in first, the same for every secret). Opening checks a tag
        /// sealed under the secret before the loop.
        case gcmSealKey = "gcm-seal-key", gcmOpenKey = "gcm-open-key", chachaSealKey = "chacha-seal-key", chachaOpenKey = "chacha-open-key"
        /// The same with AES-192 (24 + 12 bytes of secret) and AES-256 (32 + 12): the shared 192/256-bit seal and open
        /// bodies.
        case gcm192SealKey = "gcm192-seal-key", gcm192OpenKey = "gcm192-open-key"
        case gcm256SealKey = "gcm256-seal-key", gcm256OpenKey = "gcm256-open-key"
        /// AES-256-GCM and ChaCha20-Poly1305 keyed the same way, over 0, 16, 64, and 200 bytes: the short messages' paths.
        case gcmShortKey = "gcm-short-key", chachaShortKey = "chacha-short-key"
        /// QUIC's header protection, AES-256's and ChaCha20's, keyed with the secret (32 bytes): the key set up, then a mask.
        case quicMaskAESKey = "quic-mask-aes-key", quicMaskChaChaKey = "quic-mask-chacha-key"
        /// AES-128-CTR over 1 KiB (GCM's 32-bit big-endian counter layout).
        case ctr1K = "ctr-1kb"
        /// AES-256-CBC decrypting 16 KiB of fixed ciphertext with the secret as the key (`cbc-decrypt-key`), or with a
        /// fixed key and the ciphertext the secret repeated (`cbc-decrypt-data`).
        case cbcDecryptKey = "cbc-decrypt-key", cbcDecryptData = "cbc-decrypt-data"
        /// A CBC decryptor made from the secret as an AES-256 key: the key schedule and the inverse cipher's keys.
        case cbcDecryptorKey = "cbc-decryptor-key"
        /// A PBKDF2-HMAC-SHA256 (or -SHA1) chain from the secret as the password (32 bytes), 1,000 iterations, then read.
        case pbkdf2Chain = "pbkdf2-chain", pbkdf2ChainSHA1 = "pbkdf2-chain-sha1"
        /// Poly1305 keyed with the secret (32 bytes: r, then s) over 1,350 bytes with 13 of AAD, then the tag.
        case poly1305Key = "poly1305-key"
        /// HMAC-SHA256 keyed with the secret (32 bytes) over 64 bytes; HKDF-SHA256's extract from the secret as the input
        /// keying material, then 42 bytes expanded.
        case hmacKey = "hmac-key", hkdfKey = "hkdf-key"
        /// scrypt (N = 64, r = 2, p = 1, 32 bytes) of the secret as the password (32 bytes), into scratch memory
        /// allocated once.
        case scryptKey = "scrypt-key"
        /// Keyed BLAKE2s and BLAKE2sp (the secret, 32 bytes, as the key) over 1,350 bytes.
        case blake2sKey = "blake2s-key", blake2spKey = "blake2sp-key"
        /// AES-256's key schedule from the secret (32 bytes); AES-256-CTR keyed with it over 1 KiB.
        case aesKey = "aes-key", ctrKey = "ctr-key"
        /// TLS 1.3's key schedule from the secret as the (EC)DHE shared secret (32 bytes) to both directions'
        /// application keys (ChaCha20-Poly1305 with SHA-256, and AES-256-GCM with SHA-384).
        case tlsKeySchedule = "tls-key-schedule", tlsKeySchedule384 = "tls-key-schedule-384"
        /// `constantTimeEquals` of the secret (16 bytes, a tag) against 16 zero bytes: the secret 0…0 is equal, `1` differs
        /// in the last byte, `top` in the first.
        case tagCompare = "tag-compare"

        /// The operations that only count (hashing, ciphers): their secret is a seed for data, not a key.
        var isCounting: Bool {
            switch self {
            case .sha1Megabyte, .sha256Megabyte, .sha512Megabyte, .md5Megabyte, .sha3Megabyte, .shake128Megabyte, .sha1Short, .sha256Short,
                 .sha512Short, .md5Short, .sha3Short, .keccak, .keccakPair, .keccakPortable, .gcmSeal0, .gcmSeal64, .chachaSeal0, .chachaSeal64,
                 .gcmSeal1350, .chachaSeal1350, .gcmOpen64, .ctr1K, .gcmSeal16K, .gcmSeal1M, .gcmOpen16K, .gcmOpen1M,
                 .gcm192Seal1M, .gcm192Open1M, .gcm256Seal1M, .gcm256Open1M, .gcmOpen1350: true
            default: false
            }
        }

        /// The AEAD rows' message length.
        var messageByteCount: Int {
            switch self {
            case .gcmSeal64, .chachaSeal64, .gcmOpen64: 64
            case .gcmSeal1350, .chachaSeal1350, .gcmOpen1350: 1350
            case .gcmSeal16K, .gcmOpen16K: 16384
            case .gcmSeal1M, .gcmOpen1M, .gcm192Seal1M, .gcm192Open1M, .gcm256Seal1M, .gcm256Open1M: 1 << 20
            default: 0
            }
        }

        var is384: Bool { rawValue.hasPrefix("p384") }
        var is521: Bool { rawValue.hasPrefix("p521") }
        /// The RSA modulus' size in bytes, 0 for the curves.
        var rsaBytes: Int { rawValue.hasPrefix("rsa2048") ? 256 : rawValue.hasPrefix("rsa4096") ? 512 : 0 }

        /// The AEAD rows whose secret is the key and nonce, and the other symmetric rows whose secret is a key: not a
        /// curve's scalar, so not below an order.
        var isAEADKey: Bool {
            switch self {
            case .gcmSealKey, .gcmOpenKey, .gcm192SealKey, .gcm192OpenKey, .gcm256SealKey, .gcm256OpenKey, .chachaSealKey,
                 .chachaOpenKey, .gcmShortKey, .chachaShortKey, .quicMaskAESKey, .quicMaskChaChaKey, .poly1305Key, .hmacKey, .hkdfKey, .scryptKey, .blake2sKey, .blake2spKey, .aesKey, .ctrKey,
                 .tlsKeySchedule, .tlsKeySchedule384, .tagCompare, .x25519, .x25519PublicKey, .ed25519Sign, .ed25519PublicKey, .sha3Key,
                 .mlkemGenerate, .mlkemEncapsulate,
                 .mlkemDecapsulate, .mlkemDecapsulateCiphertext: true
            default: false
            }
        }

        /// The keyed AEAD rows' key length: AES-128, -192, or -256, or ChaCha20's.
        var aeadKeyByteCount: Int {
            switch self {
            case .gcmSealKey, .gcmOpenKey: 16
            case .gcm192SealKey, .gcm192OpenKey: 24
            default: 32
            }
        }

        /// The secret's size in bytes.
        var secretByteCount: Int {
            switch self {
            case .gcmSealKey, .gcmOpenKey, .gcm192SealKey, .gcm192OpenKey, .gcm256SealKey, .gcm256OpenKey, .chachaSealKey,
                 .chachaOpenKey, .gcmShortKey, .chachaShortKey: aeadKeyByteCount + 12
            case .tagCompare: 16
            default: rsaBytes > 0 ? rsaBytes : is384 ? 48 : is521 ? 66 : 32
            }
        }
    }

    let operation: Operation
    let secret: String
    var iterations = 1000
    var dit = false

    static func main() throws {
        do {
            try CryptoTiming(CommandLine.arguments.dropFirst())?.run()
        } catch let error as UsageError {
            // Unsafe: `write` reads the bytes. Safe: it's told how many there are.
            _ = Array("Error: \(error.message)\n\(usage)\n".utf8).withUnsafeBytes { unsafe write(STDERR_FILENO, $0.baseAddress, $0.count) }
            exit(64)
        }
    }

    /// `nil` when asked for help, which it prints.
    init?(_ arguments: ArraySlice<String>) throws {
        var reader = CommandLineReader(
            Array(arguments), [.init("secret", nil, .required), .init("iterations", nil, .required), .init("dit"), .init("no-dit"), .init("help", "h")]
        )
        var operation: Operation?, secret: String?
        while let item = reader.next() {
            switch item {
            case let .operand(name):
                guard operation == nil, let known = Operation(rawValue: name) else { throw UsageError("'\(name)' isn't an operation, or is a second one") }
                operation = known
            case let .option(option, value):
                switch option.name {
                case "secret": secret = value
                case "iterations":
                    guard let count = value.flatMap(Int.init), count >= 0 else { throw UsageError("--iterations takes a number") }
                    iterations = count
                case "help":
                    print(Self.usage)
                    return nil
                default: dit = option.name == "dit"
                }
            case let .unreadable(message): throw UsageError(message)
            }
        }
        guard let operation, let secret else { throw UsageError("an operation and --secret are needed") }
        self.operation = operation
        self.secret = secret
    }

    /// The group orders, big-endian.
    static let p256Order = "FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551"
    static let p384Order = "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC7634D81F4372DDF581A0DB248B0A77AECEC196ACCC52973"
    static let p521Order = "01FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFA51868783BF2F966B7FCC0148F709A5D03BB5C9B8899C47AEBB6FB71E91386409"

    func run() throws {
        let count = operation.secretByteCount
        if operation.rsaBytes > 0 || operation.isCounting || operation.isAEADKey, secret == "n-1" || secret == "n-2" {
            throw UsageError("n-1 and n-2 are the curves' secrets; the RSA, hash, and AEAD operations take 1, 2, low-ones, top, random:SEED, or hex")
        }
        let value = operation.rsaBytes > 0 || operation.isAEADKey
            ? try Self.secretBytes(secret, count: count, order: "")
            : try Self.secretBytes(secret, count: count, order: operation.is384 ? Self.p384Order : operation.is521 ? Self.p521Order : Self.p256Order, below521: operation.is521)
        // A fixed key (RFC 6979's examples' d), digest, and peer for the parts that aren't the secret.
        let fixed256 = try P256.PrivateKey(rawRepresentation: Self.hex("C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721").span.bytes)
        let fixed384 = try P384.PrivateKey(rawRepresentation: Self.hex(
            "6B9D3DAD2E1B8C1C05B19875B6659F4DE23C3B667BF297BA9AA47740787137D896D5724E4C70A825F872C9EA60D2EDF5"
        ).span.bytes)
        let digest = [UInt8](repeating: 0xA5, count: count)
        var sink: UInt8 = 0
        let operation = operation
        #if HardwareCrypto && arch(arm64) && !Portable && canImport(Darwin)
        let previous: UInt64? = dit ? DataIndependentTiming.setRegister() : nil
        defer {
            if let previous { DataIndependentTiming.restoreRegister(previous) }
        }
        if dit { precondition(DataIndependentTiming.isSet, "PSTATE.DIT didn't set") }
        #else
        if dit { throw UsageError("--dit needs the HardwareCrypto trait on ARM64, on Darwin") }
        #endif
        // A warm-up pass first, unmeasured: page faults and first-use costs land there, not in the counts.
        for (index, iterations) in [max(iterations / 10, 1), iterations].enumerated() {
            let start = Self.retired()
            try Self.run(operation, iterations, value: value, fixed256: fixed256, fixed384: fixed384, digest: digest, sink: &sink)
            let end = Self.retired()
            guard index == 1 else { continue }
            print("count\tinstructions\t\(end.instructions &- start.instructions)")
            print("count\tcycles\t\(end.cycles &- start.cycles)")
        }
        print("sink\t\(sink)")
    }

    static func run(
        _ operation: Operation, _ iterations: Int, value: [UInt8], fixed256: P256.PrivateKey, fixed384: P384.PrivateKey,
        digest: [UInt8], sink: inout UInt8
    ) throws {
        switch operation {
        case .p256Sign:
            for _ in 0..<iterations {
                // `rawBytes`: the array `rawRepresentation` allocates would count malloc's instructions as signing's.
                sink ^= try fixed256.signature(digest: digest.span.bytes, nonce: value.span.bytes).rawBytes[0]
            }
        case .p384Sign:
            for _ in 0..<iterations {
                sink ^= try fixed384.signature(digest: digest.span.bytes, nonce: value.span.bytes).rawBytes[0]
            }
        case .p256SignKey:
            let key = try P256.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.signature(digest: digest.span.bytes, hashedWith: SHA256.self).rawBytes[0]
            }
        case .p384SignKey:
            let key = try P384.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.signature(digest: digest.span.bytes, hashedWith: SHA384.self).rawBytes[0]
            }
        case .p256ECDH:
            let key = try P256.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.sharedSecret(with: fixed256.publicKey)[0]
            }
        case .p384ECDH:
            let key = try P384.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.sharedSecret(with: fixed384.publicKey)[0]
            }
        case .rsa2048Sign, .rsa4096Sign:
            try runRSASign(operation, iterations, value: value, sink: &sink)
        case .rsa2048DecryptOAEP, .rsa4096DecryptOAEP, .rsa2048DecryptPKCS1, .rsa2048Encrypt:
            try runRSAEncryption(operation, iterations, value: value, sink: &sink)
        case .p521Sign, .p521SignKey, .p521ECDH, .p521PublicKey, .p521Verify:
            try runP521(operation, iterations, value: value, digest: digest, sink: &sink)
        case .x25519:
            let key = try X25519.PrivateKey(rawRepresentation: value.span.bytes)
            let peer = try X25519.PrivateKey(rawRepresentation: digest.span.bytes).publicKey
            for _ in 0..<iterations {
                sink ^= try key.sharedSecret(with: peer)[0]
            }
        case .ed25519Sign:
            let key = try Ed25519.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.signature(for: digest.span.bytes)[0]
            }
        case .ed25519PublicKey:
            for _ in 0..<iterations {
                sink ^= try Ed25519.PrivateKey(rawRepresentation: value.span.bytes).publicKey.rawBytes[0]
            }
        case .x25519PublicKey:
            for _ in 0..<iterations {
                sink ^= try X25519.PrivateKey(rawRepresentation: value.span.bytes).publicKey.rawBytes[0]
            }
        case .mlkemGenerate, .mlkemEncapsulate, .mlkemDecapsulate, .mlkemDecapsulateCiphertext:
            let words = value.withUnsafeBytes { $0.loadUnaligned(as: SIMD4<UInt64>.self) }
            let fixed = SIMD4<UInt64>(repeating: 0x0123_4567_89AB_CDEF)
            let key = MLKEM768.PrivateKey(matrixSeed: fixed, noiseSeed: operation == .mlkemDecapsulate ? words : fixed, rejection: fixed)
            let publicKey = key.publicKey
            var ciphertext = publicKey.encapsulate(message: fixed).ciphertext
            for index in 0..<32 where operation == .mlkemDecapsulateCiphertext {
                ciphertext[index] ^= value[index]
            }
            for _ in 0..<iterations {
                switch operation {
                case .mlkemGenerate:
                    sink ^= MLKEM768.PrivateKey(matrixSeed: fixed, noiseSeed: words, rejection: fixed).publicKey.rawBytes[0]
                case .mlkemEncapsulate:
                    let result = publicKey.encapsulate(message: words)
                    sink ^= result.ciphertext[0] ^ result.sharedSecret[0]
                default:
                    sink ^= try key.decapsulate(ciphertext.span.bytes)[0]
                }
            }
        case .p256PublicKey:
            for _ in 0..<iterations {
                sink ^= try P256.PrivateKey(rawRepresentation: value.span.bytes).publicKey.x963Bytes[1]
            }
        case .p384PublicKey:
            for _ in 0..<iterations {
                sink ^= try P384.PrivateKey(rawRepresentation: value.span.bytes).publicKey.x963Bytes[1]
            }
        case .p256VerifyControl:
            let nonce = [UInt8](repeating: 0x5A, count: 32)
            let signature = try fixed256.signature(digest: digest.span.bytes, nonce: nonce.span.bytes)
            for _ in 0..<iterations {
                sink ^= fixed256.publicKey.isValidSignature(signature, digest: value.span.bytes) ? 1 : 0
            }
        case .rsa2048Public, .rsa4096Public:
            let modulus = rsaModulus(byteCount: operation.rsaBytes)
            let key = try RSA.PublicKey(modulus: modulus.span.bytes, publicExponent: [UInt8]([1, 0, 1]).span.bytes)
            for _ in 0..<iterations {
                sink ^= key.publicOperation(value.span.bytes)?[0] ?? 0
            }
        case .rsa2048Key:
            let modulus = rsaModulus(byteCount: 256), exponent: [UInt8] = [1, 0, 1]
            for _ in 0..<iterations {
                sink ^= try UInt8(truncatingIfNeeded: RSA.PublicKey(modulus: modulus.span.bytes, publicExponent: exponent.span.bytes).modulusBitCount)
            }
        case .gcmSeal0, .gcmSeal64, .chachaSeal0, .chachaSeal64, .gcmSeal1350, .chachaSeal1350:
            let isGCM = operation == .gcmSeal0 || operation == .gcmSeal64 || operation == .gcmSeal1350
            let key = [UInt8](repeating: 0x42, count: isGCM ? 16 : 32)
            let nonce = [UInt8](repeating: 7, count: 12), aad = [UInt8](repeating: 3, count: 13)
            var message = [UInt8](repeating: fillByte(value), count: operation.messageByteCount)
            if isGCM {
                let gcm = AESGCM(key: key.span.bytes)
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    sink ^= gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)[0]
                }
            } else {
                let chacha = ChaCha20Poly1305(key: key.span.bytes)
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    sink ^= chacha.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)[0]
                }
            }
        case .gcmOpen64:
            let gcm = AESGCM(key: [UInt8](repeating: 0x42, count: 16).span.bytes)
            let nonce = [UInt8](repeating: 7, count: 12), aad = [UInt8](repeating: 3, count: 13)
            var ciphertext = [UInt8](repeating: fillByte(value), count: 64)
            let tag: InlineArray<16, UInt8>
            do {
                var raw = ciphertext.mutableBytes
                tag = gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
            }
            var message = ciphertext
            for _ in 0..<iterations {
                for index in 0..<64 {
                    message[index] = ciphertext[index]
                }
                var raw = message.mutableBytes
                try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                sink ^= message[0]
            }
        case .gcmSeal16K, .gcmSeal1M, .gcmOpen16K, .gcmOpen1M, .gcm192Seal1M, .gcm192Open1M, .gcm256Seal1M, .gcm256Open1M,
             .gcmOpen1350:
            let keyCount = operation.rawValue.hasPrefix("gcm256") ? 32 : operation.rawValue.hasPrefix("gcm192") ? 24 : 16
            let gcm = AESGCM(key: [UInt8](repeating: 0x42, count: keyCount).span.bytes)
            let nonce = [UInt8](repeating: 7, count: 12), aad = [UInt8](repeating: 3, count: 13)
            var message = [UInt8](repeating: fillByte(value), count: operation.messageByteCount)
            if operation.rawValue.contains("seal") {
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    sink ^= gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)[0]
                }
            } else {
                var ciphertext = message
                let tag: InlineArray<16, UInt8>
                do {
                    var raw = ciphertext.mutableBytes
                    tag = gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
                }
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    raw.copyBytes(from: ciphertext.span.bytes, toByteOffset: 0)
                    try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                    sink ^= message[0]
                }
            }
        case .gcmSealKey, .gcmOpenKey, .gcm192SealKey, .gcm192OpenKey, .gcm256SealKey, .gcm256OpenKey, .chachaSealKey, .chachaOpenKey:
            let isGCM = operation != .chachaSealKey && operation != .chachaOpenKey
            let keyCount = operation.aeadKeyByteCount
            let key = value.span.bytes.extracting(0..<keyCount), nonce = value.span.bytes.extracting(keyCount..<(keyCount + 12))
            let aad = [UInt8](repeating: 3, count: 13)
            let plaintext = (0..<1350).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }
            var message = plaintext
            if operation.rawValue.hasSuffix("seal-key") {
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    raw.copyBytes(from: plaintext.span.bytes, toByteOffset: 0)
                    sink ^= isGCM
                        ? AESGCM(key: key).seal(&raw, nonce: nonce, authenticating: aad.span.bytes)[0]
                        : ChaCha20Poly1305(key: key).seal(&raw, nonce: nonce, authenticating: aad.span.bytes)[0]
                }
            } else {
                // The ciphertext and tag under the secret's key and nonce, made once.
                var ciphertext = plaintext
                let tag: InlineArray<16, UInt8>
                do {
                    var raw = ciphertext.mutableBytes
                    tag = isGCM
                        ? AESGCM(key: key).seal(&raw, nonce: nonce, authenticating: aad.span.bytes)
                        : ChaCha20Poly1305(key: key).seal(&raw, nonce: nonce, authenticating: aad.span.bytes)
                }
                for _ in 0..<iterations {
                    var raw = message.mutableBytes
                    raw.copyBytes(from: ciphertext.span.bytes, toByteOffset: 0)
                    if isGCM {
                        try AESGCM(key: key).open(&raw, nonce: nonce, authenticating: aad.span.bytes, tag: tag.span.bytes)
                    } else {
                        try ChaCha20Poly1305(key: key).open(&raw, nonce: nonce, authenticating: aad.span.bytes, tag: tag.span.bytes)
                    }
                    sink ^= message[0]
                }
            }
        case .cbcDecryptKey, .cbcDecryptData:
            let key = operation == .cbcDecryptKey ? value : [UInt8](repeating: 0x42, count: 32)
            let ciphertext = operation == .cbcDecryptData
                ? (0..<(16 << 10)).map { value[$0 % value.count] }
                : (0..<(16 << 10)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            let iv = [UInt8](repeating: 7, count: 16)
            let decryptor = AES.CBCDecryptor(key: key.span.bytes, iv: iv.span.bytes)
            var plaintext = [UInt8](repeating: 0, count: ciphertext.count)
            for _ in 0..<iterations {
                var chain = decryptor
                var raw = plaintext.mutableBytes
                chain.decrypt(ciphertext.span.bytes, into: &raw)
                sink ^= plaintext[0]
            }
        case .cbcDecryptorKey:
            let iv = [UInt8](repeating: 7, count: 16)
            for _ in 0..<iterations {
                sink ^= AES.CBCDecryptor(key: value.span.bytes, iv: iv.span.bytes).iv[0]
            }
        case .pbkdf2Chain:
            let salt = [UInt8](repeating: 0x53, count: 16)
            var key = InlineArray<32, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                var chain = PBKDF2.Chain<SHA256>(password: value.span.bytes, salt: salt.span.bytes)
                chain.iterate(999)
                var raw = key.mutableBytes
                chain.value(into: &raw)
                sink ^= key[0]
            }
        case .pbkdf2ChainSHA1:
            let salt = [UInt8](repeating: 0x53, count: 16)
            var key = InlineArray<20, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                var chain = PBKDF2.Chain<SHA1>(password: value.span.bytes, salt: salt.span.bytes)
                chain.iterate(999)
                var raw = key.mutableBytes
                chain.value(into: &raw)
                sink ^= key[0]
            }
        case .poly1305Key:
            // r and s as little-endian words.
            let words = (0..<4).map { word in (0..<8).reduce(UInt64(0)) { $0 | UInt64(value[word &* 8 &+ $1]) << (8 &* $1) } }
            let message = (0..<1350).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }, aad = [UInt8](repeating: 3, count: 13)
            for _ in 0..<iterations {
                var mac = Poly1305(words[0], words[1], words[2], words[3])
                mac.authenticate(aad: aad.span.bytes, ciphertext: message.span.bytes)
                sink ^= mac.tag()[0]
            }
        case .hmacKey:
            let message = [UInt8](repeating: 0x6D, count: 64)
            var mac = InlineArray<32, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                var raw = mac.mutableBytes
                HMAC<SHA256>.authenticationCode(for: message.span.bytes, key: value.span.bytes, into: &raw)
                sink ^= mac[0]
            }
        case .hkdfKey:
            let salt = [UInt8](repeating: 0x53, count: 32), info = [UInt8](repeating: 0x69, count: 10)
            var key = InlineArray<42, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                var raw = key.mutableBytes
                HKDF<SHA256>.Expander(salt: salt.span.bytes, inputKeyMaterial: value.span.bytes).expand(info: info.span.bytes, into: &raw)
                sink ^= key[0]
            }
        case .scryptKey:
            let salt = [UInt8](repeating: 0x53, count: 16)
            var scratch = try [UInt8](repeating: 0, count: Scrypt.scratchByteCount(cost: 64, blockSize: 2, parallelism: 1))
            var key = InlineArray<32, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                var scratchRaw = scratch.mutableBytes
                var raw = key.mutableBytes
                try Scrypt.deriveKey(password: value.span.bytes, salt: salt.span.bytes, cost: 64, blockSize: 2, parallelism: 1,
                                     scratch: &scratchRaw, into: &raw)
                sink ^= key[0]
            }
        case .blake2sKey, .blake2spKey:
            let message = (0..<1350).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }
            for _ in 0..<iterations {
                if operation == .blake2sKey {
                    var hash = BLAKE2s(key: value.span.bytes)
                    hash.update(message.span.bytes)
                    sink ^= hash.finalize()[0]
                } else {
                    var hash = BLAKE2sp(key: value.span.bytes)
                    hash.update(message.span.bytes)
                    sink ^= hash.finalize()[0]
                }
            }
        case .gcmShortKey, .chachaShortKey:
            let keyCount = operation.aeadKeyByteCount
            let key = value.span.bytes.extracting(0..<keyCount), nonce = value.span.bytes.extracting(keyCount..<(keyCount + 12))
            for _ in 0..<iterations {
                if operation == .gcmShortKey {
                    sink ^= try Self.sealAndOpenShort(AESGCM(key: key), nonce: nonce)
                } else {
                    sink ^= try Self.sealAndOpenShort(ChaCha20Poly1305(key: key), nonce: nonce)
                }
            }
        case .quicMaskAESKey, .quicMaskChaChaKey:
            let sample = [UInt8](repeating: 7, count: 16)
            let suite: TLSCipherSuite = operation == .quicMaskAESKey ? .aes256GCMSHA384 : .chaCha20Poly1305SHA256
            for _ in 0..<iterations {
                var protection = QUICHeaderProtection(key: value.span.bytes, suite: suite)
                sink ^= UInt8(truncatingIfNeeded: protection.mask(sample: sample.span.bytes))
            }
        case .aesKey:
            for _ in 0..<iterations {
                sink ^= AES(key: value.span.bytes).encrypt(SIMD16(repeating: 0))[0]
            }
        case .ctrKey:
            let iv = [UInt8](repeating: 7, count: 12) + [0, 0, 0, 1]
            let plaintext = (0..<1024).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) }
            var message = plaintext
            for _ in 0..<iterations {
                var counter = AES.Counter(bigEndian32BitCounterIn: iv.span.bytes)
                var raw = message.mutableBytes
                raw.copyBytes(from: plaintext.span.bytes, toByteOffset: 0)
                AES(key: value.span.bytes).counterMode(&raw, counter: &counter)
                sink ^= message[0]
            }
        case .tlsKeySchedule, .tlsKeySchedule384:
            let suite: TLSCipherSuite = operation == .tlsKeySchedule ? .chaCha20Poly1305SHA256 : .aes256GCMSHA384
            for _ in 0..<iterations {
                let keys = TLSKeySchedule.applicationKeys(sharedSecret: value.span.bytes, suite: suite)
                sink ^= keys.client.key[0] ^ keys.server.iv[0]
            }
        case .tagCompare:
            let expected = [UInt8](repeating: 0, count: 16)
            for _ in 0..<iterations {
                sink ^= Self.compareTag(value.span.bytes, expected.span.bytes)
            }
        case .ctr1K:
            let aes = AES(key: [UInt8](repeating: 0x42, count: 16).span.bytes)
            let iv = [UInt8](repeating: 7, count: 12) + [0, 0, 0, 1]
            var message = [UInt8](repeating: fillByte(value), count: 1024)
            for _ in 0..<iterations {
                var counter = AES.Counter(bigEndian32BitCounterIn: iv.span.bytes)
                var raw = message.mutableBytes
                aes.counterMode(&raw, counter: &counter)
                sink ^= message[0]
            }
        case .keccak:
            var state = Keccak.State(repeating: UInt64(value[0]))
            for _ in 0..<iterations {
                Keccak.permute(&state)
            }
            sink ^= UInt8(truncatingIfNeeded: state[0])
        case .keccakPair:
            var state = Keccak.PairState(repeating: SIMD2(UInt64(value[0]), 1))
            for _ in 0..<iterations {
                Keccak.permute(&state)
            }
            sink ^= UInt8(truncatingIfNeeded: state[0][0] ^ state[0][1])
        case .keccakPortable:
            var state = Keccak.State(repeating: UInt64(value[0]))
            for _ in 0..<iterations {
                Keccak.absorbPortably(RawSpan(), rate: 0, into: &state)
            }
            sink ^= UInt8(truncatingIfNeeded: state[0])
        case .sha3Key:
            var output = InlineArray<200, UInt8>(repeating: 0)
            for _ in 0..<iterations {
                sink ^= SHA3_256.hash(value.span.bytes)[0] ^ SHA3_512.hash(value.span.bytes)[0]
                var raw = output.mutableBytes
                SHAKE256.hash(value.span.bytes, into: &raw)
                sink ^= output[0]
            }
        case .sha1Short, .sha256Short, .sha512Short, .md5Short, .sha3Short:
            let message = [UInt8](repeating: fillByte(value), count: 64)
            for _ in 0..<iterations {
                switch operation {
                case .sha1Short: sink ^= SHA1.hash(message.span.bytes)[0]
                case .sha256Short: sink ^= SHA256.hash(message.span.bytes)[0]
                case .md5Short: sink ^= MD5.hash(message.span.bytes)[0]
                case .sha3Short: sink ^= SHA3_256.hash(message.span.bytes)[0]
                default: sink ^= SHA512.hash(message.span.bytes)[0]
                }
            }
        case .sha1Megabyte, .sha256Megabyte, .sha512Megabyte, .md5Megabyte, .sha3Megabyte, .shake128Megabyte:
            let message = [UInt8](repeating: fillByte(value), count: 1 << 20)
            for _ in 0..<iterations {
                switch operation {
                case .sha1Megabyte: sink ^= SHA1.hash(message.span.bytes)[0]
                case .sha256Megabyte: sink ^= SHA256.hash(message.span.bytes)[0]
                case .md5Megabyte: sink ^= MD5.hash(message.span.bytes)[0]
                case .sha3Megabyte: sink ^= SHA3_256.hash(message.span.bytes)[0]
                case .shake128Megabyte:
                    var shake = SHAKE128()
                    shake.update(message.span.bytes)
                    var digest = InlineArray<32, UInt8>(repeating: 0)
                    var span = digest.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    shake.squeeze(into: &raw)
                    sink ^= digest[0]
                default:
                    var hash = SHA512()
                    hash.update(message.span.bytes)
                    var digest = InlineArray<64, UInt8>(repeating: 0)
                    var raw = digest.mutableBytes
                    hash.finalize(into: &raw)
                    sink ^= digest[0]
                }
            }
        }
    }

    /// The counting rows' fill byte: the secret's first byte XORed with 0xA5, never zero for the named secrets (their
    /// first bytes are below 0x80, or 0x80). The rows' setup is counted with their loop, and libSystem's memset fills
    /// zeros by `dc zva`, 64 bytes an instruction against 32 for any other byte: with the secret's byte itself, `1` and
    /// `2` (a zero fill) counted ~16 K fewer instructions a run at 1 MiB than `top` or `random:N`, which ct-check read
    /// as the secret's (2026-12-21).
    static func fillByte(_ value: [UInt8]) -> UInt8 {
        value[0] ^ 0xA5
    }

    /// Seals and opens 0, 16, 64, and 200 bytes with 13 of AAD.
    static func sealAndOpenShort(_ aead: some AEAD, nonce: RawSpan) throws -> UInt8 {
        let aad = InlineArray<13, UInt8>(repeating: 3)
        var sum = UInt8(0)
        for count in [0, 16, 64, 200] {
            var message = InlineArray<200, UInt8>(repeating: 5)
            var raw = message.mutableBytes
            var used = raw._mutatingExtracting(0..<count)
            let tag = aead.seal(&used, nonce: nonce, authenticating: aad.span.bytes)
            try aead.open(&used, nonce: nonce, authenticating: aad.span.bytes, tag: tag.span.bytes)
            sum ^= tag[0] ^ message[0]
        }
        return sum
    }

    /// `constantTimeEquals` (inlinable) compiled here once, out of line, so the loop can't hoist a comparison of the
    /// same bytes out of it; its result as a byte (`cset`), because the loop's `sink ^= equal ? 1 : 0` on a `Bool` became
    /// a branch on the result (`tbnz`: one instruction more for the equal secret).
    @inline(never)
    static func compareTag(_ a: RawSpan, _ b: RawSpan) -> UInt8 {
        constantTimeEquals(a, b) ? 1 : 0
    }

    /// A fixed odd modulus of `byteCount` bytes, its top bit set (SplitMix64 from a fixed seed: the public operation
    /// doesn't need a real key's factors).
    static func rsaModulus(byteCount: Int) -> [UInt8] {
        var bytes = SampleBytes.random(byteCount, seed: 0x5253_4131)
        bytes[0] |= 0x80
        bytes[byteCount - 1] |= 1
        return bytes
    }

    /// The process's retired instructions and cycles so far. (Darwin's `proc_pid_rusage`: elsewhere, such as Linux,
    /// where counting needs `perf_event_open`, the tool builds but stops here.)
    static func retired() -> (instructions: UInt64, cycles: UInt64) {
        #if !canImport(Darwin)
        fatalError("CryptoTiming counts retired instructions with Darwin's proc_pid_rusage; none here")
        #else
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(rc == 0, "proc_pid_rusage failed")
        return (info.ri_instructions, info.ri_cycles)
        #endif
    }

    /// The named or hex secret, `count` bytes big-endian.
    static func secretBytes(_ name: String, count: Int, order: String, below521: Bool = false) throws -> [UInt8] {
        var bytes = try secretBytes(name, count: count, order: order)
        // P-521's n is 2⁵²¹ less a little: low-ones, top, and random secrets as 521-bit values below it.
        if below521, name == "low-ones" || name == "top" || name.hasPrefix("random:") {
            if name == "low-ones" { bytes[1] = 0xFF }
            bytes[0] = name == "top" ? 0x01 : 0
            if name == "top" { bytes[1] = 0 }
        }
        return bytes
    }

    static func secretBytes(_ name: String, count: Int, order: String) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        switch name {
        case "1", "2":
            bytes[count - 1] = name == "1" ? 1 : 2
        case "n-1", "n-2":
            bytes = hex(order)
            bytes[count - 1] -= name == "n-1" ? 1 : 2
        case "low-ones":
            bytes = [UInt8](repeating: 0xFF, count: count)
            bytes[0] = 0x7F
        case "top":
            bytes[0] = 0x80
        default:
            if name.hasPrefix("random:"), let seed = UInt64(name.dropFirst(7)) {
                bytes = SampleBytes.random(count, seed: seed)
                bytes[0] &= 0x7F // Below n.
            } else {
                bytes = hex(name)
                guard bytes.count == count else { throw UsageError("a hex secret is \(count) bytes") }
            }
        }
        return bytes
    }

    static func hex(_ text: String) -> [UInt8] {
        let digits = Array(text.utf8).compactMap { byte -> UInt8? in
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x37
            case 0x61...0x66: byte - 0x57
            default: nil
            }
        }
        return stride(from: 0, to: digits.count - 1, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }
}

extension CryptoTiming {
    /// The P-521 operations, the fixed key RFC 6979's P-521 example's d.
    static func runP521(_ operation: Operation, _ iterations: Int, value: [UInt8], digest: [UInt8], sink: inout UInt8) throws {
        let fixed = try P521.PrivateKey(rawRepresentation: hex(
            "00FAD06DAA62BA3B25D2FB40133DA757205DE67F5BB0018FEE8C86E1B68C7E75CAA896EB32F1F47C70855836A6D16FCC1466F6D8FBEC67DB89EC0C08B0E996B83538"
        ).span.bytes)
        let hashed = [UInt8](repeating: 0xA5, count: 64)
        switch operation {
        case .p521Sign:
            for _ in 0..<iterations {
                sink ^= try fixed.signature(digest: hashed.span.bytes, nonce: value.span.bytes).rawBytes[0]
            }
        case .p521SignKey:
            let key = try P521.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.signature(digest: hashed.span.bytes, hashedWith: SHA512.self).rawBytes[1]
            }
        case .p521ECDH:
            let key = try P521.PrivateKey(rawRepresentation: value.span.bytes)
            for _ in 0..<iterations {
                sink ^= key.sharedSecret(with: fixed.publicKey)[0]
            }
        case .p521PublicKey:
            for _ in 0..<iterations {
                sink ^= try P521.PrivateKey(rawRepresentation: value.span.bytes).publicKey.x963Bytes[1]
            }
        case .p521Verify:
            let signature = fixed.signature(digest: hashed.span.bytes, hashedWith: SHA512.self)
            for _ in 0..<iterations {
                sink ^= fixed.publicKey.isValidSignature(signature, digest: value.span.bytes) ? 1 : 0
            }
        default: preconditionFailure("not a P-521 operation")
        }
    }
}

extension CryptoTiming {
    /// The signing rows' keys by the secret's last bit, parsed on first use (in the unmeasured warm-up pass).
    static let rsa2048Keys = Result { try [RSATimingKeys.bits2048A, RSATimingKeys.bits2048B].map { try RSA.PrivateKey(pemRepresentation: $0) } }
    static let rsa4096Keys = Result { try [RSATimingKeys.bits4096A, RSATimingKeys.bits4096B].map { try RSA.PrivateKey(pemRepresentation: $0) } }

    /// RSA signing of the secret as a SHA-256 digest, with the key its last bit chooses.
    static func runRSASign(_ operation: Operation, _ iterations: Int, value: [UInt8], sink: inout UInt8) throws {
        let keys = try (operation == .rsa2048Sign ? rsa2048Keys : rsa4096Keys).get()
        let key = keys[Int(value[31] & 1)]
        let digest = value.span.bytes.extracting(first: 32)
        for _ in 0..<iterations {
            sink ^= try key.signature(digest: digest, digestAlgorithm: .sha256)[0]
        }
    }

    /// RSA encryption of the secret's last 32 bytes, or decryption of the block the secret is.
    static func runRSAEncryption(_ operation: Operation, _ iterations: Int, value: [UInt8], sink: inout UInt8) throws {
        let keys = try (operation.rsaBytes == 256 ? rsa2048Keys : rsa4096Keys).get()
        if operation == .rsa2048Encrypt {
            let message = value.span.bytes.extracting(last: 32)
            for _ in 0..<iterations {
                sink ^= try keys[0].publicKey.encrypt(message, padding: .oaep(hash: .sha256))[0]
            }
            return
        }
        let key = keys[Int(value[value.count - 1] & 1)]
        var block = value
        let isPKCS1 = operation == .rsa2048DecryptPKCS1
        if isPKCS1, value[0] == 0 {
            block = [0, 2] + [UInt8](repeating: 0xFF, count: value.count - 35) + [0] + value.suffix(32)
        }
        guard let ciphertext = key.publicKey.publicOperation(block.span.bytes) else { throw UsageError("the block isn't below the modulus") }
        for _ in 0..<iterations {
            if isPKCS1 {
                sink ^= try UInt8(truncatingIfNeeded: key.decrypt(ciphertext.span.bytes, padding: .pkcs1v15).byteCount)
            } else {
                do throws(BytesError) {
                    _ = try key.decrypt(ciphertext.span.bytes, padding: .oaep(hash: .sha1))
                    preconditionFailure("the block isn't OAEP's")
                } catch {
                    sink ^= error == .mismatch ? 1 : 2
                }
            }
        }
    }
}
