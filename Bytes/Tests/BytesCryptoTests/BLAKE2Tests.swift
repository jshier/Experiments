import BytesCrypto
import BytesTestSupport
import Testing

// BLAKE2s and BLAKE2sp against the BLAKE2 reference's known answers (all 256 lengths, keyed and unkeyed), RFC 7693,
// OpenSSL's BLAKE2SMAC (key, digest length, salt, personalization), an independent reference written here (every
// parameter, every length to 3 KiB, streamed in pieces that reach each of the update's paths), and HMAC and HKDF over
// BLAKE2s against OpenSSL.

/// What the tests need of both hashes beyond ``HashFunction``: the parameterized initializer.
protocol BLAKE2Variant: BytesCrypto.HashFunction {
    init(key: RawSpan, digestByteCount: Int, salt: RawSpan, personalization: RawSpan)
}

extension BLAKE2s: BLAKE2Variant {}
extension BLAKE2sp: BLAKE2Variant {}

@Suite struct BLAKE2Tests {
    /// The BLAKE2 reference's known answers (`testvectors/blake2-kat.json`, unkeyed): the digest of bytes 0, 1, 2, …
    /// of each length.
    static let known: [(length: Int, blake2s: String, blake2sp: String)] = [
        (0, "69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9", "dd0e891776933f43c7d032b08a917e25741f8aa9a12c12e1cac8801500f2ca4f"),
        (1, "e34d74dbaf4ff4c6abd871cc220451d2ea2648846c7757fbaac82fe51ad64bea", "a6b9eecc25227ad788c99d3f236debc8da408849e9a5178978727a81457f7239"),
        (63, "e57cb79487dd57902432b250733813bd96a84efce59f650fac26e6696aefafc3", "1024c940be7341449b5010522b509f65bbdc1287b455c2bb7f72b2c92fd0d189"),
        (64, "56f34e8b96557e90c1f24b52d0c89d51086acf1b00f634cf1dde9233b8eaaa3e", "52603b6cbfad4966cb044cb267568385cf35f21e6c45cf30aed19832cb51e9f5"),
        (65, "1b53ee94aaf34e4b159d48de352c7f0661d0a40edff95a0b1639b4090e974472", "fff24d3cc729d395daf978b0157306cb495797e6c8dca1731d2f6f81b849baae"),
        (127, "f18417b39d617ab1c18fdf91ebd0fc6d5516bb34cf39364037bce81fa04cecb1", "a626543c271fccc3e4450b48d66bc9cbdeb25e5d077a6213cd90cbbd0fd22076"),
        (128, "1fa877de67259d19863a2a34bcc6962a2b25fcbf5cbecd7ede8f1fa36688a796", "05cf3a90049116dc60efc31536aaa3d167762994892876dcb7ef3fbecd7449c0"),
        (255, "f03f5789d3336b80d002d59fdf918bdb775b00956ed5528e86aa994acb38fe2d", "25059f10605e67adfe681350666e15ae976a5a571c13cf5bc8053f430e120a52"),
    ]

    /// The keyed known answers (`blake2s-kat.txt`, `blake2sp-kat.txt`: key 00…1f) at a few lengths.
    static let knownKeyed: [(length: Int, blake2s: String, blake2sp: String)] = [
        (0, "48a8997da407876b3d79c0d92325ad3b89cbb754d86ab71aee047ad345fd2c49", "715cb13895aeb678f6124160bff21465b30f4f6874193fc851b4621043f09cc6"),
        (1, "40d15fee7c328830166ac3f918650f807e7e01e177258cdc0a39b11f598066f1", "40578ffa52bf51ae1866f4284d3a157fc1bcd36ac13cbdcb0377e4d0cd0b6603"),
        (64, "8975b0577fd35566d750b362b0897a26c399136df07bababbde6203ff2954ed4", "1d3701a5661bd31ab20562bd07b74dd19ac8f3524b73ce7bc996b788afd2f317"),
        (255, "3fb735061abc519dfe979e54c1ee5bfad0a9d858b3315bad34bde999efd724dd", "0c8a36597d7461c63a94732821c941856c668376606c86a52de0ee4104c615db"),
    ]

    /// All 256 known answers of each set at once: the SHA-256 of the 256 digests (lengths 0 to 255, in order)
    /// concatenated, from the reference's `testvectors/blake2-kat.json` (the keyed sets also match `blake2s-kat.txt`
    /// and `blake2sp-kat.txt`). Computed once with jq, `xxd -r -p`, and `shasum -a 256`; the files themselves are 100 KB
    /// each, and a mismatch is found by length against ``Reference``.
    static let knownFolds: [(name: String, sp: Bool, keyed: Bool, fold: String)] = [
        ("BLAKE2s", false, false, "5f7531adc8f6553c574a96af507ed94d853ec5720a636afb10fe43cd5a3c7047"),
        ("BLAKE2s keyed", false, true, "8ae17a963349019d1c56c0b7834abbbb1639980ef84b6a0438326402db47f02f"),
        ("BLAKE2sp", true, false, "c138620064a9921aca1f882513d36f54922a0639f4447338a1c80cb9d5be69a7"),
        ("BLAKE2sp keyed", true, true, "8c73c224595be1cbc871df3cf4156e70999d1452d5329f2aba2daf8cab51b130"),
    ]

    /// The known answers' key: bytes 0 to 31.
    static let katKey = (0..<32).map { UInt8($0) }

    static func digestHex(_ digest: InlineArray<32, UInt8>) -> String {
        hex((0..<32).map { digest[$0] })
    }

    /// `message`'s digest with the given parameters, handed over in pieces ending at `splits`.
    static func digest<H: BLAKE2Variant>(
        _: H.Type, _ message: [UInt8], key: [UInt8] = [], count: Int = 32, salt: [UInt8] = [], personalization: [UInt8] = [],
        splits: [Int] = []
    ) -> [UInt8] {
        var hash = H(key: key.span.bytes, digestByteCount: count, salt: salt.span.bytes, personalization: personalization.span.bytes)
        var start = 0
        for split in splits + [message.count] where split >= start && split <= message.count {
            hash.update(message.span.bytes.extracting(start..<split))
            start = split
        }
        var digest = [UInt8](repeating: 0, count: count)
        var span = digest.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        hash.finalize(into: &raw)
        return digest
    }

    @Test func knownAnswers() {
        for vector in Self.known {
            let message = (0..<vector.length).map { UInt8($0) }
            #expect(Self.digestHex(BLAKE2s.hash(message.span.bytes)) == vector.blake2s, "BLAKE2s of \(vector.length) bytes")
            #expect(Self.digestHex(BLAKE2sp.hash(message.span.bytes)) == vector.blake2sp, "BLAKE2sp of \(vector.length) bytes")
        }
        for vector in Self.knownKeyed {
            let message = (0..<vector.length).map { UInt8($0) }
            #expect(hex(Self.digest(BLAKE2s.self, message, key: Self.katKey)) == vector.blake2s, "keyed BLAKE2s of \(vector.length) bytes")
            #expect(hex(Self.digest(BLAKE2sp.self, message, key: Self.katKey)) == vector.blake2sp, "keyed BLAKE2sp of \(vector.length) bytes")
        }
    }

    /// Every length of the reference's four known-answer sets, by their fold; on a mismatch, the first length that
    /// differs from ``Reference``.
    @Test(arguments: 0..<4) func allKnownAnswers(set: Int) {
        let (name, sp, keyed, fold) = Self.knownFolds[set]
        let key = keyed ? Self.katKey : []
        var digests: [UInt8] = []
        for length in 0..<256 {
            let message = (0..<length).map { UInt8($0) }
            digests += sp ? Self.digest(BLAKE2sp.self, message, key: key) : Self.digest(BLAKE2s.self, message, key: key)
        }
        let folded = Self.digestHex(SHA256.hash(digests.span.bytes))
        #expect(folded == fold, "\(name): all 256 known answers")
        if folded != fold {
            for length in 0..<256 {
                let message = (0..<length).map { UInt8($0) }
                let expected = sp ? Reference.blake2sp(message, key: key) : Reference.blake2s(message, key: key)
                let found = Array(digests[(length * 32)..<(length * 32 + 32)])
                if found != expected {
                    Issue.record("\(name) of \(length) bytes: \(hex(found)), expected \(hex(expected))")
                    break
                }
            }
        }
    }

    @Test func rfc7693() {
        // RFC 7693, appendix B: BLAKE2s-256("abc").
        let abc: [UInt8] = [0x61, 0x62, 0x63]
        #expect(Self.digestHex(BLAKE2s.hash(abc.span.bytes)) == "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")
    }

    /// Every parameter at once, against OpenSSL 3.5's BLAKE2SMAC (`openssl mac -macopt hexkey:000102…1f -macopt size:16
    /// -macopt hexsalt:0102030405060708 -macopt hexcustom:a1a2a3a4a5a6a7a8 BLAKE2SMAC` of "abc"; `custom` is the
    /// personalization).
    @Test func parametersAgainstOpenSSL() {
        let abc: [UInt8] = [0x61, 0x62, 0x63]
        let digest = Self.digest(BLAKE2s.self, abc, key: Self.katKey, count: 16, salt: hex("0102030405060708"),
                                 personalization: hex("a1a2a3a4a5a6a7a8"))
        #expect(hex(digest) == "e97e7341214d8dcf17890277e8a2ac73")
        #expect(Self.digest(BLAKE2s.self, abc, key: Self.katKey, count: 16, salt: hex("0102030405060708"),
                            personalization: hex("a1a2a3a4a5a6a7a8")) == Reference.blake2s(abc, key: Self.katKey, count: 16,
                                                                                           salt: hex("0102030405060708"),
                                                                                           personalization: hex("a1a2a3a4a5a6a7a8")))
    }

    /// The defaults are `init()`'s hash, and a 32-byte `finalize(into:)` writes what `finalize()` returns.
    @Test func defaultsAndBothFinalizes() {
        let message = (0..<1500).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        var plain = BLAKE2s(), parameterized = BLAKE2s(key: RawSpan())
        plain.update(message.span.bytes)
        parameterized.update(message.span.bytes)
        #expect(Self.digestHex(plain.finalize()) == Self.digestHex(parameterized.finalize()))
        #expect(hex(Self.digest(BLAKE2s.self, message)) == Self.digestHex(BLAKE2s.hash(message.span.bytes)))
        var plainTree = BLAKE2sp(), parameterizedTree = BLAKE2sp(digestByteCount: 32)
        plainTree.update(message.span.bytes)
        parameterizedTree.update(message.span.bytes)
        #expect(Self.digestHex(plainTree.finalize()) == Self.digestHex(parameterizedTree.finalize()))
        #expect(hex(Self.digest(BLAKE2sp.self, message)) == Self.digestHex(BLAKE2sp.hash(message.span.bytes)))
    }

    /// `finalize(into:)` writes `digestByteCount` bytes and nothing past them, and a shorter digest isn't a prefix of
    /// the longer.
    @Test func finalizeIntoWritesTheDigestLength() {
        let message = Array("finalize(into:)".utf8)
        for count in [1, 16, 20, 31, 32] {
            for sp in [false, true] {
                var output = [UInt8](repeating: 0xEE, count: 40)
                var span = output.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                if sp {
                    var hash = BLAKE2sp(digestByteCount: count)
                    hash.update(message.span.bytes)
                    hash.finalize(into: &raw)
                } else {
                    var hash = BLAKE2s(digestByteCount: count)
                    hash.update(message.span.bytes)
                    hash.finalize(into: &raw)
                }
                let expected = sp ? Reference.blake2sp(message, count: count) : Reference.blake2s(message, count: count)
                #expect(Array(output[..<count]) == expected, "\(sp ? "BLAKE2sp" : "BLAKE2s") of \(count) bytes")
                #expect(output[count...].allSatisfy { $0 == 0xEE }, "nothing written past \(count) bytes")
                if count < 32 {
                    let longer = sp ? Reference.blake2sp(message) : Reference.blake2s(message)
                    #expect(Array(longer[..<count]) != expected)
                }
            }
        }
    }

    /// Keys, digest lengths, salts, and personalizations of several lengths, at lengths around the blocks and stripes,
    /// in one update and in pieces, against ``Reference``.
    @Test func parametersAgainstReference() {
        var random = SplitMix64(seed: 0xB1A4E25)
        let message = (0..<3000).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        let keys: [[UInt8]] = [[], [0x42], Array(Self.katKey[..<17]), Self.katKey]
        let parameters: [(count: Int, salt: [UInt8], personalization: [UInt8])] = [
            (32, [], []), (1, [], []), (20, hex("0102030405060708"), []), (32, [], Array("RAR5 app".utf8)),
            (28, [0xAA, 0xBB, 0xCC], [0x01]),
        ]
        let lengths = [0, 1, 63, 64, 65, 448, 449, 511, 512, 513, 1023, 1024, 1025, 1536, 1537, 2048, 2049, 3000]
        for key in keys {
            for (count, salt, personalization) in parameters {
                for length in lengths {
                    let bytes = Array(message[..<length])
                    let splits = [length / 3, length / 3 + 1, length - 70]
                    let label = "\(length) bytes, key \(key.count), digest \(count), salt \(salt.count), personalization \(personalization.count)"
                    let expected = Reference.blake2s(bytes, key: key, count: count, salt: salt, personalization: personalization)
                    #expect(Self.digest(BLAKE2s.self, bytes, key: key, count: count, salt: salt, personalization: personalization) == expected,
                            "BLAKE2s of \(label)")
                    #expect(Self.digest(BLAKE2s.self, bytes, key: key, count: count, salt: salt, personalization: personalization,
                                        splits: splits) == expected, "BLAKE2s of \(label) in pieces")
                    let expectedTree = Reference.blake2sp(bytes, key: key, count: count, salt: salt, personalization: personalization)
                    #expect(Self.digest(BLAKE2sp.self, bytes, key: key, count: count, salt: salt, personalization: personalization) == expectedTree,
                            "BLAKE2sp of \(label)")
                    #expect(Self.digest(BLAKE2sp.self, bytes, key: key, count: count, salt: salt, personalization: personalization,
                                        splits: splits) == expectedTree, "BLAKE2sp of \(label) in pieces")
                }
            }
        }
    }

    /// Every length to 3 KiB (whole stripes, the two pending stripes, every leaf's share of the last ones), in one
    /// update and in random pieces, against `Reference`'s tree.
    @Test func blake2spAgainstReference() {
        var random = SplitMix64(seed: 0xB1A4E2)
        var message = [UInt8](repeating: 0, count: 3072)
        for index in message.indices {
            message[index] = UInt8(truncatingIfNeeded: random.next())
        }
        for length in 0...3072 {
            let bytes = Array(message[..<length])
            let expected = hex(Reference.blake2sp(bytes))
            #expect(Self.digestHex(BLAKE2sp.hash(bytes.span.bytes)) == expected, "BLAKE2sp of \(length) bytes")
            var hash = BLAKE2sp()
            var offset = 0
            while offset < length {
                let piece = min(Int(random.next() % 700), length - offset)
                hash.update(bytes.span.bytes.extracting(offset..<(offset + piece)))
                offset += piece
            }
            #expect(Self.digestHex(hash.finalize()) == expected, "BLAKE2sp of \(length) bytes in pieces")
            var scalar = BLAKE2s()
            scalar.update(bytes.span.bytes.extracting(first: length / 3))
            scalar.update(bytes.span.bytes.extracting(droppingFirst: length / 3))
            #expect(Self.digestHex(scalar.finalize()) == hex(Reference.blake2s(bytes)), "BLAKE2s of \(length) bytes")
        }
    }

    /// A large first update, then updates that find both pending stripes full with 513 or more bytes following (both
    /// compressed, then the message itself), with 512 or fewer (one compressed, the other moved down), and small ones
    /// between: each step's digest against the one-shot digest of the bytes so far, keyed and not.
    @Test func streamingAfterALargeUpdate() {
        var random = SplitMix64(seed: 0x5EED)
        let pieces = [100_000, 16_384, 16_384, 7, 513, 1, 1024, 512, 511, 513, 1025, 2, 512, 512, 3000, 64, 1023, 50_000, 513]
        let message = (0..<pieces.reduce(0, +)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        for key in [[], Self.katKey] {
            var hash = BLAKE2sp(key: key.span.bytes)
            var scalar = BLAKE2s(key: key.span.bytes)
            var offset = 0
            for piece in pieces {
                hash.update(message.span.bytes.extracting(offset..<(offset + piece)))
                scalar.update(message.span.bytes.extracting(offset..<(offset + piece)))
                offset += piece
                var copy = hash, scalarCopy = scalar
                let soFar = Array(message[..<offset])
                #expect(Self.digestHex(copy.finalize()) == hex(Self.digest(BLAKE2sp.self, soFar, key: key)), "BLAKE2sp after \(offset) bytes, key \(key.count)")
                #expect(Self.digestHex(scalarCopy.finalize()) == hex(Self.digest(BLAKE2s.self, soFar, key: key)), "BLAKE2s after \(offset) bytes, key \(key.count)")
            }
            #expect(Self.digestHex(hash.finalize()) == hex(Reference.blake2sp(message, key: key)), "BLAKE2sp of everything, key \(key.count)")
        }
    }

    @Test func largeMessageInPieces() {
        var random = SplitMix64(seed: 7)
        let message = (0..<(1 << 20) + 333).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        var hash = BLAKE2sp()
        var offset = 0
        while offset < message.count {
            let piece = min(Int(random.next() % 100_000), message.count - offset)
            hash.update(message.span.bytes.extracting(offset..<(offset + piece)))
            offset += piece
        }
        #expect(Self.digestHex(hash.finalize()) == hex(Reference.blake2sp(message)))
    }

    /// HMAC-BLAKE2s (RFC 2104 over BLAKE2s-256, block 64 bytes) against OpenSSL 3.5 (`openssl mac -digest BLAKE2S-256
    /// … HMAC`), with RFC 4231's test case 2 and 6 inputs (a short key, and a 131-byte key hashed first).
    @Test func hmac() {
        var mac = HMAC<BLAKE2s>(key: Array("Jefe".utf8).span.bytes)
        mac.update(Array("what do ya want for nothing?".utf8).span.bytes)
        #expect(hex(mac.finalize()) == "90b6281e2f3038c9056af0b4a7e763cae6fe5d9eb4386a0ec95237890c104ff0")
        var long = HMAC<BLAKE2s>(key: [UInt8](repeating: 0xAA, count: 131).span.bytes)
        long.update(Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8).span.bytes)
        #expect(hex(long.finalize()) == "d23d79394f53d536a096e6514447eeaabb05ded01be32c1937da6a8f7103bc4e")
    }

    /// HKDF-BLAKE2s with RFC 5869's test case 1 inputs, against OpenSSL 3.5 (`openssl kdf … -kdfopt digest:BLAKE2S-256
    /// HKDF`, and `mode:EXTRACT_ONLY` for the key).
    @Test func hkdf() {
        let ikm = [UInt8](repeating: 0x0B, count: 22), salt = hex("000102030405060708090a0b0c"), info = hex("f0f1f2f3f4f5f6f7f8f9")
        var prk = [UInt8](repeating: 0, count: 32)
        var prkSpan = prk.mutableSpan
        var prkRaw = MutableRawSpan(mutating: &prkSpan)
        HKDF<BLAKE2s>.extract(salt: salt.span.bytes, inputKeyMaterial: ikm.span.bytes, into: &prkRaw)
        #expect(hex(prk) == "57e878130679f9ea85900980b52df2643d043b82f290eb7dd62175dbb04cca4e")
        let expander = HKDF<BLAKE2s>.Expander(salt: salt.span.bytes, inputKeyMaterial: ikm.span.bytes)
        #expect(hex(expanded(expander, info: info, count: 42))
            == "1472c31f2ff768c71b19f8803683ee3b13c1a5fb3ea59c0c3bf0d44a4a40dcd4329d9cd85bbe35a1b3e7")
    }

    /// A plain, independent BLAKE2s with a parameter block (RFC 7693's pseudocode and the specification's parameter
    /// block), and BLAKE2sp written as the BLAKE2 reference's `blake2sp.c` does it (keyed: the key block first in every
    /// leaf, the key's length in every node's parameters): whole messages, nothing shared with the code tested.
    enum Reference {
        static let iv: [UInt32] = [0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19]
        static let sigma: [[Int]] = [
            [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
            [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4], [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
            [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13], [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
            [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11], [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
            [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5], [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        ]

        static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        static func compress(_ h: inout [UInt32], _ block: ArraySlice<UInt8>, _ t: UInt64, last: Bool, lastNode: Bool) {
            var padded = Array(block)
            padded += [UInt8](repeating: 0, count: 64 - padded.count)
            let m = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(padded[4 * i + $1]) << (8 * $1) } }
            var v = h + iv
            v[12] ^= UInt32(truncatingIfNeeded: t)
            v[13] ^= UInt32(truncatingIfNeeded: t >> 32)
            if last { v[14] ^= 0xFFFF_FFFF }
            if lastNode { v[15] ^= 0xFFFF_FFFF }
            func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
                v[a] = v[a] &+ v[b] &+ x; v[d] = rotr(v[d] ^ v[a], 16)
                v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 12)
                v[a] = v[a] &+ v[b] &+ y; v[d] = rotr(v[d] ^ v[a], 8)
                v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 7)
            }
            for s in sigma {
                g(0, 4, 8, 12, m[s[0]], m[s[1]]); g(1, 5, 9, 13, m[s[2]], m[s[3]])
                g(2, 6, 10, 14, m[s[4]], m[s[5]]); g(3, 7, 11, 15, m[s[6]], m[s[7]])
                g(0, 5, 10, 15, m[s[8]], m[s[9]]); g(1, 6, 11, 12, m[s[10]], m[s[11]])
                g(2, 7, 8, 13, m[s[12]], m[s[13]]); g(3, 4, 9, 14, m[s[14]], m[s[15]])
            }
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
        }

        /// The 32 bytes of the chain after `message` (with the key block first, if there's a key).
        static func hash(_ message: [UInt8], parameters: [UInt32], key: [UInt8] = [], lastNode: Bool = false) -> [UInt8] {
            let message = key.isEmpty ? message : key + [UInt8](repeating: 0, count: 64 - key.count) + message
            var h = zip(iv, parameters).map { $0 ^ $1 }
            var offset = 0
            while message.count - offset > 64 {
                compress(&h, message[offset..<(offset + 64)], UInt64(offset + 64), last: false, lastNode: false)
                offset += 64
            }
            compress(&h, message[offset...], UInt64(message.count), last: true, lastNode: lastNode)
            return h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }
        }

        /// The parameter block's words 4–7: the salt and personalization, each zero-padded to 8 bytes.
        static func saltWords(_ salt: [UInt8], _ personalization: [UInt8]) -> [UInt32] {
            let bytes = salt + [UInt8](repeating: 0, count: 8 - salt.count) + personalization + [UInt8](repeating: 0, count: 8 - personalization.count)
            return (0..<4).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[4 * i + $1]) << (8 * $1) } }
        }

        static func blake2s(_ message: [UInt8], key: [UInt8] = [], count: Int = 32, salt: [UInt8] = [], personalization: [UInt8] = []) -> [UInt8] {
            let word0 = UInt32(count) | UInt32(key.count) << 8 | 1 << 16 | 1 << 24
            let parameters = [word0, 0, 0, 0] + saltWords(salt, personalization)
            return Array(hash(message, parameters: parameters, key: key).prefix(count))
        }

        static func blake2sp(_ message: [UInt8], key: [UInt8] = [], count: Int = 32, salt: [UInt8] = [], personalization: [UInt8] = []) -> [UInt8] {
            let word0 = UInt32(count) | UInt32(key.count) << 8 | 8 << 16 | 2 << 24
            let extra = saltWords(salt, personalization)
            var digests: [UInt8] = []
            for leaf in 0..<8 {
                var share: [UInt8] = []
                var offset = leaf * 64
                while offset < message.count {
                    share += message[offset..<min(offset + 64, message.count)]
                    offset += 512
                }
                digests += hash(share, parameters: [word0, 0, UInt32(leaf), 0x2000_0000] + extra, key: key, lastNode: leaf == 7)
            }
            return Array(hash(digests, parameters: [word0, 0, 0, 0x2001_0000] + extra, lastNode: true).prefix(count))
        }
    }
}
