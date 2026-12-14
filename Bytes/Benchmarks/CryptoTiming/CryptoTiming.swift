import ArgumentParser
import Bytes
import BytesCrypto
#if canImport(Darwin)
import Darwin
#endif

// Runs one of BytesCrypto's secret-handling operations many times with a chosen secret and prints what the loop
// retired (`count NAME VALUE` lines, from `proc_pid_rusage`): `Tools/ct-check` runs it once per secret and compares.
// Constant-time code retires the same instructions for every secret; a difference per operation is a secret-dependent
// branch or loop. (Decision 3 of Writeups/Codecs-Crypto-Plan-2026-11-28.md.)

@main
struct CryptoTiming: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Runs a BytesCrypto operation with a chosen secret, printing the instructions and cycles it retired."
    )

    enum Operation: String, ExpressibleByArgument, CaseIterable {
        /// ECDSA signing with a given nonce k (the secret), the key fixed.
        case p256Sign = "p256-sign", p384Sign = "p384-sign"
        /// ECDSA signing with RFC 6979's nonce, the key d the secret.
        case p256SignKey = "p256-sign-key", p384SignKey = "p384-sign-key"
        /// ECDH with the private key d the secret.
        case p256ECDH = "p256-ecdh", p384ECDH = "p384-ecdh"
        /// A private key made from d (the secret): its public key dG.
        case p256PublicKey = "p256-public-key", p384PublicKey = "p384-public-key"
        /// The positive control: ECDSA verification of a digest (the "secret"), which is variable-time by design (it
        /// handles public values): `Tools/ct-check` must report it as differing.
        case p256VerifyControl = "p256-verify-control"
        /// RSA's public operation s^e mod n (e = 65537) on a fixed modulus, s from the secret's seed (public data:
        /// for counting, not a constant-time check).
        case rsa2048Public = "rsa2048-public", rsa4096Public = "rsa4096-public"
        /// Making an RSA-2048 key from its modulus and exponent.
        case rsa2048Key = "rsa2048-key"
        /// Hashing 1 MB (public data: for counting, not a constant-time check).
        case sha1Megabyte = "sha1-1mb", sha256Megabyte = "sha256-1mb", sha512Megabyte = "sha512-1mb"
        /// AES-128-GCM and ChaCha20-Poly1305 sealing a 0- or 64-byte message with 13 bytes of AAD (TLS's record), the key
        /// and nonce fixed: for counting only. The secret is just the message's fill byte (none for the empty one), so
        /// `Tools/ct-check` over these checks nothing about the key.
        case gcmSeal0 = "gcm-seal-0", gcmSeal64 = "gcm-seal-64", chachaSeal0 = "chacha-seal-0", chachaSeal64 = "chacha-seal-64"
        /// The same at 1,350 bytes (a TLS record of an Ethernet frame's payload).
        case gcmSeal1350 = "gcm-seal-1350", chachaSeal1350 = "chacha-seal-1350"
        /// AES-128-GCM opening a 64-byte message: the ciphertext restored before each open (64 bytes copied, the same
        /// in every comparison).
        case gcmOpen64 = "gcm-open-64"
        /// AES-128-CTR over 1 KiB (GCM's 32-bit big-endian counter layout).
        case ctr1K = "ctr-1kb"
        /// AES-256-CBC decrypting 16 KiB of fixed ciphertext with the secret as the key (`cbc-decrypt-key`), or with a
        /// fixed key and the ciphertext the secret repeated (`cbc-decrypt-data`).
        case cbcDecryptKey = "cbc-decrypt-key", cbcDecryptData = "cbc-decrypt-data"
        /// A CBC decryptor made from the secret as an AES-256 key: the key schedule and the inverse cipher's keys.
        case cbcDecryptorKey = "cbc-decryptor-key"
        /// A PBKDF2-HMAC-SHA256 chain from the secret as the password (32 bytes), 1,000 iterations, then read.
        case pbkdf2Chain = "pbkdf2-chain"

        /// The operations that only count (hashing, ciphers): their secret is a seed for data, not a key.
        var isCounting: Bool {
            switch self {
            case .sha1Megabyte, .sha256Megabyte, .sha512Megabyte, .gcmSeal0, .gcmSeal64, .chachaSeal0, .chachaSeal64,
                 .gcmSeal1350, .chachaSeal1350, .gcmOpen64, .ctr1K: true
            default: false
            }
        }

        /// The AEAD rows' message length.
        var messageByteCount: Int {
            switch self {
            case .gcmSeal64, .chachaSeal64, .gcmOpen64: 64
            case .gcmSeal1350, .chachaSeal1350: 1350
            default: 0
            }
        }

        var is384: Bool { rawValue.hasPrefix("p384") }
        /// The RSA modulus' size in bytes, 0 for the curves.
        var rsaBytes: Int { rawValue.hasPrefix("rsa2048") ? 256 : rawValue.hasPrefix("rsa4096") ? 512 : 0 }
    }

    @Argument(help: "The operation: \(Operation.allCases.map(\.rawValue).joined(separator: ", ")).")
    var operation: Operation

    @Option(help: "The secret: 1, 2, n-1, n-2, low-ones (2^(bits-1) - 1), top (2^(bits-1)), random:SEED, or hex.")
    var secret: String

    @Option(help: "How many times to run the operation.")
    var iterations = 1000

    @Flag(inversion: .prefixedNo, help: "Set PSTATE.DIT (data-independent timing) around the loops, to measure what it costs.")
    var dit = false

    /// The group orders, big-endian.
    static let p256Order = "FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551"
    static let p384Order = "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC7634D81F4372DDF581A0DB248B0A77AECEC196ACCC52973"

    func run() throws {
        let count = operation.rsaBytes > 0 ? operation.rsaBytes : operation.is384 ? 48 : 32
        if operation.rsaBytes > 0 || operation.isCounting, secret == "n-1" || secret == "n-2" {
            throw ValidationError("n-1 and n-2 are the curves' secrets; the RSA, hash, and AEAD operations take 1, 2, low-ones, top, random:SEED, or hex")
        }
        let value = operation.rsaBytes > 0
            ? try Self.secretBytes(secret, count: count, order: "")
            : try Self.secretBytes(secret, count: count, order: operation.is384 ? Self.p384Order : Self.p256Order)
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
        if dit { throw ValidationError("--dit needs the HardwareCrypto trait on ARM64, on Darwin") }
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
            var message = [UInt8](repeating: value[0], count: operation.messageByteCount)
            if isGCM {
                let gcm = AESGCM(key: key.span.bytes)
                for _ in 0..<iterations {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    sink ^= gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)[0]
                }
            } else {
                let chacha = ChaCha20Poly1305(key: key.span.bytes)
                for _ in 0..<iterations {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    sink ^= chacha.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)[0]
                }
            }
        case .gcmOpen64:
            let gcm = AESGCM(key: [UInt8](repeating: 0x42, count: 16).span.bytes)
            let nonce = [UInt8](repeating: 7, count: 12), aad = [UInt8](repeating: 3, count: 13)
            var ciphertext = [UInt8](repeating: value[0], count: 64)
            let tag: InlineArray<16, UInt8>
            do {
                var span = ciphertext.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                tag = gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
            }
            var message = ciphertext
            for _ in 0..<iterations {
                for index in 0..<64 {
                    message[index] = ciphertext[index]
                }
                var span = message.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                sink ^= message[0]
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
                var span = plaintext.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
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
                var span = key.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                chain.value(into: &raw)
                sink ^= key[0]
            }
        case .ctr1K:
            let aes = AES(key: [UInt8](repeating: 0x42, count: 16).span.bytes)
            let iv = [UInt8](repeating: 7, count: 12) + [0, 0, 0, 1]
            var message = [UInt8](repeating: value[0], count: 1024)
            for _ in 0..<iterations {
                var counter = AES.Counter(bigEndian32BitCounterIn: iv.span.bytes)
                var span = message.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                aes.counterMode(&raw, counter: &counter)
                sink ^= message[0]
            }
        case .sha1Megabyte, .sha256Megabyte, .sha512Megabyte:
            let message = [UInt8](repeating: value[0], count: 1 << 20)
            for _ in 0..<iterations {
                switch operation {
                case .sha1Megabyte: sink ^= SHA1.hash(message.span.bytes)[0]
                case .sha256Megabyte: sink ^= SHA256.hash(message.span.bytes)[0]
                default:
                    var hash = SHA512()
                    hash.update(message.span.bytes)
                    var digest = InlineArray<64, UInt8>(repeating: 0)
                    var span = digest.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    hash.finalize(into: &raw)
                    sink ^= digest[0]
                }
            }
        }
    }

    /// A fixed odd modulus of `byteCount` bytes, its top bit set (SplitMix64 from a fixed seed: the public operation
    /// doesn't need a real key's factors).
    static func rsaModulus(byteCount: Int) -> [UInt8] {
        var state: UInt64 = 0x5253_4131
        var bytes = (0..<byteCount).map { _ -> UInt8 in
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z &>> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z &>> 27)) &* 0x94D0_49BB_1331_11EB
            return UInt8(truncatingIfNeeded: z ^ (z &>> 31))
        }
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
                var state = seed
                for index in 0..<count {
                    // SplitMix64's output function.
                    state &+= 0x9E37_79B9_7F4A_7C15
                    var z = state
                    z = (z ^ (z &>> 30)) &* 0xBF58_476D_1CE4_E5B9
                    z = (z ^ (z &>> 27)) &* 0x94D0_49BB_1331_11EB
                    bytes[index] = UInt8(truncatingIfNeeded: z ^ (z &>> 31))
                }
                bytes[0] &= 0x7F // Below n.
            } else {
                bytes = hex(name)
                guard bytes.count == count else { throw ValidationError("a hex secret is \(count) bytes") }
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
