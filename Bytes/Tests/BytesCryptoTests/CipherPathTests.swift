import Bytes
import BytesCrypto
import BytesTestSupport
import Crypto
import Foundation
import Testing

/// Every path a message's length chooses in the ciphers (one pass, pairs of blocks, stitched batches, tails) against CryptoKit, or
/// against a slow reference written here: each length, not only the borders known today.
@Suite struct CipherPathTests {
    /// Seals `plaintext` at `offset` bytes into a buffer with guard bytes around it, checks it against CryptoKit's, that a forged tag leaves
    /// the ciphertext as it was, and that the right one gives the plaintext back.
    static func check(
        _ aead: some AEAD, _ plaintext: [UInt8], nonce: [UInt8], aad: [UInt8], offset: Int, expected: (ciphertext: Data, tag: Data), forgedBit: Int
    ) {
        let guards = [UInt8](repeating: 0xA5, count: 16)
        let label = "\(plaintext.count) bytes, \(aad.count) of AAD, \(offset) from alignment"
        let before = Array(guards.prefix(offset)), range = offset..<(offset + plaintext.count)
        var buffer = before + plaintext + guards
        var tag = [UInt8]()
        do {
            var span = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var message = raw._mutatingExtracting(range)
            let sealed = aead.seal(&message, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
            tag = (0..<16).map { sealed[$0] }
        }
        let sealed = before + [UInt8](expected.ciphertext) + guards
        #expect(tag == [UInt8](expected.tag), "Tag: \(label)")
        #expect(buffer == sealed, "Ciphertext: \(label)")

        var forged = tag
        forged[forgedBit / 8 % 16] ^= 1 << UInt8(forgedBit % 8)
        #expect(throws: BytesError.mismatch, "\(label)") {
            var span = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var message = raw._mutatingExtracting(range)
            try aead.open(&message, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: forged.span.bytes)
        }
        #expect(buffer == sealed, "After a forged tag: \(label)")
        #expect(throws: Never.self, "\(label)") {
            var span = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var message = raw._mutatingExtracting(range)
            try aead.open(&message, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
        }
        #expect(buffer == before + plaintext + guards, "Opened: \(label)")
    }

    /// ChaCha20-Poly1305: every length to 1,600 (two of the longest pass and what follows them), and some longer.
    @Test func chaCha20Poly1305AtEveryLength() throws {
        var rng = SplitMix64(seed: 0xCAC4)
        for length in Array(0...1600) + [2047, 2048, 2049, 4095, 4097, 16_385] {
            let key = rng.bytes(32), nonce = rng.bytes(12), aad = rng.bytes(length % 41), plaintext = rng.bytes(length)
            let reference = try ChaChaPoly.seal(
                Data(plaintext), using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: nonce), authenticating: Data(aad)
            )
            Self.check(
                ChaCha20Poly1305(key: key.span.bytes), plaintext, nonce: nonce, aad: aad, offset: length % 16,
                expected: (reference.ciphertext, reference.tag), forgedBit: length
            )
        }
    }

    /// The kernel for builds without `xar`, which the default build only compiles: the ciphertext the AEAD makes, and the tag Poly1305 gives it in one go.
    @Test func chaCha20WithoutXARMatches() {
        var rng = SplitMix64(seed: 0x05FA)
        for length in [0, 1, 15, 16, 63, 64, 255, 256, 257, 511, 512, 513, 1023, 1024, 1025, 1536, 1791, 2100, 4097] {
            let key = rng.bytes(32), nonce = rng.bytes(12), plaintext = rng.bytes(length)
            let words = key.span.bytes, nonceWords = nonce.span.bytes
            var keyWords = InlineArray<8, UInt32>(repeating: 0)
            for index in 0..<8 {
                keyWords[index] = UInt32(littleEndian: words.load(fromByteOffset: 4 * index, as: UInt32.self))
            }
            let nonceParts = (
                UInt32(littleEndian: nonceWords.load(fromByteOffset: 0, as: UInt32.self)),
                UInt32(littleEndian: nonceWords.load(fromByteOffset: 4, as: UInt32.self)),
                UInt32(littleEndian: nonceWords.load(fromByteOffset: 8, as: UInt32.self))
            )
            let start = Poly1305(rng.next(), rng.next(), rng.next(), rng.next())
            let sealed = bytesSeal(plaintext, key: key, nonce: nonce, aad: []).ciphertext
            var expected = start
            expected.authenticate(aad: RawSpan(), ciphertext: sealed.span.bytes)
            let expectedTag = expected.tag()
            for opening in [false, true] {
                var mac = start, message = opening ? sealed : plaintext
                do {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    if opening {
                        ChaCha20.open(&raw, key: keyWords, counter: 1, nonce: nonceParts, mac: &mac)
                    } else {
                        ChaCha20.seal(&raw, key: keyWords, counter: 1, nonce: nonceParts, mac: &mac)
                    }
                }
                mac.lengths(aad: 0, ciphertext: length)
                let tag = mac.tag()
                #expect(message == (opening ? plaintext : sealed), "\(length) bytes, opening: \(opening)")
                #expect((0..<16).allSatisfy { tag[$0] == expectedTag[$0] }, "Tag: \(length) bytes, opening: \(opening)")
            }
        }
    }

    /// AES-GCM: every message to 280 bytes with additional data on both sides of each choice (none, a block, what fits beside the message
    /// in one reduction, and what doesn't).
    @Test(arguments: [16, 24, 32])
    func aesGCMAtEveryLength(keyLength: Int) throws {
        var rng = SplitMix64(seed: UInt64(keyLength) &+ 0x6C3)
        let additional = [0, 1, 13, 16, 17, 32, 48, 63, 64, 65, 96, 112, 113, 128, 129, 300]
        for length in 0...280 {
            let key = rng.bytes(keyLength), nonce = rng.bytes(12), plaintext = rng.bytes(length)
            let aead = AESGCM(key: key.span.bytes)
            // All of them at the lengths with a short path, and one in turn past it.
            for aadLength in length <= 128 && length % 16 < 2 ? additional : [additional[length % additional.count]] {
                let aad = rng.bytes(aadLength)
                let reference = try Crypto.AES.GCM.seal(
                    Data(plaintext), using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: Data(aad)
                )
                Self.check(
                    aead, plaintext, nonce: nonce, aad: aad, offset: length % 16, expected: (reference.ciphertext, reference.tag),
                    forgedBit: length &+ aadLength
                )
            }
        }
    }

    /// QUIC's masks (RFC 9001, 5.4.3 and 5.4.4) against the field-arithmetic AES and a ChaCha20 block written as RFC 8439, 2.3 has it. (The document's own
    /// vectors are BytesQUICTests'.)
    @Test func headerProtectionMatchesReferences() {
        var rng = SplitMix64(seed: 0x9001)
        for _ in 0..<200 {
            let sample = rng.bytes(16)
            for (suite, keyLength) in [(TLSCipherSuite.aes128GCMSHA256, 16), (.aes256GCMSHA384, 32), (.chaCha20Poly1305SHA256, 32)] {
                let key = rng.bytes(keyLength)
                var protection = QUICHeaderProtection(key: key.span.bytes, suite: suite)
                let mask = protection.mask(sample: sample.span.bytes)
                let expected: [UInt8]
                if suite == .chaCha20Poly1305SHA256 {
                    expected = Self.chaCha20Block(key: key, counterAndNonce: sample)
                } else {
                    let block = BytesCrypto.AES(key: key.span.bytes).encryptPortably(SIMD16<UInt8>(sample))
                    expected = (0..<16).map { block[$0] }
                }
                #expect((0..<5).map { UInt8(truncatingIfNeeded: mask &>> (8 * $0)) } == Array(expected.prefix(5)), "\(suite)")
            }
        }
    }

    static func chaCha20Block(key: [UInt8], counterAndNonce: [UInt8]) -> [UInt8] {
        let bytes = Array("expand 32-byte k".utf8) + key + counterAndNonce
        let start = (0..<16).map { word in (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[4 * word + $1]) << (8 * UInt32($1)) } }
        var state = start
        func quarterRound(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            for (rotationD, rotationB) in [(16, 12), (8, 7)] {
                state[a] &+= state[b]
                state[d] = (state[d] ^ state[a]) << UInt32(rotationD) | (state[d] ^ state[a]) >> UInt32(32 - rotationD)
                state[c] &+= state[d]
                state[b] = (state[b] ^ state[c]) << UInt32(rotationB) | (state[b] ^ state[c]) >> UInt32(32 - rotationB)
            }
        }
        for _ in 0..<10 {
            for column in 0..<4 {
                quarterRound(column, 4 + column, 8 + column, 12 + column)
            }
            for diagonal in 0..<4 {
                quarterRound(diagonal, 4 + (diagonal + 1) % 4, 8 + (diagonal + 2) % 4, 12 + (diagonal + 3) % 4)
            }
        }
        return zip(state, start).flatMap { word, first in (0..<4).map { UInt8(truncatingIfNeeded: (word &+ first) >> (8 * UInt32($0))) } }
    }
}
