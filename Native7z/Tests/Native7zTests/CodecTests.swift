import Bytes
import BytesCrypto
import BytesTestSupport
import Native7z
import Testing

/// The AES decryptor (proposed for BytesCrypto): FIPS 197's vector, CBC against BytesCrypto's encryption, and the
/// portable inverse cipher against the hardware one.
struct AESTests {
    static func block(_ hex: String) -> SIMD16<UInt8> {
        var block = SIMD16<UInt8>()
        let digits = Array(hex.utf8)
        for index in 0..<16 {
            block[index] = UInt8(String(decoding: digits[(2 * index)..<(2 * index + 2)], as: UTF8.self), radix: 16)!
        }
        return block
    }

    @Test
    func decryptsFIPS197() {
        // FIPS 197, C.1–C.3: one block with 128-, 192-, and 256-bit keys.
        let cases: [(key: Int, ciphertext: String)] = [
            (16, "69c4e0d86a7b0430d8cdb78070b4c55a"), (24, "dda97ca4864cdfe06eaf70a0ec0d7191"), (32, "8ea2b7ca516745bfeafc49904b496089"),
        ]
        let plaintext = Self.block("00112233445566778899aabbccddeeff")
        for (size, ciphertext) in cases {
            let key = (0..<size).map { UInt8($0) }
            let decryptor = AESDecryptor(key: key.span.bytes)
            #expect(decryptor.decrypt(Self.block(ciphertext)) == plaintext, "\(size * 8)-bit key")
            #expect(decryptor.decryptPortably(Self.block(ciphertext)) == plaintext, "\(size * 8)-bit key, portably")
        }
    }

    /// CBC over many lengths (the eight-block path and single blocks), against BytesCrypto's encryption chained by
    /// hand.
    @Test
    func decryptsCBC() {
        var random = SplitMix64(seed: 7)
        let key = (0..<32).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        let encryptor = AES(key: key.span.bytes)
        let decryptor = AESDecryptor(key: key.span.bytes)
        for blocks in [1, 2, 7, 8, 9, 16, 17, 40] {
            let iv = SIMD16<UInt8>(repeating: UInt8(blocks))
            var plaintext: [SIMD16<UInt8>] = []
            var ciphertext: [UInt8] = []
            var previous = iv
            for _ in 0..<blocks {
                var block = SIMD16<UInt8>()
                for lane in 0..<16 {
                    block[lane] = UInt8(truncatingIfNeeded: random.next())
                }
                plaintext.append(block)
                previous = encryptor.encrypt(block ^ previous)
                for lane in 0..<16 {
                    ciphertext.append(previous[lane])
                }
            }
            var output = [UInt8](repeating: 0, count: ciphertext.count)
            var chain = iv
            var span = output.mutableSpan
            var bytes = span.mutableBytes
            decryptor.decryptCBC(ciphertext.span.bytes, into: &bytes, iv: &chain)
            _ = consume bytes
            _ = consume span
            for index in 0..<blocks {
                var block = SIMD16<UInt8>()
                for lane in 0..<16 {
                    block[lane] = output[16 * index + lane]
                }
                #expect(block == plaintext[index], "\(blocks) blocks: block \(index)")
            }
            #expect(chain == previous)
        }
    }
}
