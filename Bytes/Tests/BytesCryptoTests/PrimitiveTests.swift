import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Crypto
import Foundation
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// SHA-1, SHA-256, HMAC, HKDF, PBKDF2, and AES: published test vectors, then differential tests against CryptoKit
// and CommonCrypto over many lengths and split points. The hardware and portable block functions are also
// compared with each other directly, so a `Portable` build isn't the only check of the portable code.

// CryptoKit has types of these names too: in this module, unqualified, they're BytesCrypto's.
typealias HashFunction = BytesCrypto.HashFunction
typealias SHA256 = BytesCrypto.SHA256
typealias HMAC<H: BytesCrypto.HashFunction> = BytesCrypto.HMAC<H>
typealias HKDF<H: BytesCrypto.HashFunction> = BytesCrypto.HKDF<H>

extension InlineArray where Element == UInt8 {
    var array: [UInt8] { (0..<count).map { self[$0] } }
}

/// `bytes` hashed in pieces split at `splits`.
func hashed<H: HashFunction>(_ type: H.Type, _ bytes: [UInt8], splits: [Int]) -> [UInt8] {
    var hash = H()
    var start = 0
    for split in splits + [bytes.count] where split >= start && split <= bytes.count {
        hash.update(bytes.span.bytes.extracting(start..<split))
        start = split
    }
    var digest = [UInt8](repeating: 0, count: H.digestByteCount)
    var span = digest.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    hash.finalize(into: &raw)
    return digest
}

@Suite struct HashTests {
    @Test func publishedVectors() {
        let abc = Array("abc".utf8)
        #expect(SHA1.hash(abc.span.bytes).array == hex("a9993e364706816aba3e25717850c26c9cd0d89d"))
        #expect(SHA1.hash([UInt8]().span.bytes).array == hex("da39a3ee5e6b4b0d3255bfef95601890afd80709"))
        #expect(SHA256.hash(abc.span.bytes).array == hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        let million = [UInt8](repeating: 0x61, count: 1_000_000)
        #expect(SHA1.hash(million.span.bytes).array == hex("34aa973cd4c4daa4f61eeb2bdbad27316534016f"))
        #expect(SHA256.hash(million.span.bytes).array == hex("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"))
    }

    /// The padding after every length of the message's last block, over what an earlier block left in the buffer: a first
    /// piece fills part of a block and the second completes it, all of nonzero bytes that must not reach the last block.
    @Test func paddingOverAnEarlierBlock() {
        for tail in 0..<128 {
            let bytes = [UInt8](repeating: 0xFF, count: 128 + tail), splits = [100, 128]
            #expect(hashed(SHA1.self, bytes, splits: splits) == Array(Insecure.SHA1.hash(data: bytes)), "SHA-1, \(tail) bytes after a block")
            #expect(hashed(SHA256.self, bytes, splits: splits) == Array(Crypto.SHA256.hash(data: bytes)), "SHA-256, \(tail) bytes after a block")
            #expect(hashed(BytesCrypto.SHA512.self, bytes, splits: splits) == Array(Crypto.SHA512.hash(data: bytes)), "SHA-512, \(tail) bytes after a block")
            #expect(hashed(MD5.self, bytes, splits: splits) == Array(Insecure.MD5.hash(data: bytes)), "MD5, \(tail) bytes after a block")
        }
    }

    @Test(arguments: [0, 1, 55, 56, 63, 64, 65, 119, 120, 127, 128, 129, 1000, 4097])
    func matchesCryptoKit(length: Int) {
        var rng = SplitMix64(seed: UInt64(length))
        let bytes = rng.bytes(length)
        let sha1 = Array(Insecure.SHA1.hash(data: bytes))
        let sha256 = Array(Crypto.SHA256.hash(data: bytes))
        let sha384 = Array(Crypto.SHA384.hash(data: bytes))
        let sha512 = Array(Crypto.SHA512.hash(data: bytes))
        for splits in [[], [1], [63], [64, 65], [127, 128], [length / 3, 2 * length / 3]] {
            #expect(hashed(SHA1.self, bytes, splits: splits) == sha1, "SHA-1, \(length) bytes, split at \(splits)")
            #expect(hashed(SHA256.self, bytes, splits: splits) == sha256, "SHA-256, \(length) bytes, split at \(splits)")
            #expect(hashed(BytesCrypto.SHA384.self, bytes, splits: splits) == sha384, "SHA-384, \(length) bytes, split at \(splits)")
            #expect(hashed(BytesCrypto.SHA512.self, bytes, splits: splits) == sha512, "SHA-512, \(length) bytes, split at \(splits)")
        }
    }

    @Test func portableBlockFunctionsMatch() {
        var rng = SplitMix64(seed: 9)
        let blocks = rng.bytes(64 * 33)
        var hardware1 = SHA1().state, portable1 = SHA1().state
        SHA1.compress(&hardware1, blocks: blocks.span.bytes)
        SHA1.compressPortably(&portable1, blocks: blocks.span.bytes)
        #expect(hardware1 == portable1)
        var hardware256 = SHA256().state, portable256 = SHA256().state
        SHA256.compress(&hardware256, blocks: blocks.span.bytes)
        SHA256.compressPortably(&portable256, blocks: blocks.span.bytes)
        #expect(hardware256 == portable256)
    }

    /// W[64]…W[79] against the schedule written out from FIPS 180-4 (80 words, no ring), for edge blocks and random
    /// ones; the portable form too where the hardware one is the default.
    @Test func sha1ScheduleTail() {
        var rng = SplitMix64(seed: 29)
        var blocks: [[UInt8]] = [[UInt8](repeating: 0, count: 64), [UInt8](repeating: 0xFF, count: 64),
                                 (0..<64).map(UInt8.init)]
        for _ in 0..<64 { blocks.append(rng.bytes(64)) }
        for block in blocks {
            var w = (0..<16).map { index in
                (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(block[index * 4 + $1]) }
            }
            for t in 16..<80 {
                let mixed = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]
                w.append(mixed << 1 | mixed >> 31)
            }
            let expected = InlineArray<16, UInt32> { w[64 + $0] }
            let chunk = InlineArray<64, UInt8> { block[$0] }
            #expect(SHA1.scheduleTail(of: block.span.bytes) == expected)
            #expect(SHA1.scheduleTailPortably(chunk) == expected)
        }
        // From a block inside a longer buffer (RAR's case: the password buffer at an offset).
        let long = rng.bytes(64 * 3 + 7)
        let inner = Array(long[71..<135])
        #expect(SHA1.scheduleTail(of: long.span.bytes.extracting(71..<135)) == SHA1.scheduleTail(of: inner.span.bytes))
    }

    /// UTF-16 and UTF-16LE passwords: BMP characters, a pair past the BMP, and a limit that cuts one (dropped whole).
    @Test func passwordEncoding() {
        #expect(PasswordEncoding.utf16LittleEndian("") == [])
        #expect(PasswordEncoding.utf16LittleEndian("aé") == [0x61, 0, 0xE9, 0])
        // U+1F600: D83D DE00.
        #expect(PasswordEncoding.utf16LittleEndian("a😀") == [0x61, 0, 0x3D, 0xD8, 0x00, 0xDE])
        #expect(PasswordEncoding.utf16Units("a😀b", maximumUnitCount: 3) == [0x61, 0xD83D, 0xDE00])
        #expect(PasswordEncoding.utf16Units("a😀b", maximumUnitCount: 2) == [0x61])
        #expect(PasswordEncoding.utf16Units("a😀b", maximumUnitCount: 1) == [0x61])
        #expect(PasswordEncoding.utf16Units("a😀b", maximumUnitCount: 0) == [])
        #expect(PasswordEncoding.utf16LittleEndian("a😀b", maximumUnitCount: 2) == [0x61, 0])
        // RAR's 127: a pair at units 126–127 is dropped whole; one ending at 127 stays.
        let cut = String(repeating: "x", count: 126) + "😀"
        #expect(PasswordEncoding.utf16Units(cut, maximumUnitCount: 127).count == 126)
        let whole = String(repeating: "x", count: 125) + "😀"
        #expect(PasswordEncoding.utf16Units(whole, maximumUnitCount: 127).count == 127)
        let long = String(repeating: "é", count: 200)
        #expect(PasswordEncoding.utf16LittleEndian(long, maximumUnitCount: 127).count == 254)
        #expect(PasswordEncoding.utf16LittleEndian(long).count == 400)
    }
}

extension InlineArray: @retroactive Equatable where Element: Equatable {
    public static func ==(lhs: Self, rhs: Self) -> Bool { (0..<count).allSatisfy { lhs[$0] == rhs[$0] } }
}

@Suite struct KeyDerivationTests {
    @Test(arguments: [0, 1, 20, 63, 64, 65, 200])
    func hmacMatchesCryptoKit(keyLength: Int) {
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 100)
        let key = rng.bytes(keyLength)
        let message = rng.bytes(300)
        var sha1 = HMAC<SHA1>(key: key.span.bytes)
        sha1.update(message.span.bytes.extracting(0..<100))
        sha1.update(message.span.bytes.extracting(100...))
        #expect(sha1.finalize() == Array(Crypto.HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key))))
        var sha256 = HMAC<SHA256>(key: key.span.bytes)
        sha256.update(message.span.bytes)
        #expect(sha256.finalize() == Array(Crypto.HMAC<Crypto.SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))))
        var sha384 = HMAC<BytesCrypto.SHA384>(key: key.span.bytes)
        sha384.update(message.span.bytes)
        #expect(sha384.finalize() == Array(Crypto.HMAC<Crypto.SHA384>.authenticationCode(for: message, using: SymmetricKey(data: key))))
    }

    static func derivePBKDF2(_ password: [UInt8], _ salt: [UInt8], _ iterations: Int, _ count: Int) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: count)
        var span = key.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        PBKDF2.deriveKey(SHA1.self, password: password.span.bytes, salt: salt.span.bytes, iterations: iterations, into: &raw)
        return key
    }

    /// RFC 6070's PBKDF2-HMAC-SHA1 vectors.
    @Test func pbkdf2() {
        let derive = Self.derivePBKDF2
        #expect(derive(Array("password".utf8), Array("salt".utf8), 1, 20) == hex("0c60c80f961f0e71f3a9b524af6012062fe037a6"))
        #expect(derive(Array("password".utf8), Array("salt".utf8), 4096, 20) == hex("4b007901b765489abead49d926f721d065a429c1"))
        #expect(derive(Array("passwordPASSWORDpassword".utf8), Array("saltSALTsaltSALTsaltSALTsaltSALTsalt".utf8), 4096, 25)
            == hex("3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038"))
    }

    /// PBKDF2-HMAC-SHA1 against CommonCrypto for WinZip's sizes.
    @Test(.appleReference("CommonCrypto's PBKDF2"))
    func pbkdf2MatchesCommonCrypto() {
        #if canImport(CommonCrypto)
        let derive = Self.derivePBKDF2
        var rng = SplitMix64(seed: 7)
        for (keyBits, password) in [(128, "secret"), (192, "a longer pass phrase"), (256, "")] {
            let salt = rng.bytes(keyBits / 16)
            let count = 2 * keyBits / 8 + 2
            var expected = [UInt8](repeating: 0, count: count)
            let utf8 = Array(password.utf8)
            // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
            let status = utf8.withUnsafeBytes { p in salt.withUnsafeBytes { s in expected.withUnsafeMutableBytes { e in
                unsafe CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress?.assumingMemoryBound(to: CChar.self), p.count,
                                            s.baseAddress?.assumingMemoryBound(to: UInt8.self), s.count,
                                            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1000,
                                            e.baseAddress?.assumingMemoryBound(to: UInt8.self), e.count)
            } } }
            #expect(status == kCCSuccess)
            #expect(derive(utf8, salt, 1000, count) == expected, "\(keyBits)-bit")
        }
        #endif
    }

    /// RFC 5869's first test case.
    @Test func hkdf() {
        let ikm = [UInt8](repeating: 0x0B, count: 22)
        let salt = hex("000102030405060708090a0b0c")
        let info = hex("f0f1f2f3f4f5f6f7f8f9")
        var prk = [UInt8](repeating: 0, count: 32)
        var prkSpan = prk.mutableSpan
        var prkRaw = MutableRawSpan(mutating: &prkSpan)
        HKDF<SHA256>.extract(salt: salt.span.bytes, inputKeyMaterial: ikm.span.bytes, into: &prkRaw)
        #expect(prk == hex("077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"))
        var okm = [UInt8](repeating: 0, count: 42)
        var okmSpan = okm.mutableSpan
        var okmRaw = MutableRawSpan(mutating: &okmSpan)
        HKDF<SHA256>.expand(pseudorandomKey: prk.span.bytes, info: info.span.bytes, into: &okmRaw)
        #expect(okm == hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"))
    }
}

@Suite struct AESTests {
    /// FIPS 197, appendix C.
    @Test func publishedVectors() {
        let plaintext = hex("00112233445566778899aabbccddeeff")
        let block = SIMD16<UInt8>((0..<16).map { plaintext[$0] })
        for (key, expected) in [
            ("000102030405060708090a0b0c0d0e0f", "69c4e0d86a7b0430d8cdb78070b4c55a"),
            ("000102030405060708090a0b0c0d0e0f1011121314151617", "dda97ca4864cdfe06eaf70a0ec0d7191"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "8ea2b7ca516745bfeafc49904b496089"),
        ] {
            let aes = AES(key: hex(key).span.bytes)
            let ciphertext = aes.encrypt(block)
            #expect((0..<16).map { ciphertext[$0] } == hex(expected), "\(key.count * 4)-bit key")
            let portable = aes.encryptPortably(block)
            #expect((0..<16).map { portable[$0] } == hex(expected), "\(key.count * 4)-bit key, portable")
            // The bitsliced cipher, the block in each of its four positions.
            for position in 0..<4 {
                var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                blocks[position] = block
                aes.encryptBitsliced(&blocks)
                #expect((0..<16).map { blocks[position][$0] } == hex(expected), "\(key.count * 4)-bit key, bitsliced, block \(position)")
            }
        }
    }

    /// The bitsliced cipher against the field-arithmetic one: random keys of each size, four random blocks at a time.
    @Test func bitslicedMatchesPortable() {
        var rng = SplitMix64(seed: 0x6274_736C)
        for keyLength in [16, 24, 32] {
            for _ in 0..<50 {
                let aes = AES(key: rng.bytes(keyLength).span.bytes)
                var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                var expected: [SIMD16<UInt8>] = []
                for index in 0..<4 {
                    let bytes = rng.bytes(16)
                    blocks[index] = SIMD16((0..<16).map { bytes[$0] })
                    expected.append(aes.encryptPortably(blocks[index]))
                }
                aes.encryptBitsliced(&blocks)
                for index in 0..<4 {
                    #expect(blocks[index] == expected[index], "\(keyLength * 8)-bit key, block \(index)")
                }
            }
        }
    }

    /// CommonCrypto's AES-ECB of each counter block, as the reference for both counter layouts. Where there's no
    /// CommonCrypto (Linux), the field-arithmetic cipher one block at a time (FIPS 197's vectors check it): not the
    /// batched counter mode under test.
    static func referenceKeystream(key: [UInt8], counterBlocks: [[UInt8]]) -> [UInt8] {
        #if !canImport(CommonCrypto)
        let aes = AES(key: key.span.bytes)
        return counterBlocks.flatMap { block in
            let encrypted = aes.encryptPortably(SIMD16<UInt8>(block))
            return (0..<16).map { encrypted[$0] }
        }
        #else
        let input = counterBlocks.flatMap(\.self)
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
        let status = key.withUnsafeBytes { k in input.withUnsafeBytes { i in output.withUnsafeMutableBytes { o in
            unsafe CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                           k.baseAddress, k.count, nil, i.baseAddress, i.count, o.baseAddress, o.count, &moved)
        } } }
        precondition(status == kCCSuccess)
        return output
        #endif
    }

    @Test(arguments: [16, 24, 32])
    func counterModeInPieces(keyLength: Int) {
        var rng = SplitMix64(seed: UInt64(keyLength))
        let key = rng.bytes(keyLength)
        let message = rng.bytes(1000)
        let aes = AES(key: key.span.bytes)
        let blockCount = (message.count + 15) / 16

        // WinZip: a 128-bit little-endian counter from 1.
        let wide = (0..<blockCount).map { index -> [UInt8] in
            (0..<16).map { byte in byte < 8 ? UInt8(truncatingIfNeeded: UInt64(index + 1) >> (8 * byte)) : 0 }
        }
        let wideStream = Self.referenceKeystream(key: key, counterBlocks: wide)
        // GCM: twelve fixed bytes, then a 32-bit big-endian counter from 2 (crossing a carry into byte 14).
        let start = rng.bytes(12) + [0, 0, 0xFF, 0xFE]
        let narrow = (0..<blockCount).map { index -> [UInt8] in
            let value = UInt32(0xFFFE) &+ UInt32(index)
            return Array(start.prefix(12)) + [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        let narrowStream = Self.referenceKeystream(key: key, counterBlocks: narrow)

        for splits in [[], [1], [15, 16, 17], [128, 129], [300, 777], Array(stride(from: 7, to: 1000, by: 7))] {
            for (stream, wideCounter) in [(wideStream, true), (narrowStream, false)] {
                var counter = wideCounter ? AES.Counter(littleEndianFrom: 1) : AES.Counter(bigEndian32BitCounterIn: start.span.bytes)
                var output = [UInt8](repeating: 0, count: message.count)
                var begin = 0
                for split in splits + [message.count] where split >= begin {
                    var span = output.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    var piece = raw._mutatingExtracting(begin..<split)
                    aes.counterMode(message.span.bytes.extracting(begin..<split), into: &piece, counter: &counter)
                    begin = split
                }
                let expected = (0..<message.count).map { message[$0] ^ stream[$0] }
                #expect(output == expected, "\(wideCounter ? "little-endian" : "big-endian") counter, split at \(splits.prefix(5))")
            }
        }
    }

    /// A counter's layout and start, modeled independently: the blocks it makes, in order.
    enum CounterModel {
        case littleEndian128(UInt64)
        case bigEndian64(prefix: [UInt8], low: UInt64)
        case bigEndian32(prefix: [UInt8], low: UInt32)

        func counter() -> BytesCrypto.AES.Counter {
            switch self {
            case let .littleEndian128(start): AES.Counter(littleEndianFrom: start)
            case let .bigEndian64(prefix, low): AES.Counter(bigEndian64BitCounterIn: (prefix + Self.bigEndian(low)).span.bytes)
            case let .bigEndian32(prefix, low): AES.Counter(bigEndian32BitCounterIn: (prefix + Self.bigEndian(low)).span.bytes)
            }
        }

        func block(_ index: Int) -> [UInt8] {
            switch self {
            case let .littleEndian128(start):
                let value = UInt128(start) &+ UInt128(index)
                return (0..<16).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
            case let .bigEndian64(prefix, low): return prefix + Self.bigEndian(low &+ UInt64(index))
            case let .bigEndian32(prefix, low): return prefix + Self.bigEndian(low &+ UInt32(truncatingIfNeeded: index))
            }
        }

        static func bigEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            (0..<(T.bitWidth / 8)).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
    }

    /// Counter mode against single blocks of `encrypt`, for each key size and counter layout: lengths around each
    /// batch (16-byte blocks, 8- and 12-block batches: 127–129, 191–193, 319–321, 383–385, 575–577), counters that
    /// carry or wrap inside a batch (the 12-block kernel counts block by block where the lowest byte wraps),
    /// in place and not, whole and in pieces.
    @Test(arguments: [16, 24, 32])
    func counterModeAtEveryBatchBoundaryAndCarry(keyLength: Int) {
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 1_212)
        let key = rng.bytes(keyLength)
        let aes = AES(key: key.span.bytes)
        let message = rng.bytes(4_099)
        let prefix8 = rng.bytes(8), prefix12 = rng.bytes(12)
        var models: [CounterModel] = [.littleEndian128(1), .bigEndian64(prefix: prefix8, low: 7), .bigEndian32(prefix: prefix12, low: 9)]
        for back in [17, 16, 15, 13, 9, 8, 7, 5, 1] {
            models.append(.littleEndian128(UInt64.max - UInt64(back)))
            models.append(.bigEndian64(prefix: prefix8, low: UInt64.max - UInt64(back)))
            models.append(.bigEndian32(prefix: prefix12, low: UInt32.max - UInt32(back)))
        }
        // Also every size of the tail's one pass (1, 2, 4, or 8 blocks) at its edges, alone and after a batch,
        // and 1,024 (a batch-sized tail of four blocks).
        let lengths = [
            0, 1, 15, 16, 17, 31, 32, 33, 47, 48, 49, 63, 64, 65, 97, 112, 113, 127, 128, 129, 191, 192, 193, 207, 208, 209,
            223, 224, 225, 255, 256, 257, 289, 305, 319, 320, 321, 383, 384, 385, 511, 512, 513, 575, 576, 577, 1_024, 4_099,
        ]
        for model in models {
            let stream = (0..<(message.count / 16 + 1)).flatMap { index in
                let block = aes.encrypt(SIMD16<UInt8>(model.block(index)))
                return (0..<16).map { block[$0] }
            }
            for length in lengths {
                let expected = (0..<length).map { message[$0] ^ stream[$0] }
                // Splits leave keystream pending into the next call, also inside a tail's pass.
                // 32 guard bytes after the output: a write past a piece's or the message's end shows (a piece's overrun
                // into the next piece would be overwritten by the next call; one past the last piece wouldn't).
                for splits in [[], [5, 200, 391], [3, 37, 230], [1, 18, 35]] {
                    var counter = model.counter()
                    var output = [UInt8](repeating: 0xA5, count: length + 32)
                    var begin = 0
                    for split in splits + [length] where split >= begin && split <= length {
                        var span = output.mutableSpan
                        var raw = MutableRawSpan(mutating: &span)
                        var piece = raw._mutatingExtracting(begin..<split)
                        aes.counterMode(message.span.bytes.extracting(begin..<split), into: &piece, counter: &counter)
                        begin = split
                    }
                    #expect(Array(output.prefix(length)) == expected, "\(model), \(length) bytes, split at \(splits)")
                    #expect(output.suffix(32).allSatisfy { $0 == 0xA5 }, "\(model), \(length) bytes: wrote past the end")
                }
                var inPlace = Array(message.prefix(length)) + [UInt8](repeating: 0xA5, count: 32)
                var counter = model.counter()
                var span = inPlace.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                var message = raw._mutatingExtracting(0..<length)
                aes.counterMode(&message, counter: &counter)
                #expect(Array(inPlace.prefix(length)) == expected, "\(model), \(length) bytes, in place")
                #expect(inPlace.suffix(32).allSatisfy { $0 == 0xA5 }, "\(model), \(length) bytes, in place: wrote past the end")
            }
        }
    }

    /// The 64-bit big-endian counter against CommonCrypto's own CTR mode, from IVs whose low 32 bits (a carry GCM's
    /// layout wouldn't make) and low 64 bits (a wrap with no carry further) are about to overflow, across batch
    /// boundaries and in pieces.
    @Test(.appleReference("CommonCrypto's CTR mode"), arguments: [16, 32])
    func bigEndianLowWordCounterMatchesCommonCrypto(keyLength: Int) {
        #if canImport(CommonCrypto)
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 77)
        let key = rng.bytes(keyLength)
        let message = rng.bytes(5_000)
        let aes = AES(key: key.span.bytes)
        let prefix = rng.bytes(8)
        for iv in [
            rng.bytes(16),
            prefix + [0x01, 0x02, 0x03, 0x04, 0xFF, 0xFF, 0xFF, 0xFD], // The low 32 bits wrap after 3 blocks.
            prefix + [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xF9], // The low 64 bits wrap mid-batch.
            [UInt8](repeating: 0xFF, count: 15) + [0xF0], // The whole block wraps to zero.
        ] {
            var expected = [UInt8](repeating: 0, count: message.count)
            var cryptor: CCCryptorRef?
            // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
            let created = key.withUnsafeBytes { k in iv.withUnsafeBytes { i in
                unsafe CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                               i.baseAddress, k.baseAddress, k.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            } }
            #expect(created == kCCSuccess)
            var moved = 0
            _ = message.withUnsafeBytes { m in expected.withUnsafeMutableBytes { o in
                unsafe CCCryptorUpdate(cryptor, m.baseAddress, m.count, o.baseAddress, o.count, &moved)
            } }
            unsafe CCCryptorRelease(cryptor)

            for splits in [[], [1], [129], [300, 777, 2_049]] {
                var counter = AES.Counter(bigEndian64BitCounterIn: iv.span.bytes)
                var output = [UInt8](repeating: 0, count: message.count)
                var begin = 0
                for split in splits + [message.count] where split >= begin {
                    var span = output.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    var piece = raw._mutatingExtracting(begin..<split)
                    aes.counterMode(message.span.bytes.extracting(begin..<split), into: &piece, counter: &counter)
                    begin = split
                }
                #expect(output == expected, "IV \(iv.suffix(8)), split at \(splits)")
            }
        }
        #endif
    }

    /// Random keys of each size against CommonCrypto's AES-ECB, the hardware cipher and the portable one: the key
    /// schedule (SubWord with `aese` on hardware builds, the arithmetic S-box on portable ones) for every key size.
    /// (Not elsewhere: `referenceKeystream`'s fallback shares the key schedule under test.)
    @Test(.appleReference("CommonCrypto's AES"))
    func keyScheduleMatchesCommonCrypto() {
        #if canImport(CommonCrypto)
        var rng = SplitMix64(seed: 0x5B0D)
        for keyLength in [16, 24, 32] {
            for _ in 0..<100 {
                let key = rng.bytes(keyLength), block = rng.bytes(16)
                let aes = AES(key: key.span.bytes)
                let expected = Self.referenceKeystream(key: key, counterBlocks: [block])
                let ciphertext = aes.encrypt(SIMD16<UInt8>(block))
                #expect((0..<16).map { ciphertext[$0] } == expected, "\(keyLength * 8)-bit key")
                let portable = aes.encryptPortably(SIMD16<UInt8>(block))
                #expect((0..<16).map { portable[$0] } == expected, "\(keyLength * 8)-bit key, portable")
            }
        }
        #endif
    }

    /// Two calls whose first leaves every amount of keystream pending (0–15 bytes, after 0–2 whole blocks), and a
    /// second of every length from 0 to 33 that uses some, all, or more than the pending bytes; then a third with the
    /// rest. In place and not, both counter layouts, both key sizes; no call writes past its piece.
    @Test(arguments: [16, 32])
    func counterModePendingKeystreamAtEveryLength(keyLength: Int) {
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 0x9E4D)
        let key = rng.bytes(keyLength)
        let aes = AES(key: key.span.bytes)
        let message = rng.bytes(200)
        let prefix12 = rng.bytes(12)
        for model in [CounterModel.littleEndian128(3), .bigEndian32(prefix: prefix12, low: UInt32.max - 1)] {
            let stream = (0..<(message.count / 16 + 1)).flatMap { index in
                let block = aes.encrypt(SIMD16<UInt8>(model.block(index)))
                return (0..<16).map { block[$0] }
            }
            let expected = (0..<message.count).map { message[$0] ^ stream[$0] }
            for first in 0...33 {
                for second in 0...33 {
                    let pieces = [0..<first, first..<(first + second), (first + second)..<message.count]
                    for inPlace in [false, true] {
                        var counter = model.counter()
                        var output = inPlace ? message : [UInt8](repeating: 0xA5, count: message.count)
                        for piece in pieces {
                            let after = Array(output[piece.upperBound...])
                            var span = output.mutableSpan
                            var raw = MutableRawSpan(mutating: &span)
                            var target = raw._mutatingExtracting(piece)
                            if inPlace {
                                aes.counterMode(&target, counter: &counter)
                            } else {
                                aes.counterMode(message.span.bytes.extracting(piece), into: &target, counter: &counter)
                            }
                            #expect(Array(output[piece.upperBound...]) == after, "\(model), pieces \(first), \(second): wrote past \(piece)")
                        }
                        #expect(output == expected, "\(model), pieces \(first), \(second)\(inPlace ? ", in place" : "")")
                    }
                }
            }
        }
    }
}
