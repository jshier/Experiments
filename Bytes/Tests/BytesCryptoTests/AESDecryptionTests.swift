import Bytes
import BytesCrypto
import BytesTestSupport
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// AES decryption and CBC: FIPS 197's and SP 800-38A's vectors, CommonCrypto's CBC over every block count in pieces,
// in place and not, Wycheproof's CBC vectors, and the bitsliced inverse cipher against the forward ones (it runs in
// every build here, so the default build checks the portable builds' decryption too).

@Suite struct AESDecryptionTests {
    /// SIMD16 from 16 bytes.
    static func block(_ bytes: [UInt8]) -> SIMD16<UInt8> { SIMD16(bytes) }

    static func bytes(_ block: SIMD16<UInt8>) -> [UInt8] { (0..<16).map { block[$0] } }

    /// CommonCrypto's AES-CBC decryption without padding. Where there's no CommonCrypto (Linux), CBC written out over
    /// the single-block inverse cipher (which `publishedBlockVectors` checks against FIPS 197): not the batched
    /// decryptor under test.
    static func reference(key: [UInt8], iv: [UInt8], _ ciphertext: [UInt8]) -> [UInt8] {
        #if !canImport(CommonCrypto)
        let aes = AES(key: key.span.bytes)
        var previous = block(iv), output: [UInt8] = []
        for start in stride(from: 0, to: ciphertext.count, by: 16) {
            let encrypted = block(Array(ciphertext[start..<start + 16]))
            output += bytes(aes.decrypt(encrypted) ^ previous)
            previous = encrypted
        }
        return output
        #else
        var output = [UInt8](repeating: 0, count: ciphertext.count)
        var moved = 0
        // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
        let status = key.withUnsafeBytes { k in iv.withUnsafeBytes { v in ciphertext.withUnsafeBytes { i in
            output.withUnsafeMutableBytes { o in
                unsafe CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, k.baseAddress, k.count, v.baseAddress,
                               i.baseAddress, i.count, o.baseAddress, o.count, &moved)
            }
        } } }
        precondition(status == kCCSuccess && moved == ciphertext.count)
        return output
        #endif
    }

    /// Decrypts `ciphertext` in pieces cut at `cuts` (block offsets), in place or not.
    static func decrypt(_ decryptor: inout AES.CBCDecryptor, _ ciphertext: [UInt8], cuts: [Int], inPlace: Bool) -> [UInt8] {
        var output: [UInt8] = []
        let bounds = [0] + cuts.map { $0 * 16 } + [ciphertext.count]
        for index in 0..<(bounds.count - 1) {
            var piece = Array(ciphertext[bounds[index]..<bounds[index + 1]])
            if inPlace {
                var span = piece.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                decryptor.decrypt(&raw)
                output += piece
            } else {
                var plaintext = [UInt8](repeating: 0xEE, count: piece.count + 16)
                var span = plaintext.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                decryptor.decrypt(piece.span.bytes, into: &raw)
                #expect(plaintext[piece.count...].allSatisfy { $0 == 0xEE }, "wrote past the input's length")
                output += plaintext[..<piece.count]
            }
        }
        return output
    }

    /// FIPS 197, appendix C: the inverse cipher with the instructions (or the bitsliced one in the portable builds),
    /// and the bitsliced one with the block in each of its four positions.
    @Test func publishedBlockVectors() {
        let plaintext = hex("00112233445566778899aabbccddeeff")
        for (key, ciphertext) in [
            ("000102030405060708090a0b0c0d0e0f", "69c4e0d86a7b0430d8cdb78070b4c55a"),
            ("000102030405060708090a0b0c0d0e0f1011121314151617", "dda97ca4864cdfe06eaf70a0ec0d7191"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "8ea2b7ca516745bfeafc49904b496089"),
        ] {
            let aes = AES(key: hex(key).span.bytes)
            #expect(Self.bytes(aes.decrypt(Self.block(hex(ciphertext)))) == plaintext, "\(key.count * 4)-bit key")
            for position in 0..<4 {
                var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                blocks[position] = Self.block(hex(ciphertext))
                aes.decryptBitsliced(&blocks)
                #expect(Self.bytes(blocks[position]) == plaintext, "\(key.count * 4)-bit key, bitsliced, block \(position)")
            }
        }
    }

    /// Random keys and blocks: each decryption (single block, bitsliced four at a time) undoes the field-arithmetic
    /// encryption.
    @Test func inversesMatchForwardCipher() {
        var rng = SplitMix64(seed: 0xDEC0)
        for keyLength in [16, 24, 32] {
            for _ in 0..<50 {
                let aes = AES(key: rng.bytes(keyLength).span.bytes)
                var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                var expected: [SIMD16<UInt8>] = []
                for index in 0..<4 {
                    let plaintext = Self.block(rng.bytes(16))
                    expected.append(plaintext)
                    blocks[index] = aes.encryptPortably(plaintext)
                    #expect(aes.decrypt(blocks[index]) == plaintext, "\(keyLength * 8)-bit key")
                }
                aes.decryptBitsliced(&blocks)
                for index in 0..<4 {
                    #expect(blocks[index] == expected[index], "\(keyLength * 8)-bit key, bitsliced block \(index)")
                }
            }
        }
    }

    /// NIST SP 800-38A, F.2.2, F.2.4, F.2.6: CBC-AES128, -AES192, and -AES256 decryption.
    @Test func sp800_38aVectors() {
        let iv = hex("000102030405060708090a0b0c0d0e0f")
        let plaintext = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
            + "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")
        for (key, ciphertext) in [
            ("2b7e151628aed2a6abf7158809cf4f3c",
             "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b273bed6b8e3c1743b7116e69e222295163ff1caa1681fac09120eca307586e1a7"),
            ("8e73b0f7da0e6452c810f32b809079e562f8ead2522c6b7b",
             "4f021db243bc633d7178183a9fa071e8b4d9ada9ad7dedf4e5e738763f69145a571b242012fb7ae07fa9baac3df102e008b0e27988598881d920a9e64f5615cd"),
            ("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4",
             "f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d39f23369a9d9bacfa530e26304231461b2eb05e2c39be9fcda6c19078c6a9d1b"),
        ] {
            let ciphertext = hex(ciphertext)
            for cuts in [[], [1], [2], [3], [1, 2, 3]] {
                var decryptor = AES.CBCDecryptor(key: hex(key).span.bytes, iv: iv.span.bytes)
                #expect(Self.decrypt(&decryptor, ciphertext, cuts: cuts, inPlace: false) == plaintext, "\(key.count * 4)-bit key, cut at \(cuts)")
                #expect(Self.bytes(decryptor.iv) == Array(ciphertext[48...]), "the last ciphertext block chains")
            }
        }
    }

    /// Every block count from 0 to 41 (the eight-block batches, their remainders, and several batches), against
    /// CommonCrypto, one piece and cut in two at every block, in place and not, each key size.
    @Test(arguments: [16, 24, 32])
    func matchesCommonCryptoInPieces(keyLength: Int) {
        var rng = SplitMix64(seed: 0xCBC &+ UInt64(keyLength))
        for blockCount in 0...41 {
            let key = rng.bytes(keyLength), iv = rng.bytes(16)
            let ciphertext = rng.bytes(16 * blockCount)
            let expected = Self.reference(key: key, iv: iv, ciphertext)
            let aes = AES(key: key.span.bytes)
            for cut in 0...blockCount {
                for inPlace in [false, true] {
                    var decryptor = AES.CBCDecryptor(aes, iv: iv.span.bytes)
                    let cuts = cut == 0 ? [] : [cut]
                    #expect(Self.decrypt(&decryptor, ciphertext, cuts: cuts, inPlace: inPlace) == expected,
                            "\(blockCount) blocks, cut at \(cut), in place \(inPlace)")
                    #expect(Self.bytes(decryptor.iv) == (blockCount == 0 ? iv : Array(ciphertext.suffix(16))))
                }
            }
        }
    }

    /// A megabyte in pieces of varied lengths, and the same through the SIMD16 initializer: CommonCrypto's result.
    @Test func longMessage() {
        var rng = SplitMix64(seed: 0x10_0000)
        let key = rng.bytes(32), iv = rng.bytes(16)
        let ciphertext = rng.bytes(1 << 20)
        let expected = Self.reference(key: key, iv: iv, ciphertext)
        var cuts: [Int] = []
        var at = 0
        while true {
            at += Int(rng.next() % 300) + 1
            guard at < ciphertext.count / 16 else { break }
            cuts.append(at)
        }
        var decryptor = AES.CBCDecryptor(key: key.span.bytes, iv: Self.block(iv))
        #expect(Self.decrypt(&decryptor, ciphertext, cuts: cuts, inPlace: true) == expected)
    }

    /// `reset(iv:)` restarts the chain with the same keys: a fresh decryptor's result, through both overloads.
    @Test func resetRestartsTheChain() {
        var rng = SplitMix64(seed: 0x5E5E)
        let key = rng.bytes(32), first = rng.bytes(16), second = rng.bytes(16)
        let ciphertext = rng.bytes(16 * 19)
        var decryptor = AES.CBCDecryptor(key: key.span.bytes, iv: first.span.bytes)
        #expect(Self.decrypt(&decryptor, ciphertext, cuts: [5], inPlace: false) == Self.reference(key: key, iv: first, ciphertext))
        decryptor.reset(iv: second.span.bytes)
        #expect(Self.bytes(decryptor.iv) == second)
        #expect(Self.decrypt(&decryptor, ciphertext, cuts: [], inPlace: true) == Self.reference(key: key, iv: second, ciphertext))
        decryptor.reset(iv: Self.block(first))
        #expect(Self.decrypt(&decryptor, ciphertext, cuts: [8, 16], inPlace: false) == Self.reference(key: key, iv: first, ciphertext))
    }

    /// Project Wycheproof's AES-CBC with PKCS #5 padding: every valid vector decrypts and unpads to its message, and
    /// every invalid one (all whole blocks: bad paddings, and an empty ciphertext) fails the padding check.
    @Test func wycheproofCBC() throws {
        struct Vectors: Decodable {
            struct Group: Decodable { let tests: [Vector] }
            struct Vector: Decodable {
                let tcId: Int
                let key, iv, msg, ct: String
                let result: String
            }

            let testGroups: [Group]
        }
        /// PKCS #5 padding removed, or nil when it isn't valid.
        func unpadded(_ bytes: [UInt8]) -> [UInt8]? {
            guard let last = bytes.last, last >= 1, last <= 16, Int(last) <= bytes.count,
                  bytes.suffix(Int(last)).allSatisfy({ $0 == last }) else { return nil }
            return Array(bytes.dropLast(Int(last)))
        }
        let vectors = try wycheproof("aes_cbc_pkcs5_test.json", as: Vectors.self)
        var count = 0
        for group in vectors.testGroups {
            for vector in group.tests {
                let ciphertext = hex(vector.ct)
                try #require(ciphertext.count % 16 == 0, "vector \(vector.tcId): whole blocks")
                var decryptor = AES.CBCDecryptor(key: hex(vector.key).span.bytes, iv: hex(vector.iv).span.bytes)
                let plaintext = Self.decrypt(&decryptor, ciphertext, cuts: [], inPlace: false)
                if vector.result == "valid" {
                    #expect(unpadded(plaintext) == hex(vector.msg), "vector \(vector.tcId)")
                } else {
                    #expect(unpadded(plaintext) == nil, "vector \(vector.tcId)")
                }
                count += 1
            }
        }
        #expect(count == 216)
    }

    /// A piece that isn't whole blocks, a short output, and an IV that isn't 16 bytes stop the process.
    @Test func preconditions() async {
        await #expect(processExitsWith: .failure) {
            var decryptor = AES.CBCDecryptor(key: [UInt8](repeating: 1, count: 16).span.bytes, iv: SIMD16<UInt8>())
            var bytes = [UInt8](repeating: 0, count: 17)
            var span = bytes.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            decryptor.decrypt(&raw)
        }
        await #expect(processExitsWith: .failure) {
            var decryptor = AES.CBCDecryptor(key: [UInt8](repeating: 1, count: 16).span.bytes, iv: SIMD16<UInt8>())
            let input = [UInt8](repeating: 0, count: 32)
            var output = [UInt8](repeating: 0, count: 16)
            var span = output.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            decryptor.decrypt(input.span.bytes, into: &raw)
        }
        await #expect(processExitsWith: .failure) {
            _ = AES.CBCDecryptor(key: [UInt8](repeating: 1, count: 16).span.bytes, iv: [UInt8](repeating: 0, count: 15).span.bytes)
        }
    }
}
