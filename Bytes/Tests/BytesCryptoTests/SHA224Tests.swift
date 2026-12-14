import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// SHA-224 (SHA-256's block function from other initial values): FIPS 180-4's examples, RFC 4231's HMAC vectors, and
// CommonCrypto (CryptoKit has no SHA-224) at every length through two blocks, on a large message in pieces, and for
// HMAC keys around the block size.

@Suite struct SHA224Tests {
    func digest(_ bytes: [UInt8]) -> [UInt8] {
        hashed(BytesCrypto.SHA224.self, bytes, splits: [])
    }

    #if canImport(CommonCrypto)
    func commonCrypto(_ bytes: [UInt8]) -> [UInt8] {
        var expected = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
        _ = bytes.withUnsafeBytes { b in
            expected.withUnsafeMutableBytes { e in
                unsafe CC_SHA224(b.baseAddress, CC_LONG(b.count), e.baseAddress?.assumingMemoryBound(to: UInt8.self))
            }
        }
        return expected
    }
    #endif

    @Test func publishedVectors() {
        #expect(digest([]) == hex("d14a028c2a3a2bc9476102bb288234c415a2b01f828ea62ac5b3e42f"))
        #expect(digest(Array("abc".utf8)) == hex("23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"))
        #expect(digest(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
            == hex("75388b16512776cc5dba5da1fd890150b0c6455cb4f58b1952522525"))
        #expect(digest([UInt8](repeating: 0x61, count: 1_000_000))
            == hex("20794655980c91d8bbb4c1ea97618a4bf03f42581948b2ee4ee7ad67"))
        #expect(BytesCrypto.SHA224.hash(Array("abc".utf8).span.bytes).array
            == hex("23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"))
    }

    /// Every length through two blocks and a bit: the length field in the last block or one more.
    @Test(.appleReference("CommonCrypto's SHA-224"))
    func matchesCommonCryptoAtEveryLength() {
        #if canImport(CommonCrypto)
        var rng = SplitMix64(seed: 224)
        let bytes = rng.bytes(200)
        for length in 0...200 {
            let message = Array(bytes.prefix(length))
            #expect(digest(message) == commonCrypto(message), "\(length) bytes")
        }
        #endif
    }

    @Test(.appleReference("CommonCrypto's SHA-224"))
    func matchesCommonCryptoOnALargeMessageInPieces() {
        #if canImport(CommonCrypto)
        var rng = SplitMix64(seed: 225)
        let bytes = rng.bytes((1 << 20) + 77)
        let expected = commonCrypto(bytes)
        for splits in [[], [1], [63, 64 * 1000 + 3], [bytes.count / 2], [bytes.count - 1]] {
            #expect(hashed(BytesCrypto.SHA224.self, bytes, splits: splits) == expected, "split at \(splits)")
        }
        #endif
    }

    /// RFC 4231's test cases 1 and 2.
    @Test func hmacVectors() {
        var mac = BytesCrypto.HMAC<BytesCrypto.SHA224>(key: [UInt8](repeating: 0x0B, count: 20).span.bytes)
        mac.update(Array("Hi There".utf8).span.bytes)
        #expect(mac.finalize() == hex("896fb1128abbdf196832107cd49df33f47b4b1169912ba4f53684b22"))
        var jefe = BytesCrypto.HMAC<BytesCrypto.SHA224>(key: Array("Jefe".utf8).span.bytes)
        jefe.update(Array("what do ya want for nothing?".utf8).span.bytes)
        #expect(jefe.finalize() == hex("a30e01098bc6dbbf45690f3a7e9e6d0f8bbea2a39e6148008fd05e44"))
    }

    /// HMAC-SHA224 against CommonCrypto, keys around the 64-byte block.
    @Test(.appleReference("CommonCrypto's HMAC"), arguments: [0, 1, 28, 63, 64, 65, 200])
    func hmacMatchesCommonCrypto(keyLength: Int) {
        #if canImport(CommonCrypto)
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 226)
        let key = rng.bytes(keyLength)
        let message = rng.bytes(1000)
        var mac = BytesCrypto.HMAC<BytesCrypto.SHA224>(key: key.span.bytes)
        mac.update(message.span.bytes)
        var expected = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
        key.withUnsafeBytes { k in
            message.withUnsafeBytes { m in
                expected.withUnsafeMutableBytes { e in
                    unsafe CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA224), k.baseAddress, k.count, m.baseAddress, m.count, e.baseAddress)
                }
            }
        }
        #expect(mac.finalize() == expected)
        #endif
    }
}
