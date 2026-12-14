import Benchmark
import Bytes
import BytesCrypto
import BytesTestSupport
#if canImport(CommonCrypto) && canImport(CryptoKit) && canImport(Security)
import CommonCrypto
import CryptoKit
import Foundation
import Security

// BytesCrypto's `package` operations, measured here (in its own package) rather than with the rest of BytesCrypto's rows
// in BytesCompression's CompressionBenchmarks, which can only reach its public API: ECDSA signing (hedged, and RFC
// 6979's from a digest) against CryptoKit's (randomized), and RSASSA-PSS verification against Security's.

/// Keys and a 64-byte message, for both libraries.
struct SigningFixture {
    let message = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 29) }
    let data: Data
    let key256 = P256.PrivateKey()
    let key384 = P384.PrivateKey()
    let theirs256: CryptoKit.P256.Signing.PrivateKey
    let theirs384: CryptoKit.P384.Signing.PrivateKey
    let digest256: [UInt8]
    /// RSA-2048 (Security's), its PSS signature of `message` (SHA-256, salt 32), and the public key both ways.
    let rsaPublicKey: SecKey
    let rsaKey: RSA.PublicKey
    let pssSignature: [UInt8]
    let pssSignatureData: Data

    init() {
        data = Data(message)
        theirs256 = try! CryptoKit.P256.Signing.PrivateKey(rawRepresentation: key256.rawRepresentation)
        theirs384 = try! CryptoKit.P384.Signing.PrivateKey(rawRepresentation: key384.rawRepresentation)
        let message = message
        let hash = BytesCrypto.SHA256.hash(message.span.bytes)
        digest256 = (0..<32).map { hash[$0] }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let privateKey = SecKeyCreateRandomKey(attributes, nil)!
        rsaPublicKey = SecKeyCopyPublicKey(privateKey)!
        let pkcs1 = SecKeyCopyExternalRepresentation(rsaPublicKey, nil)! as Data
        rsaKey = try! RSA.PublicKey(derRepresentation: Array(pkcs1).span.bytes)
        pssSignatureData = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePSSSHA256, Data(message) as CFData, nil)! as Data
        pssSignature = Array(pssSignatureData)
    }
}

let signingFixture = Lazy { SigningFixture() }

/// 1 MB to hash.
let hashFixture = Lazy { (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) } }

/// CommonCrypto's SHA-224 of `bytes` (CryptoKit has none).
func commonCryptoSHA224(_ bytes: [UInt8]) -> [UInt8] {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
    _ = bytes.withUnsafeBytes { b in
        digest.withUnsafeMutableBytes { d in
            // Unsafe: both buffers are read or written only within these closures, `d` holding the 28 bytes written.
            unsafe CC_SHA224(b.baseAddress, CC_LONG(b.count), d.baseAddress?.assumingMemoryBound(to: UInt8.self))
        }
    }
    return digest
}

/// Hands `message` to `update` in pieces of `size` bytes (the last shorter).
@inline(__always)
func hashInPieces(_ message: [UInt8], of size: Int, _ update: (RawSpan) -> Void) {
    let bytes = message.span.bytes
    var offset = 0
    while offset < bytes.byteCount {
        let end = min(offset + size, bytes.byteCount)
        update(bytes.extracting(offset..<end))
        offset = end
    }
}

/// Whether two 32-byte digests are equal.
func sameDigest(_ a: InlineArray<32, UInt8>, _ b: InlineArray<32, UInt8>) -> Bool {
    (0..<32).allSatisfy { a[$0] == b[$0] }
}

func registerCryptoBenchmarks() {
    // SHA-224: SHA-256's block function, so SHA-256's speed (CompressionBenchmarks' "SHA-256 1 MB" rows).
    register("SHA-224 1 MB: Bytes", hashFixture, check: { message, digest in
        (0..<28).map { digest[$0] } == commonCryptoSHA224(message)
    }) { message in BytesCrypto.SHA224.hash(message.span.bytes) }
    register("SHA-224 1 MB: CommonCrypto", hashFixture) { message in commonCryptoSHA224(message) }

    // BLAKE2s and BLAKE2sp (RAR5's file hash): one update, and 16 KiB updates (an extractor's chunks), whose digests
    // must match; and a 64-byte message, where the call and setup costs show.
    register("BLAKE2sp 1 MB: Bytes", hashFixture) { message in BLAKE2sp.hash(message.span.bytes) }
    register("BLAKE2sp 1 MB in 16 KiB updates: Bytes", hashFixture, check: { message, digest in
        sameDigest(digest, BLAKE2sp.hash(message.span.bytes))
    }) { message in
        var hash = BLAKE2sp()
        hashInPieces(message, of: 16 << 10) { hash.update($0) }
        return hash.finalize()
    }
    register("BLAKE2s 1 MB: Bytes", hashFixture) { message in BLAKE2s.hash(message.span.bytes) }
    register("BLAKE2s 1 MB in 16 KiB updates: Bytes", hashFixture, check: { message, digest in
        sameDigest(digest, BLAKE2s.hash(message.span.bytes))
    }) { message in
        var hash = BLAKE2s()
        hashInPieces(message, of: 16 << 10) { hash.update($0) }
        return hash.finalize()
    }
    let short = Lazy { (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 31) } }
    register("BLAKE2sp 64 B: Bytes", short) { message in BLAKE2sp.hash(message.span.bytes) }
    register("BLAKE2s 64 B: Bytes", short) { message in BLAKE2s.hash(message.span.bytes) }

    let fixture = signingFixture
    register("ECDSA sign P-256: Bytes", fixture, check: { f, signature in
        f.key256.publicKey.isValidSignature(signature, for: f.message.span.bytes)
    }) { f in f.key256.signature(for: f.message.span.bytes) }
    register("ECDSA sign P-256, RFC 6979 from a SHA-256 digest: Bytes", fixture, check: { f, signature in
        f.key256.publicKey.isValidSignature(signature, digest: f.digest256.span.bytes)
    }) { f in f.key256.signature(digest: f.digest256.span.bytes, hashedWith: BytesCrypto.SHA256.self) }
    register("ECDSA sign P-256: CryptoKit", fixture) { f in try f.theirs256.signature(for: f.data) }
    register("ECDSA sign P-384: Bytes", fixture, check: { f, signature in
        f.key384.publicKey.isValidSignature(signature, for: f.message.span.bytes)
    }) { f in f.key384.signature(for: f.message.span.bytes) }
    register("ECDSA sign P-384: CryptoKit", fixture) { f in try f.theirs384.signature(for: f.data) }

    let pss = RSA.PSSParameters(digestAlgorithm: .sha256)
    register("RSA-PSS verify 2048 SHA-256: Bytes", fixture, check: { $1 }) { f in
        f.rsaKey.isValidPSSSignature(f.pssSignature.span.bytes, for: f.message.span.bytes, parameters: pss)
    }
    register("RSA-PSS verify 2048 SHA-256: Security", fixture, check: { $1 }) { f in
        SecKeyVerifySignature(f.rsaPublicKey, .rsaSignatureMessagePSSSHA256, f.data as CFData, f.pssSignatureData as CFData, nil)
    }
}

/// The allocation gates' crypto workloads: signing and PSS verification allocate nothing.
func cryptoAllocationWorkloads() -> [(name: String, run: () -> Void)] { [
    ("ECDSA_sign_P256_and_P384", {
        let f = signingFixture.value
        blackHole(f.key256.signature(for: f.message.span.bytes))
        blackHole(f.key384.signature(for: f.message.span.bytes))
        blackHole(f.key256.signature(digest: f.digest256.span.bytes, hashedWith: BytesCrypto.SHA256.self))
    }),
    ("RSA-PSS_verify_2048", {
        let f = signingFixture.value
        blackHole(f.rsaKey.isValidPSSSignature(f.pssSignature.span.bytes, for: f.message.span.bytes, parameters: RSA.PSSParameters(digestAlgorithm: .sha256)))
    }),
] }
#else
// The rows compare with CryptoKit, Security, and CommonCrypto, and the fixture's RSA key comes from Security: only on
// Apple's platforms. Elsewhere (Linux) there are none of these rows.
func registerCryptoBenchmarks() {}
func cryptoAllocationWorkloads() -> [(name: String, run: () -> Void)] { [] }
#endif
