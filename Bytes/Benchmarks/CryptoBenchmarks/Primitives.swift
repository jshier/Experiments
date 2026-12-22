import Benchmark
import Bytes
import BytesCrypto
import BytesTestSupport
import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// BytesCrypto's primitives against Apple's: SHA-1, SHA-256, and SHA-512 (CryptoKit), HMAC-SHA1 and HMAC-SHA256
// (CryptoKit), HKDF-SHA256 (CryptoKit), AES-128 and AES-256 in counter mode and CBC decryption (CommonCrypto), and PBKDF2-HMAC-SHA1 with
// WinZip's 1,000 iterations (CommonCrypto). 1 MB per iteration for the bulk ones; 64-byte messages 16,384 times (1 MB
// too), where per-call costs show. Apple's rows, and the Bytes rows' checks against CryptoKit, only where its
// frameworks are.

/// 1 MB of input, a 64-byte message, and the keys.
struct PrimitiveFixture {
    let message = (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
    let data: Data
    let small = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 13) }
    let smallData: Data
    let key = [UInt8](repeating: 0x42, count: 16)
    let key256 = [UInt8](repeating: 0x24, count: 32)
    let aes: BytesCrypto.AES
    let aes256: BytesCrypto.AES
    let password = Array("correct horse battery staple".utf8)
    let salt = [UInt8](repeating: 9, count: 16)
    let info = Array("tls13 key".utf8)

    init() {
        data = Data(message)
        smallData = Data(small)
        let key = key, key256 = key256
        aes = BytesCrypto.AES(key: key.span.bytes)
        aes256 = BytesCrypto.AES(key: key256.span.bytes)
    }
}

/// For setups' checks: whether `output` is `input` in AES-CTR with a 128-bit little-endian counter from 1, by its
/// first and last blocks, each made from `encrypt(_:)` directly.
func counterModeMatches(_ aes: BytesCrypto.AES, _ input: [UInt8], _ output: [UInt8]) -> Bool {
    func block(_ index: Int) -> Bool {
        let value = UInt64(index + 1)
        let counter = SIMD16<UInt8>((0..<16).map { $0 < 8 ? UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) : 0 })
        let keystream = aes.encrypt(counter)
        return (0..<16).allSatisfy { output[index * 16 + $0] == input[index * 16 + $0] ^ keystream[$0] }
    }
    return output.count == input.count && block(0) && block(input.count / 16 - 1)
}

/// `body`'s 32-byte result in a stack buffer.
@inline(__always)
func into32(_ body: (inout MutableRawSpan) -> Void) -> InlineArray<32, UInt8> {
    var result = InlineArray<32, UInt8>(repeating: 0)
    var span = result.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    body(&raw)
    return result
}

/// HKDF-SHA256 extract, then expand to 32 bytes: a TLS-style derivation of one key from a shared secret.
@inline(__always)
func hkdfSHA256(salt: [UInt8], secret: [UInt8], info: [UInt8]) -> InlineArray<32, UInt8> {
    let prk = into32 { BytesCrypto.HKDF<BytesCrypto.SHA256>.extract(salt: salt.span.bytes, inputKeyMaterial: secret.span.bytes, into: &$0) }
    return into32 { BytesCrypto.HKDF<BytesCrypto.SHA256>.expand(pseudorandomKey: prk.span.bytes, info: info.span.bytes, into: &$0) }
}

func registerPrimitiveBenchmarks() {
    let fixture = Lazy { PrimitiveFixture() }

    register("SHA-1 1 MB: Bytes", fixture) { f in SHA1.hash(f.message.span.bytes) }
    #if canImport(CryptoKit)
    register("SHA-1 1 MB: CryptoKit", fixture) { f in Insecure.SHA1.hash(data: f.data) }
    #endif
    register("SHA-256 1 MB: Bytes", fixture) { f in BytesCrypto.SHA256.hash(f.message.span.bytes) }
    #if canImport(CryptoKit)
    register("SHA-256 1 MB: CryptoKit", fixture) { f in CryptoKit.SHA256.hash(data: f.data) }
    #endif
    // (SHA-224's rows are in SigningAndHashes.swift.)
    let sha512Matches = { (f: PrimitiveFixture, digest: InlineArray<64, UInt8>) -> Bool in
        #if canImport(CryptoKit)
        (0..<64).map { digest[$0] } == Array(CryptoKit.SHA512.hash(data: f.data))
        #else
        true // Nothing to compare with.
        #endif
    }
    register("SHA-512 1 MB: Bytes", fixture, check: sha512Matches) { f in
        var hash = BytesCrypto.SHA512()
        hash.update(f.message.span.bytes)
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        hash.finalize(into: &raw)
        return digest
    }
    #if canImport(CryptoKit)
    register("SHA-512 1 MB: CryptoKit", fixture) { f in CryptoKit.SHA512.hash(data: f.data) }
    #endif
    // 64-byte messages: a block and the padding block each.
    register("SHA-256 64 B (x16384): Bytes", fixture, check: { (f: PrimitiveFixture, digest: InlineArray<32, UInt8>) -> Bool in
        #if canImport(CryptoKit)
        (0..<32).map { digest[$0] } == Array(CryptoKit.SHA256.hash(data: f.smallData))
        #else
        true // Nothing to compare with.
        #endif
    }) { f in
        var digest = InlineArray<32, UInt8>(repeating: 0)
        for _ in 0..<16_384 {
            digest = BytesCrypto.SHA256.hash(f.small.span.bytes)
        }
        return digest
    }
    #if canImport(CryptoKit)
    register("SHA-256 64 B (x16384): CryptoKit", fixture) { f in
        var last: CryptoKit.SHA256.Digest?
        for _ in 0..<16_384 {
            last = CryptoKit.SHA256.hash(data: f.smallData)
        }
        return last
    }
    #endif
    let hmacMatches = { (message: Data) in
        { (f: PrimitiveFixture, mac: InlineArray<32, UInt8>) -> Bool in
            #if canImport(CryptoKit)
            (0..<32).map { mac[$0] } == Array(CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: message, using: SymmetricKey(data: f.key)))
            #else
            true // Nothing to compare with.
            #endif
        }
    }
    register("HMAC-SHA256 1 MB: Bytes", fixture, check: { hmacMatches($0.data)($0, $1) }) { f in
        into32 { BytesCrypto.HMAC<BytesCrypto.SHA256>.authenticationCode(for: f.message.span.bytes, key: f.key.span.bytes, into: &$0) }
    }
    #if canImport(CryptoKit)
    register("HMAC-SHA256 1 MB: CryptoKit", fixture) { f in
        CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: f.data, using: SymmetricKey(data: f.key))
    }
    #endif
    // The key's pads hashed per message too, as a protocol authenticating records with a fresh `HMAC` does.
    register("HMAC-SHA256 64 B (x16384): Bytes", fixture, check: { hmacMatches($0.smallData)($0, $1) }) { f in
        var mac = InlineArray<32, UInt8>(repeating: 0)
        for _ in 0..<16_384 {
            mac = into32 { BytesCrypto.HMAC<BytesCrypto.SHA256>.authenticationCode(for: f.small.span.bytes, key: f.key.span.bytes, into: &$0) }
        }
        return mac
    }
    #if canImport(CryptoKit)
    register("HMAC-SHA256 64 B (x16384): CryptoKit", fixture) { f in
        let key = SymmetricKey(data: f.key)
        var last: CryptoKit.HMAC<CryptoKit.SHA256>.MAC?
        for _ in 0..<16_384 {
            last = CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: f.smallData, using: key)
        }
        return last
    }
    #endif
    // Extract and expand to one 32-byte key, from a 32-byte secret: 1,000 per iteration.
    register("HKDF-SHA256 32 B (x1000): Bytes", fixture, check: { (f: PrimitiveFixture, key: InlineArray<32, UInt8>) -> Bool in
        #if canImport(CryptoKit)
        let reference = CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: f.key256), salt: f.salt, info: f.info, outputByteCount: 32
        )
        return (0..<32).map { key[$0] } == reference.withUnsafeBytes { Array($0) }
        #else
        return true // Nothing to compare with.
        #endif
    }) { f in
        var key = InlineArray<32, UInt8>(repeating: 0)
        for _ in 0..<1_000 {
            key = hkdfSHA256(salt: f.salt, secret: f.key256, info: f.info)
        }
        return key
    }
    #if canImport(CryptoKit)
    register("HKDF-SHA256 32 B (x1000): CryptoKit", fixture) { f in
        let secret = SymmetricKey(data: f.key256)
        var last: SymmetricKey?
        for _ in 0..<1_000 {
            last = CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(inputKeyMaterial: secret, salt: f.salt, info: f.info, outputByteCount: 32)
        }
        return last
    }
    #endif
    Benchmark("HMAC-SHA1 1 MB: Bytes") { benchmark in
        let f = fixture.value
        let mac = BytesCrypto.HMAC<SHA1>(key: f.key.span.bytes)
        for _ in benchmark.scaledIterations {
            var copy = mac
            copy.update(f.message.span.bytes)
            var tag = InlineArray<20, UInt8>(repeating: 0)
            var span = tag.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            copy.finalize(into: &raw)
            blackHole(tag[0])
        }
    } setup: {
        #if canImport(CryptoKit)
        let f = fixture.value
        var mac = BytesCrypto.HMAC<SHA1>(key: f.key.span.bytes)
        mac.update(f.message.span.bytes)
        var tag = InlineArray<20, UInt8>(repeating: 0)
        var span = tag.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        mac.finalize(into: &raw)
        let reference = Array(CryptoKit.HMAC<Insecure.SHA1>.authenticationCode(for: f.data, using: SymmetricKey(data: f.key)))
        precondition((0..<20).map { tag[$0] } == reference, "HMAC-SHA1: wrong result")
        #else
        _ = fixture.value
        #endif
    }
    #if canImport(CryptoKit)
    Benchmark("HMAC-SHA1 1 MB: CryptoKit") { benchmark in
        let f = fixture.value
        let symmetric = SymmetricKey(data: f.key)
        for _ in benchmark.scaledIterations {
            blackHole(CryptoKit.HMAC<Insecure.SHA1>.authenticationCode(for: f.data, using: symmetric))
        }
    } setup: { _ = fixture.value }
    #endif

    // Made by setup.
    var output: [UInt8] = []
    for bits in [128, 256] {
        let aes = bits == 128 ? \PrimitiveFixture.aes : \PrimitiveFixture.aes256
        Benchmark("AES-\(bits)-CTR 1 MB: Bytes") { benchmark in
            let f = fixture.value
            let cipher = f[keyPath: aes]
            for _ in benchmark.scaledIterations {
                var counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
                var span = output.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                cipher.counterMode(f.message.span.bytes, into: &raw, counter: &counter)
            }
            blackHole(output[0])
        } setup: {
            let f = fixture.value
            output = [UInt8](repeating: 0, count: f.message.count)
            var counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
            var span = output.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            f[keyPath: aes].counterMode(f.message.span.bytes, into: &raw, counter: &counter)
            precondition(counterModeMatches(f[keyPath: aes], f.message, output), "AES-CTR: wrong result")
        }
        #if canImport(CommonCrypto)
        let key = bits == 128 ? \PrimitiveFixture.key : \PrimitiveFixture.key256
        Benchmark("AES-\(bits)-CTR 1 MB: CommonCrypto") { benchmark in
            let f = fixture.value
            let keyBytes = f[keyPath: key]
            let iv = [UInt8](repeating: 0, count: 16)
            for _ in benchmark.scaledIterations {
                var cryptor: CCCryptorRef?
                // CommonCrypto's pointers and lengths, each describing an array valid for the call.
                _ = CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                            CCPadding(ccNoPadding), iv, keyBytes, keyBytes.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                var moved = 0
                _ = f.message.withUnsafeBytes { input in output.withUnsafeMutableBytes { out in
                    CCCryptorUpdate(cryptor, input.baseAddress, input.count, out.baseAddress, out.count, &moved)
                } }
                CCCryptorRelease(cryptor)
            }
            blackHole(output[0])
        } setup: { output = [UInt8](repeating: 0, count: fixture.value.message.count) }
        #endif
    }

    // CBC decryption (7z's and RAR's): 1 MB, and 64-byte messages 16,384 times, each from its own IV (the decryptor
    // reset, CommonCrypto's cryptor reset), against CommonCrypto's CBC without padding.
    let iv = [UInt8](repeating: 0x17, count: 16)
    for bits in [128, 256] {
        let aes = bits == 128 ? \PrimitiveFixture.aes : \PrimitiveFixture.aes256
        Benchmark("AES-\(bits)-CBC decrypt 1 MB: Bytes") { benchmark in
            let f = fixture.value
            let cipher = f[keyPath: aes]
            for _ in benchmark.scaledIterations {
                var decryptor = BytesCrypto.AES.CBCDecryptor(cipher, iv: iv.span.bytes)
                var span = output.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                decryptor.decrypt(f.message.span.bytes, into: &raw)
            }
            blackHole(output[0])
        } setup: {
            let f = fixture.value
            output = [UInt8](repeating: 0, count: f.message.count)
            var decryptor = BytesCrypto.AES.CBCDecryptor(f[keyPath: aes], iv: iv.span.bytes)
            var span = output.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            decryptor.decrypt(f.message.span.bytes, into: &raw)
            #if canImport(CommonCrypto)
            let key = bits == 128 ? f.key : f.key256
            precondition(output == commonCryptoCBCDecrypt(key: key, iv: iv, f.message), "AES-CBC: wrong result")
            #endif
        }
        #if canImport(CommonCrypto)
        let key = bits == 128 ? \PrimitiveFixture.key : \PrimitiveFixture.key256
        Benchmark("AES-\(bits)-CBC decrypt 1 MB: CommonCrypto") { benchmark in
            let f = fixture.value
            let keyBytes = f[keyPath: key]
            for _ in benchmark.scaledIterations {
                var moved = 0
                // CommonCrypto's pointers and lengths, each describing an array valid for the call.
                _ = f.message.withUnsafeBytes { input in output.withUnsafeMutableBytes { out in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, keyBytes, keyBytes.count, iv,
                            input.baseAddress, input.count, out.baseAddress, out.count, &moved)
                } }
            }
            blackHole(output[0])
        } setup: { output = [UInt8](repeating: 0, count: fixture.value.message.count) }
        #endif
    }
    Benchmark("AES-256-CBC decrypt 64 B x16384: Bytes") { benchmark in
        let f = fixture.value
        var decryptor = BytesCrypto.AES.CBCDecryptor(f.aes256, iv: iv.span.bytes)
        let ivBlock = SIMD16<UInt8>(iv)
        for _ in benchmark.scaledIterations {
            for start in stride(from: 0, to: f.message.count, by: 64) {
                decryptor.reset(iv: ivBlock)
                var span = output.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                decryptor.decrypt(f.message.span.bytes.extracting(start..<(start + 64)), into: &raw)
            }
        }
        blackHole(output[0])
    } setup: { output = [UInt8](repeating: 0, count: 64) }
    #if canImport(CommonCrypto)
    Benchmark("AES-256-CBC decrypt 64 B x16384: CommonCrypto") { benchmark in
        let f = fixture.value
        var cryptor: CCCryptorRef?
        // CommonCrypto's pointers and lengths, each describing an array valid for the call.
        _ = CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, f.key256, f.key256.count, iv, &cryptor)
        for _ in benchmark.scaledIterations {
            f.message.withUnsafeBytes { input in output.withUnsafeMutableBytes { out in
                for start in stride(from: 0, to: input.count, by: 64) {
                    var moved = 0
                    CCCryptorReset(cryptor, iv)
                    CCCryptorUpdate(cryptor, input.baseAddress! + start, 64, out.baseAddress, out.count, &moved)
                }
            } }
        }
        CCCryptorRelease(cryptor)
        blackHole(output[0])
    } setup: { output = [UInt8](repeating: 0, count: 64) }
    #endif

    // Made by setup, not in the measured closure.
    var derived: [UInt8] = []
    Benchmark("PBKDF2-HMAC-SHA1 x1000, 34 bytes: Bytes") { benchmark in
        let f = fixture.value
        for _ in benchmark.scaledIterations {
            var span = derived.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            PBKDF2.deriveKey(SHA1.self, password: f.password.span.bytes, salt: f.salt.span.bytes, iterations: 1000, into: &raw)
        }
        blackHole(derived[0])
    } setup: {
        let f = fixture.value
        derived = [UInt8](repeating: 0, count: 34)
        var span = derived.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        PBKDF2.deriveKey(SHA1.self, password: f.password.span.bytes, salt: f.salt.span.bytes, iterations: 1000, into: &raw)
        #if canImport(CommonCrypto)
        precondition(derived == commonCryptoPBKDF2SHA1(f.password, f.salt, iterations: 1000, count: 34), "PBKDF2: wrong result")
        #endif
    }
    #if canImport(CommonCrypto)
    Benchmark("PBKDF2-HMAC-SHA1 x1000, 34 bytes: CommonCrypto") { benchmark in
        let f = fixture.value
        for _ in benchmark.scaledIterations {
            // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
            _ = f.password.withUnsafeBytes { p in f.salt.withUnsafeBytes { s in derived.withUnsafeMutableBytes { d in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress?.assumingMemoryBound(to: CChar.self), p.count,
                                     s.baseAddress?.assumingMemoryBound(to: UInt8.self), s.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1000,
                                     d.baseAddress?.assumingMemoryBound(to: UInt8.self), d.count)
            } } }
        }
        blackHole(derived[0])
    } setup: {
        _ = fixture.value
        derived = [UInt8](repeating: 0, count: 34)
    }
    #endif
}

#if canImport(CommonCrypto)
/// CommonCrypto's AES-CBC decryption of `input` (no padding): setups' reference.
func commonCryptoCBCDecrypt(key: [UInt8], iv: [UInt8], _ input: [UInt8]) -> [UInt8] {
    var output = [UInt8](repeating: 0, count: input.count)
    var moved = 0
    // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
    _ = input.withUnsafeBytes { i in output.withUnsafeMutableBytes { o in
        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv, i.baseAddress, i.count, o.baseAddress, o.count, &moved)
    } }
    return output
}

/// CommonCrypto's PBKDF2-HMAC-SHA1: setups' reference.
func commonCryptoPBKDF2SHA1(_ password: [UInt8], _ salt: [UInt8], iterations: Int, count: Int) -> [UInt8] {
    var derived = [UInt8](repeating: 0, count: count)
    // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
    _ = password.withUnsafeBytes { p in salt.withUnsafeBytes { s in derived.withUnsafeMutableBytes { d in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress?.assumingMemoryBound(to: CChar.self), p.count,
                             s.baseAddress?.assumingMemoryBound(to: UInt8.self), s.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), UInt32(iterations),
                             d.baseAddress?.assumingMemoryBound(to: UInt8.self), d.count)
    } } }
    return derived
}
#endif
