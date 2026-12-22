import Benchmark
import Bytes
import BytesCrypto
import BytesTestSupport
#if canImport(CryptoKit)
import CryptoKit
#endif

// The gates: what allocates nothing and makes no system call once made. Zero thresholds in `Thresholds/`:
//
//     ./bench thresholds check --filter 'Allocations:.*' --target CryptoBenchmarks
//
// After adding one, record it with `swift package --allow-writing-to-package-directory --disable-sandbox benchmark
// thresholds update --filter 'Allocations:NAME' --target CryptoBenchmarks`. Names have no spaces (package-benchmark#373).
// ECC's, RSA's, scrypt's, and X.509's gates are beside their timed rows.

/// TLS records sealed and opened again, each iteration: the gates' content, in records.
final class TLSRoundTripFixture {
    let plaintext = Fixtures.gateContent()
    var records: [UInt8]
    var output: [UInt8]
    var sealer: TLSRecordSealer
    var opener: TLSRecordOpener

    init() {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: .aes128GCMSHA256).server
        sealer = TLSRecordSealer(keys: keys)
        opener = TLSRecordOpener(keys: keys)
        records = [UInt8](repeating: 0, count: plaintext.count + plaintext.count / 128 + 1024)
        output = [UInt8](repeating: 0, count: plaintext.count + (64 << 10))
    }
}

/// Seals the plaintext into records (one lane), then opens them from the sealer's sequence number: the bytes opened.
@inline(never)
func tlsRoundTrip(_ f: TLSRoundTripFixture) -> Int {
    let start = f.sealer.recordProtection.sequence
    let plaintext = f.plaintext
    let sealed = f.records.withOutputRawSpan { span in
        _ = try! f.sealer.transform(plaintext.span.bytes, into: &span, flush: .flush)
        return span.byteCount
    }
    f.opener.reset(sequence: start)
    let records = f.records
    return f.output.withOutputRawSpan { span in
        _ = try! f.opener.transform(records.span.bytes.extracting(first: sealed), into: &span, flush: .finish)
        return span.byteCount
    }
}

/// Seals `message` in place and opens it again with `seal` and `open`: whether it opened (and so is the original).
@inline(__always)
func aeadRoundTrip(
    _ message: inout [UInt8], seal: (inout MutableRawSpan) -> InlineArray<16, UInt8>,
    open: (inout MutableRawSpan, RawSpan) throws(BytesError) -> Void
) -> Bool {
    var span = message.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    let tag = seal(&raw)
    return (try? open(&raw, tag.span.bytes)) != nil
}

/// The new gates' inputs: 16 KB and 1 MB to encrypt or hash, an output buffer, keys, and a PEM key.
final class GateFixture {
    let message = (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
    var output = [UInt8](repeating: 0, count: 1 << 20)
    var inPlace: [UInt8]
    let aes128 = BytesCrypto.AES(key: [UInt8](repeating: 0x42, count: 16).span.bytes)
    let aes256 = BytesCrypto.AES(key: [UInt8](repeating: 0x24, count: 32).span.bytes)
    let gcm256 = AESGCM(key: [UInt8](repeating: 0x24, count: 32).span.bytes)
    let chacha = ChaCha20Poly1305(key: [UInt8](repeating: 0x42, count: 32).span.bytes)
    let iv = [UInt8](repeating: 0x17, count: 16)
    let nonce = [UInt8](repeating: 0x07, count: 12)
    let aad = [UInt8](repeating: 0x17, count: 5)
    let recipient = try! BytesCrypto.P256.PrivateKey(rawRepresentation: [UInt8](repeating: 0x35, count: 32).span.bytes)
    let empty: [UInt8] = []
    let pem: String

    init() {
        inPlace = message
        pem = recipient.publicKey.pemRepresentation
    }
}

/// `body` on `array`'s bytes, in place.
@inline(__always)
func withMutableBytes<R>(_ array: inout [UInt8], _ body: (inout MutableRawSpan) -> R) -> R {
    var span = array.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    return body(&raw)
}

func registerCryptoAllocationBenchmarks() {
    let configuration = Fixtures.allocationConfiguration

    let tls = Lazy { TLSRoundTripFixture() }
    register("Allocations:TLS_seal_open", configuration: configuration, tls, check: { f, count in
        count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
    }) { f in
        tlsRoundTrip(f)
    }

    // 16 KB sealed and opened in place, each iteration.
    final class AEADFixture {
        let seal = SealFixture(size: 16_384)
        var message: [UInt8]
        init() { message = seal.message }
    }
    let aead = Lazy { AEADFixture() }
    register("Allocations:AES_GCM_seal_open_16KB", configuration: configuration, aead, check: { f, opened in opened && f.message == f.seal.message }) { f in
        let gcm = f.seal.gcm, nonce = f.seal.nonce, aad = f.seal.aad
        return aeadRoundTrip(&f.message, seal: { gcm.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }) { raw, tag throws(BytesError) in
            try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag)
        }
    }
    register("Allocations:AES256_GCM_seal_open_16KB", configuration: configuration, aead, check: { f, opened in opened && f.message == f.seal.message }) { f in
        let gcm = f.seal.gcm256, nonce = f.seal.nonce, aad = f.seal.aad
        return aeadRoundTrip(&f.message, seal: { gcm.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }) { raw, tag throws(BytesError) in
            try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag)
        }
    }
    register("Allocations:ChaCha20_Poly1305_seal_open_16KB", configuration: configuration, aead, check: { f, opened in
        opened && f.message == f.seal.message
    }) { f in
        let chacha = f.seal.aead, nonce = f.seal.nonce, aad = f.seal.aad
        return aeadRoundTrip(&f.message, seal: { chacha.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }) { raw, tag throws(BytesError) in
            try chacha.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag)
        }
    }

    // SHA-1, SHA-256, SHA-512, HMAC-SHA256, and HKDF-SHA256 on 16 KB, through their non-allocating forms.
    let primitives = Lazy { PrimitiveFixture() }
    register("Allocations:Hashes_HMAC_HKDF", configuration: configuration, primitives) { f in
        let message = f.message.span.bytes.extracting(first: 16_384)
        var sum = Int(SHA1.hash(message)[0]) &+ Int(BytesCrypto.SHA256.hash(message)[0])
        var sha512 = BytesCrypto.SHA512()
        sha512.update(message)
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        sha512.finalize(into: &raw)
        sum &+= Int(digest[0])
        sum &+= Int(into32 { BytesCrypto.HMAC<BytesCrypto.SHA256>.authenticationCode(for: message, key: f.key.span.bytes, into: &$0) }[0])
        sum &+= Int(hkdfSHA256(salt: f.salt, secret: f.key256, info: f.info)[0])
        return sum
    }
    register("Allocations:PBKDF2_SHA1", configuration: configuration, primitives) { f in
        var derived = InlineArray<34, UInt8>(repeating: 0)
        var span = derived.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        PBKDF2.deriveKey(SHA1.self, password: f.password.span.bytes, salt: f.salt.span.bytes, iterations: 1000, into: &raw)
        return derived[0]
    }

    // The gates added on 2026-12-21 (BytesCrypto plan, G3).
    let gate = Lazy { GateFixture() }
    // AES-128 and AES-256 in counter mode, 16 KB each into the output buffer.
    register("Allocations:AES_CTR_16KB", configuration: configuration, gate) { f in
        let message = f.message, aes128 = f.aes128, aes256 = f.aes256
        withMutableBytes(&f.output) { raw in
            var out = raw._mutatingExtracting(0..<16_384)
            var counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
            aes128.counterMode(message.span.bytes.extracting(first: 16_384), into: &out, counter: &counter)
            counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
            aes256.counterMode(message.span.bytes.extracting(first: 16_384), into: &out, counter: &counter)
        }
        return f.output[0]
    }
    // The CBC decryptor made, then 16 KB decrypted; reset to the IV again and 64 bytes more.
    register("Allocations:AES_CBC_decrypt_16KB", configuration: configuration, gate) { f in
        let message = f.message, iv = f.iv
        var decryptor = BytesCrypto.AES.CBCDecryptor(f.aes256, iv: iv.span.bytes)
        withMutableBytes(&f.output) { raw in
            var out = raw._mutatingExtracting(0..<16_384)
            decryptor.decrypt(message.span.bytes.extracting(first: 16_384), into: &out)
            decryptor.reset(iv: iv.span.bytes)
            var short = raw._mutatingExtracting(0..<64)
            decryptor.decrypt(message.span.bytes.extracting(first: 64), into: &short)
        }
        return f.output[0]
    }
    // BLAKE2s and BLAKE2sp, one call and 4 KB updates each.
    register("Allocations:BLAKE2s_BLAKE2sp_16KB", configuration: configuration, gate) { f in
        let message = f.message
        let small = message.span.bytes.extracting(first: 16_384)
        var sum = Int(BLAKE2s.hash(small)[0]) &+ Int(BLAKE2sp.hash(small)[0])
        var s = BLAKE2s()
        var sp = BLAKE2sp()
        for offset in stride(from: 0, to: 16_384, by: 4_096) {
            s.update(small.extracting(offset..<(offset + 4_096)))
            sp.update(small.extracting(offset..<(offset + 4_096)))
        }
        sum &+= Int(s.finalize()[0]) &+ Int(sp.finalize()[0])
        return sum
    }
    register("Allocations:SHA224_16KB", configuration: configuration, gate) { f in
        let message = f.message
        return BytesCrypto.SHA224.hash(message.span.bytes.extracting(first: 16_384))[0]
    }
    // A sender set up (a fresh ephemeral key, ECDH, the key schedule) and a 32-byte key sealed in place, as an
    // archive's key is wrapped.
    register("Allocations:HPKE_seal_P256", configuration: configuration, gate) { f in
        let empty = f.empty
        var sender = BytesCrypto.HPKE.Sender(recipientKey: f.recipient.publicKey, aead: .aes256GCM, info: empty.span.bytes)
        let tag = withMutableBytes(&f.output) { raw in
            var key = raw._mutatingExtracting(0..<32)
            return sender.seal(&key, authenticating: empty.span.bytes)
        }
        return Int(tag[0]) &+ Int(sender.encapsulatedKeyBytes[0])
    }
    // PEM text to a key: 3 allocations on 2026-12-21 (in `PEM.decode`, which returns the DER as an array from
    // `decodeAll`'s array of blocks), kept at 3 so removing them shows as an improvement; no system calls.
    register("Allocations:PEM_P256_public_key_parse", configuration: Fixtures.countConfiguration(mallocs: 0, syscalls: 0), gate, check: { f, key in
        key.x963Representation == f.recipient.publicKey.x963Representation
    }) { f in
        try BytesCrypto.P256.PublicKey(pemRepresentation: f.pem)
    }
    // 1 MB across 4 lanes: AES-CTR, AES-256-GCM, and ChaCha20-Poly1305 sealed and opened in place. The ciphers' code
    // allocates nothing (its lane results are an `InlineArray`); `DispatchQueue.concurrentPerform` allocates and waits
    // in the kernel, about 7 allocations and 6 system calls a call, varying with the lanes' timing (42–44 and 35–42 on
    // 2026-12-21), so this gate holds the counts near what they were rather than at zero.
    register("Allocations:ParallelCiphers_1MB_4_lanes", configuration: Fixtures.countConfiguration(mallocs: 8, syscalls: 16), gate, check: { f, opened in
        opened && f.inPlace == f.message
    }) { f in
        let nonce = f.nonce, aad = f.aad, aes = f.aes128, gcm = f.gcm256, chacha = f.chacha
        return withMutableBytes(&f.inPlace) { raw in
            var counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
            aes.counterMode(&raw, counter: &counter, lanes: 4)
            counter = BytesCrypto.AES.Counter(littleEndianFrom: 1)
            aes.counterMode(&raw, counter: &counter, lanes: 4)
            let gcmTag = gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes: 4)
            guard (try? gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: gcmTag.span.bytes, lanes: 4)) != nil else {
                return false
            }
            let chachaTag = chacha.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes: 4)
            return (try? chacha.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: chachaTag.span.bytes, lanes: 4)) != nil
        }
    }
}
