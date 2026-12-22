import Bytes
import BytesCrypto
import BytesTestSupport
import Crypto
import Testing

// MD5: RFC 1321's test suite, and CryptoKit's `Insecure.MD5` at every length through two blocks and on a large message
// in pieces.

@Suite struct MD5Tests {
    func digest(_ bytes: [UInt8]) -> [UInt8] {
        hashed(BytesCrypto.MD5.self, bytes, splits: [])
    }

    func cryptoKit(_ bytes: [UInt8]) -> [UInt8] {
        Array(Insecure.MD5.hash(data: bytes))
    }

    /// RFC 1321, appendix A.5.
    @Test func publishedVectors() {
        #expect(digest([]) == hex("d41d8cd98f00b204e9800998ecf8427e"))
        #expect(digest(Array("a".utf8)) == hex("0cc175b9c0f1b6a831c399e269772661"))
        #expect(digest(Array("abc".utf8)) == hex("900150983cd24fb0d6963f7d28e17f72"))
        #expect(digest(Array("message digest".utf8)) == hex("f96b697d7cb7938d525a2f31aaf161d0"))
        #expect(digest(Array("abcdefghijklmnopqrstuvwxyz".utf8)) == hex("c3fcd3d76192e4007dfb496cca67e13b"))
        #expect(digest(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8))
            == hex("d174ab98d277d9f5a5611c2c9f419d9f"))
        #expect(digest(Array(String(repeating: "1234567890", count: 8).utf8)) == hex("57edf4a22be3c955ac49da2e2107b67a"))
        #expect(BytesCrypto.MD5.hash(Array("abc".utf8).span.bytes).array == hex("900150983cd24fb0d6963f7d28e17f72"))
    }

    /// Every length through two blocks and a bit: the length field in the last block or one more.
    @Test func matchesCryptoKitAtEveryLength() {
        var rng = SplitMix64(seed: 5)
        let bytes = rng.bytes(200)
        for length in 0...200 {
            let message = Array(bytes.prefix(length))
            #expect(digest(message) == cryptoKit(message), "\(length) bytes")
        }
    }

    /// Messages starting at odd offsets in their buffer (the blocks' words read unaligned), at every length through two
    /// blocks and a bit, in one update and in two.
    @Test func matchesCryptoKitAtOddOffsets() {
        var rng = SplitMix64(seed: 7)
        let bytes = rng.bytes(208)
        for offset in [1, 3, 5, 7] {
            for length in 0...200 {
                let span = bytes.span.bytes.extracting(offset..<(offset + length))
                let expected = cryptoKit(Array(bytes[offset..<(offset + length)]))
                #expect(BytesCrypto.MD5.hash(span).array == expected, "offset \(offset), \(length) bytes")
                var hash = BytesCrypto.MD5()
                hash.update(span.extracting(first: length / 3))
                hash.update(span.extracting(droppingFirst: length / 3))
                #expect(hash.finalize().array == expected, "offset \(offset), \(length) bytes in two")
            }
        }
    }

    @Test func matchesCryptoKitOnALargeMessageInPieces() {
        var rng = SplitMix64(seed: 6)
        let bytes = rng.bytes((1 << 20) + 77)
        let expected = cryptoKit(bytes)
        for splits in [[], [1], [63, 64 * 1000 + 3], [bytes.count / 2], [bytes.count - 1]] {
            #expect(hashed(BytesCrypto.MD5.self, bytes, splits: splits) == expected, "split at \(splits)")
        }
    }
}
