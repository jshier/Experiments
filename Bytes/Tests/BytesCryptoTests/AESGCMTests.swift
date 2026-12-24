import Bytes
import BytesCrypto
import BytesTestSupport
import Crypto
import Foundation
import Testing

// AES-GCM: the test cases of McGrew and Viega's GCM specification, CryptoKit for every length up to a few
// blocks of eight, forged and truncated messages, and the hardware GHASH multiply against the bit-serial one.

@Suite struct AESGCMTests {
    func seal(_ key: [UInt8], _ nonce: [UInt8], _ plaintext: [UInt8], _ aad: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8]) {
        let aead = AESGCM(key: key.span.bytes)
        var message = plaintext
        var span = message.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let tag = aead.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
        return (message, tag.array)
    }

    /// The GCM specification's test cases 2, 3, 4, and 16.
    @Test func specificationVectors() {
        let zero = [UInt8](repeating: 0, count: 16)
        let case2 = seal(zero, [UInt8](repeating: 0, count: 12), zero, [])
        #expect(case2.ciphertext == hex("0388dace60b6a392f328c2b971b2fe78"))
        #expect(case2.tag == hex("ab6e47d42cec13bdf53a67b21257bddf"))

        let key = hex("feffe9928665731c6d6a8f9467308308")
        let nonce = hex("cafebabefacedbaddecaf888")
        let plaintext = hex("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255")
        let case3 = seal(key, nonce, plaintext, [])
        #expect(case3.ciphertext == hex("42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091473f5985"))
        #expect(case3.tag == hex("4d5c2af327cd64a62cf35abd2ba6fab4"))

        let aad = hex("feedfacedeadbeeffeedfacedeadbeefabaddad2")
        let case4 = seal(key, nonce, Array(plaintext.prefix(60)), aad)
        #expect(case4.ciphertext == hex("42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091"))
        #expect(case4.tag == hex("5bc94fbc3221a5db94fae95ae7121a47"))

        let case16 = seal(key + key, nonce, Array(plaintext.prefix(60)), aad)
        #expect(case16.ciphertext == hex("522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662"))
        #expect(case16.tag == hex("76fc6ece0f4e1768cddf8853bb2d551b"))
    }

    /// Empty plaintext, empty associated data, or both (the tag alone authenticates): the specification's test case 1,
    /// CryptoKit for each key length, and opening back, forged tags rejected.
    @Test(arguments: [16, 24, 32])
    func emptyPlaintextAndAAD(keyLength: Int) throws {
        if keyLength == 16 {
            let case1 = seal([UInt8](repeating: 0, count: 16), [UInt8](repeating: 0, count: 12), [], [])
            #expect(case1.ciphertext.isEmpty)
            #expect(case1.tag == hex("58e2fccefa7e3061367f1d57a4e7455a"))
        }
        var rng = SplitMix64(seed: 0xE0 &+ UInt64(keyLength))
        let key = rng.bytes(keyLength), nonce = rng.bytes(12)
        let aead = AESGCM(key: key.span.bytes)
        for (plaintext, aad) in [([UInt8](), [UInt8]()), ([], rng.bytes(13)), (rng.bytes(17), [])] {
            let ours = seal(key, nonce, plaintext, aad)
            let theirs = try Crypto.AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: aad)
            let label = "\(plaintext.count)-byte plaintext, \(aad.count)-byte AAD"
            #expect(ours.ciphertext == Array(theirs.ciphertext), "\(label)")
            #expect(ours.tag == Array(theirs.tag), "\(label)")
            var message = ours.ciphertext
            var span = message.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var forged = ours.tag
            forged[0] ^= 1
            #expect(throws: BytesError.mismatch, "\(label)") {
                try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: forged.span.bytes)
            }
            try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: ours.tag.span.bytes)
            #expect(message == plaintext, "\(label)")
        }
    }

    @Test(arguments: [16, 24, 32])
    func matchesCryptoKit(keyLength: Int) throws {
        var rng = SplitMix64(seed: UInt64(keyLength))
        let key = rng.bytes(keyLength)
        for length in Array(0...300) + [511, 512, 513, 1023, 1024, 4097, 16_384 + 17] {
            let nonce = rng.bytes(12)
            let aad = rng.bytes(length % 37)
            let plaintext = rng.bytes(length)
            let ours = seal(key, nonce, plaintext, aad)
            let theirs = try Crypto.AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: aad)
            #expect(ours.ciphertext == Array(theirs.ciphertext), "\(length) bytes")
            #expect(ours.tag == Array(theirs.tag), "\(length) bytes")

            // And back.
            let aead = AESGCM(key: key.span.bytes)
            var message = ours.ciphertext
            var span = message.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: ours.tag.span.bytes)
            #expect(message == plaintext)
        }
    }

    /// The stitched batch loops (`sealBatches`, `openBatches`: groups of 128 bytes, sealing's first group encrypted
    /// alone and its last hashed after the loop) at 1, 2, 3, 8, and 33 groups, each length 128n − 16, − 1, + 0, + 1,
    /// and + 16, with AAD before them of several lengths (its own groups and tail folded in first): CryptoKit's
    /// ciphertext and tag, opened back, and a flipped bit in the first group, the last group, and the tag rejected
    /// with the ciphertext left as it was.
    @Test(arguments: [16, 24, 32])
    func batchBoundariesMatchCryptoKit(keyLength: Int) throws {
        var rng = SplitMix64(seed: 0xBA7C &+ UInt64(keyLength))
        let key = rng.bytes(keyLength)
        let aead = AESGCM(key: key.span.bytes)
        for groups in [1, 2, 3, 8, 33] {
            for delta in [-16, -1, 0, 1, 16] {
                let length = 128 &* groups &+ delta
                for aadLength in [0, 13, 127, 128, 129, 300] {
                    let nonce = rng.bytes(12), aad = rng.bytes(aadLength), plaintext = rng.bytes(length)
                    let label = "\(length) bytes, \(aadLength) of AAD"
                    let ours = seal(key, nonce, plaintext, aad)
                    let theirs = try Crypto.AES.GCM.seal(
                        plaintext, using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: aad
                    )
                    #expect(ours.ciphertext == Array(theirs.ciphertext), "\(label)")
                    #expect(ours.tag == Array(theirs.tag), "\(label)")
                    for flip in [0, length &- 1, -1] {
                        var ciphertext = ours.ciphertext, tag = ours.tag
                        if flip < 0 { tag[7] ^= 0x10 } else { ciphertext[flip] ^= 0x01 }
                        let altered = ciphertext
                        var span = ciphertext.mutableSpan
                        var raw = MutableRawSpan(mutating: &span)
                        #expect(throws: BytesError.mismatch, "\(label), flipped at \(flip)") {
                            try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                        }
                        #expect(ciphertext == altered, "\(label), flipped at \(flip): left as it was")
                    }
                    var message = ours.ciphertext
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: ours.tag.span.bytes)
                    #expect(message == plaintext, "\(label): opened")
                }
            }
        }
    }

    /// Long additional data (eight-block groups, then the rest aggregated) with messages around the tail's sizes.
    @Test(arguments: [16, 24, 32])
    func longAdditionalDataMatchesCryptoKit(keyLength: Int) throws {
        var rng = SplitMix64(seed: 0x6C6F_6E67 &+ UInt64(keyLength))
        let key = rng.bytes(keyLength)
        for aadLength in [112, 127, 128, 129, 143, 144, 255, 256, 257, 300, 1000] {
            for length in [0, 1, 15, 16, 17, 112, 127, 128, 129, 143, 144, 255] {
                let nonce = rng.bytes(12)
                let aad = rng.bytes(aadLength)
                let plaintext = rng.bytes(length)
                let ours = seal(key, nonce, plaintext, aad)
                let theirs = try Crypto.AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: aad)
                #expect(ours.ciphertext == Array(theirs.ciphertext), "\(length) bytes, \(aadLength) of AAD")
                #expect(ours.tag == Array(theirs.tag), "\(length) bytes, \(aadLength) of AAD")
                let aead = AESGCM(key: key.span.bytes)
                var message = ours.ciphertext
                var span = message.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: ours.tag.span.bytes)
                #expect(message == plaintext)
            }
        }
    }

    /// Forgeries of short messages (the one-pass tail path, under 128 bytes, every keystream pass size) are refused,
    /// and the message is left as it was: an altered byte at each end, and an altered tag.
    @Test(arguments: [0, 1, 15, 16, 17, 33, 64, 95, 127])
    func rejectsShortForgeries(length: Int) {
        var rng = SplitMix64(seed: UInt64(length) &+ 31)
        let key = rng.bytes(16), nonce = rng.bytes(12), aad = rng.bytes(13), plaintext = rng.bytes(length)
        let sealed = seal(key, nonce, plaintext, aad)
        let aead = AESGCM(key: key.span.bytes)
        func open(_ ciphertext: [UInt8], _ tag: [UInt8]) -> (BytesError?, [UInt8]) {
            var message = ciphertext
            var span = message.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            do throws(BytesError) {
                try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                return (nil, message)
            } catch {
                return (error, message)
            }
        }
        var forgeries: [([UInt8], [UInt8])] = []
        var tag = sealed.tag
        tag[15] ^= 1
        forgeries.append((sealed.ciphertext, tag))
        for index in Set([0, length - 1]) where length > 0 {
            var altered = sealed.ciphertext
            altered[index] ^= 0x40
            forgeries.append((altered, sealed.tag))
        }
        for (ciphertext, tag) in forgeries {
            let (error, message) = open(ciphertext, tag)
            #expect(error == .mismatch, "\(length) bytes")
            #expect(message == ciphertext, "\(length) bytes: a forged message is left as it was")
        }
        let (error, message) = open(sealed.ciphertext, sealed.tag)
        #expect(error == nil)
        #expect(message == plaintext)
    }

    @Test func rejectsForgeries() {
        var rng = SplitMix64(seed: 3)
        let key = rng.bytes(16), nonce = rng.bytes(12)
        let aad = rng.bytes(13), plaintext = rng.bytes(200)
        let sealed = seal(key, nonce, plaintext, aad)
        let aead = AESGCM(key: key.span.bytes)
        func open(_ ciphertext: [UInt8], _ aad: [UInt8], _ tag: [UInt8]) -> (Result<Void, BytesError>, [UInt8]) {
            var message = ciphertext
            var span = message.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            do throws(BytesError) {
                try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                return (.success(()), message)
            } catch {
                return (.failure(error), message)
            }
        }
        for index in [0, 99, 199] {
            var altered = sealed.ciphertext
            altered[index] ^= 1
            let (result, message) = open(altered, aad, sealed.tag)
            #expect(throws: BytesError.mismatch) { _ = try result.get() }
            #expect(message == altered, "a forged message is left as it was, never decrypted")
        }
        var alteredAAD = aad
        alteredAAD[0] ^= 0x80
        #expect(throws: BytesError.mismatch) { _ = try open(sealed.ciphertext, alteredAAD, sealed.tag).0.get() }
        var alteredTag = sealed.tag
        alteredTag[15] ^= 1
        #expect(throws: BytesError.mismatch) { _ = try open(sealed.ciphertext, aad, alteredTag).0.get() }
        #expect(throws: BytesError.invalidValue) { _ = try open(sealed.ciphertext, aad, Array(sealed.tag.prefix(12))).0.get() }
    }

    // The batch loops exist only where there's hardware for them (AESGCM.swift's condition).
    #if HardwareCrypto && arch(arm64) && !Portable
    /// The batch loops from counters whose last byte, and whose last 32 bits, wrap at every place in a group: no message
    /// gets there through `seal` (its counter starts at 2, so a group's at 2 more than a multiple of 8). The ciphertext is
    /// counter mode's, the hash the bit-serial product's, and the counter ends where it should, its nonce untouched. One
    /// to four groups: sealing hashes two groups behind.
    @Test(arguments: [16, 24, 32])
    func batchesFromAnyCounter(keyLength: Int) {
        var rng = SplitMix64(seed: 0xC0 &+ UInt64(keyLength))
        let key = rng.bytes(keyLength), aes = AES(key: key.span.bytes), aead = AESGCM(key: key.span.bytes)
        var zero = [UInt8](repeating: 0, count: 16), zeroCounter = AES.Counter(bigEndian32BitCounterIn: [UInt8](repeating: 0, count: 16).span.bytes)
        do {
            var span = zero.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            aes.counterMode(&raw, counter: &zeroCounter)
        }
        let hashKey = FieldElement(zero.span.bytes, at: 0)
        let nonce = [UInt8](repeating: 0xFF, count: 12)
        // Every last byte, and those near the wrap (whose four groups pass it at every place) with each number of groups.
        for (groups, start) in (0..<256).map({ (1 &+ $0 / 8 % 4, $0) }) + (220..<256).flatMap({ start in (1...4).map { ($0, start) } }) {
            let count = 128 &* groups
            for upper: UInt32 in [0x00FF_FF00, 0xFFFF_FF00] {
                let first = upper | UInt32(start), label = "\(groups) groups from \(first)"
                let block = nonce + (0..<4).map { UInt8(truncatingIfNeeded: first &>> UInt32(24 &- 8 &* $0)) }
                let plaintext = rng.bytes(count), y = FieldElement(low: rng.next(), high: rng.next())

                var expected = plaintext, expectedCounter = AES.Counter(bigEndian32BitCounterIn: block.span.bytes)
                do {
                    var span = expected.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    aes.counterMode(&raw, counter: &expectedCounter)
                }
                var expectedHash = y
                for offset in stride(from: 0, to: count, by: 16) {
                    let x = FieldElement(expected.span.bytes, at: offset)
                    expectedHash = FieldElement.multiplyPortably(FieldElement(low: expectedHash.low ^ x.low, high: expectedHash.high ^ x.high), hashKey)
                }
                let next = expectedCounter.next()

                var sealed = [UInt8](repeating: 0xEE, count: count), opened = sealed
                var counter = AES.Counter(bigEndian32BitCounterIn: block.span.bytes), hash = y
                // Unsafe: arrays' memory for the loops. Safe: each has `count` bytes, and the pointers stay in the closures.
                let done = plaintext.withUnsafeBytes { source in
                    sealed.withUnsafeMutableBytes { target in
                        unsafe aead.sealBatches(source.baseAddress, to: target.baseAddress, count: count, counter: &counter, hash: &hash)
                    }
                }
                #expect(done == count && sealed == expected, "\(label): sealed")
                #expect(hash == expectedHash, "\(label): sealing's hash")
                #expect(counter.next() == next, "\(label): sealing's counter")

                counter = AES.Counter(bigEndian32BitCounterIn: block.span.bytes)
                hash = y
                // Unsafe: as above.
                _ = expected.withUnsafeBytes { source in
                    opened.withUnsafeMutableBytes { target in
                        unsafe aead.openBatches(source.baseAddress, to: target.baseAddress, count: count, counter: &counter, hash: &hash)
                    }
                }
                #expect(opened == plaintext, "\(label): opened")
                #expect(hash == expectedHash, "\(label): opening's hash")
                #expect(counter.next() == next, "\(label): opening's counter")
            }
        }
    }

    /// Sealing from one buffer into another, with more of the message already after it there (a TLS record's type and
    /// padding), and opening from one into another: what the calls in place give, the source left alone. A forged message
    /// leaves nothing decrypted in the destination.
    @Test(arguments: [16, 24, 32])
    func fromOneBufferToAnother(keyLength: Int) throws {
        var rng = SplitMix64(seed: 0x0FF &+ UInt64(keyLength))
        let key = rng.bytes(keyLength), aead = AESGCM(key: key.span.bytes)
        for length in [0, 1, 16, 17, 47, 48, 63, 64, 65, 111, 112, 126, 127, 128, 129, 191, 254, 255, 256, 383, 384, 640, 1000] {
            for following in [0, 1, 2, 16, 127, 128, 129, 300] {
                let nonce = rng.bytes(12), aad = rng.bytes(5), content = rng.bytes(length), rest = rng.bytes(following)
                let label = "\(length) bytes and \(following) after them"
                let expected = seal(key, nonce, content + rest, aad)
                var message = [UInt8](repeating: 0xEE, count: length) + rest
                let tag: [UInt8]
                do {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    tag = aead.seal(copying: content.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes).array
                }
                #expect(message == expected.ciphertext && tag == expected.tag, "\(label): sealed")

                var opened = [UInt8](repeating: 0xEE, count: message.count)
                do {
                    var span = opened.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    try aead.open(copying: message.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                }
                #expect(opened == content + rest, "\(label): opened")

                var forged = tag
                forged[3] ^= 0x20
                opened = [UInt8](repeating: 0xEE, count: message.count)
                #expect(throws: BytesError.mismatch, "\(label): forged") {
                    var span = opened.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    try aead.open(copying: message.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: forged.span.bytes)
                }
                let zeros = message.count &- message.count % 128
                // (A short one is as it was sealed.)
                let left = message.count < 128 ? message : [UInt8](repeating: 0, count: zeros) + [UInt8](repeating: 0xEE, count: message.count &- zeros)
                #expect(opened == left, "\(label): nothing decrypted")
            }
        }
    }
    #endif

    /// The same between buffers in every build, and with ChaCha20-Poly1305, whose calls copy first: the calls in place's results,
    /// and nothing of the plaintext after a forgery.
    @Test func fromOneBufferToAnotherWithEveryCipher() throws {
        func check(_ aead: some AEAD, _ rng: inout SplitMix64) throws {
            for length in [0, 1, 127, 128, 300, 1000] {
                let nonce = rng.bytes(12), aad = rng.bytes(5), content = rng.bytes(length), rest = rng.bytes(3)
                var inPlace = content + rest, message = [UInt8](repeating: 0xEE, count: length) + rest
                var span = inPlace.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                let expected = aead.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes).array
                span = message.mutableSpan
                raw = MutableRawSpan(mutating: &span)
                var tag = aead.seal(copying: content.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes).array
                #expect(message == inPlace && tag == expected, "\(length) bytes")

                var opened = [UInt8](repeating: 0xEE, count: message.count)
                span = opened.mutableSpan
                raw = MutableRawSpan(mutating: &span)
                try aead.open(copying: message.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                #expect(opened == content + rest, "\(length) bytes")
                tag[0] ^= 1
                opened = [UInt8](repeating: 0xEE, count: message.count)
                #expect(throws: BytesError.mismatch, "\(length) bytes") {
                    var span = opened.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    try aead.open(copying: message.span.bytes, to: &raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
                }
                // Whatever is there is what was there, zeros, or the ciphertext.
                let isClean = opened.indices.allSatisfy { [0xEE, 0, message[$0]].contains(opened[$0]) }
                #expect(isClean, "\(length) bytes")
            }
        }
        var rng = SplitMix64(seed: 0x2B)
        try check(AESGCM(key: rng.bytes(16).span.bytes), &rng)
        try check(AESGCM(key: rng.bytes(32).span.bytes), &rng)
        try check(ChaCha20Poly1305(key: rng.bytes(32).span.bytes), &rng)
    }

    @Test func multiplicationMatchesTheBitSerialForm() {
        var rng = SplitMix64(seed: 12)
        for _ in 0..<500 {
            let x = FieldElement(low: rng.next(), high: rng.next()), y = FieldElement(low: rng.next(), high: rng.next())
            #expect(AESGCM.multiply(x, y) == FieldElement.multiplyPortably(x, y))
            #expect(FieldElement.multiplyByIntegerProducts(x, y) == FieldElement.multiplyPortably(x, y))
        }
        // The integer products at the masks' extremes: all ones, single bits at every position of each half.
        let max = UInt64.max
        var edges = [FieldElement(low: max, high: max), FieldElement(low: 0, high: 0), FieldElement(low: max, high: 0),
                     FieldElement(low: 0, high: max)]
        for bit in 0..<64 {
            edges.append(FieldElement(low: 1 << UInt64(bit), high: 0))
            edges.append(FieldElement(low: 0, high: 1 << UInt64(bit)))
        }
        for a in edges {
            for b in edges.prefix(12) {
                #expect(FieldElement.multiplyByIntegerProducts(a, b) == FieldElement.multiplyPortably(a, b))
            }
        }
        // The identity: 1 is the block 0x80, 0, …, 0 (the coefficient of x⁰ is the first bit).
        let one = FieldElement(low: 0, high: 1 << 63)
        let x = FieldElement(low: rng.next(), high: rng.next())
        #expect(AESGCM.multiply(x, one) == x && FieldElement.multiplyPortably(one, x) == x)
    }

    /// Every tail length (0–15 after 0–10 whole blocks, and on around 256), sealed and opened in place inside a larger
    /// buffer: CryptoKit's ciphertext and tag, and no byte written before or after the message (the partial block's
    /// padded load and its at most four stores, which must stop at its end). Every key size, AAD of 0, 5, 13, and 17
    /// bytes. (Over-reads: `GuardPageTests`.)
    @Test(arguments: [16, 24, 32])
    func tailsInPlaceMatchCryptoKit(keyLength: Int) throws {
        var rng = SplitMix64(seed: 0x7A11 &+ UInt64(keyLength))
        let key = rng.bytes(keyLength)
        let aead = AESGCM(key: key.span.bytes)
        try checkAEADTailsInPlace(aead, lengths: Array(0...160) + Array(240...272), rng: &rng) { plaintext, nonce, aad in
            let sealed = try Crypto.AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: Crypto.AES.GCM.Nonce(data: nonce), authenticating: aad)
            return (Array(sealed.ciphertext), Array(sealed.tag))
        }
    }
}

/// Seals each length of message with `aead` in place at offset 16 of a buffer with guard bytes on each side, against
/// `reference`'s ciphertext and tag, then opens it back in place after a forged tag fails: the guard bytes must be
/// untouched throughout.
func checkAEADTailsInPlace<A: AEAD>(
    _ aead: A, lengths: [Int], rng: inout SplitMix64, reference: ([UInt8], [UInt8], [UInt8]) throws -> ([UInt8], [UInt8])
) throws {
    for length in lengths {
        for aadLength in [0, 5, 13, 17] {
            let nonce = rng.bytes(12), aad = rng.bytes(aadLength), plaintext = rng.bytes(length)
            let (ciphertext, tag) = try reference(plaintext, nonce, aad)
            let guardByte = UInt8(truncatingIfNeeded: length &* 31 &+ 7)
            var buffer = [UInt8](repeating: guardByte, count: 16) + plaintext + [UInt8](repeating: guardByte, count: 32)
            let ours: InlineArray<16, UInt8>
            do {
                var span = buffer.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                var message = raw._mutatingExtracting(16..<(16 + length))
                ours = aead.seal(&message, nonce: nonce.span.bytes, authenticating: aad.span.bytes)
            }
            #expect(Array(buffer[16..<(16 + length)]) == ciphertext, "\(length) bytes, \(aadLength) of AAD")
            #expect(ours.array == tag, "\(length) bytes, \(aadLength) of AAD: tag")
            let unchanged = buffer.prefix(16).allSatisfy { $0 == guardByte } && buffer.suffix(32).allSatisfy { $0 == guardByte }
            #expect(unchanged, "\(length) bytes, \(aadLength) of AAD: sealing wrote outside the message")

            var forged = tag
            forged[length % 16] ^= 0x40
            for (candidate, matches) in [(forged, false), (tag, true)] {
                var span = buffer.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                var message = raw._mutatingExtracting(16..<(16 + length))
                let opened: Bool
                do throws(BytesError) {
                    try aead.open(&message, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: candidate.span.bytes)
                    opened = true
                } catch {
                    opened = false
                }
                #expect(opened == matches, "\(length) bytes, \(aadLength) of AAD")
            }
            #expect(Array(buffer[16..<(16 + length)]) == plaintext, "\(length) bytes, \(aadLength) of AAD: opened")
            let stillUnchanged = buffer.prefix(16).allSatisfy { $0 == guardByte } && buffer.suffix(32).allSatisfy { $0 == guardByte }
            #expect(stillUnchanged, "\(length) bytes, \(aadLength) of AAD: opening wrote outside the message")
        }
    }
}
