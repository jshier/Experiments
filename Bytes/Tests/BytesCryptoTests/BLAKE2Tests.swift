import BytesCrypto
import BytesTestSupport
import Testing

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

    static func hex(_ digest: InlineArray<32, UInt8>) -> String {
        var text = ""
        for index in 0..<32 {
            let byte = digest[index]
            text += String(byte >> 4, radix: 16) + String(byte & 15, radix: 16)
        }
        return text
    }

    @Test func knownAnswers() {
        for vector in Self.known {
            let message = (0..<vector.length).map { UInt8($0) }
            #expect(Self.hex(BLAKE2s.hash(message.span.bytes)) == vector.blake2s, "BLAKE2s of \(vector.length) bytes")
            #expect(Self.hex(BLAKE2sp.hash(message.span.bytes)) == vector.blake2sp, "BLAKE2sp of \(vector.length) bytes")
        }
    }

    @Test func rfc7693() {
        // RFC 7693, appendix B: BLAKE2s-256("abc").
        let abc: [UInt8] = [0x61, 0x62, 0x63]
        #expect(Self.hex(BLAKE2s.hash(abc.span.bytes)) == "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")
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
            let expected = Reference.blake2sp(bytes)
            #expect(Self.hex(BLAKE2sp.hash(bytes.span.bytes)) == expected, "BLAKE2sp of \(length) bytes")
            var hash = BLAKE2sp()
            var offset = 0
            while offset < length {
                let piece = min(Int(random.next() % 700), length - offset)
                hash.update(bytes.span.bytes.extracting(offset..<(offset + piece)))
                offset += piece
            }
            #expect(Self.hex(hash.finalize()) == expected, "BLAKE2sp of \(length) bytes in pieces")
            var scalar = BLAKE2s()
            scalar.update(bytes.span.bytes.extracting(first: length / 3))
            scalar.update(bytes.span.bytes.extracting(droppingFirst: length / 3))
            #expect(Self.hex(scalar.finalize()) == Reference.blake2s(bytes), "BLAKE2s of \(length) bytes")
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
        #expect(Self.hex(hash.finalize()) == Reference.blake2sp(message))
    }

    /// A plain, independent BLAKE2s with a parameter block (RFC 7693's pseudocode), and BLAKE2sp written as the BLAKE2
    /// reference's `blake2sp.c` does it: whole messages, nothing shared with the code tested.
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

        static func hash(_ message: [UInt8], parameters: [UInt32], lastNode: Bool = false) -> [UInt8] {
            var h = zip(iv, parameters).map { $0 ^ $1 }
            var offset = 0
            while message.count - offset > 64 {
                compress(&h, message[offset..<(offset + 64)], UInt64(offset + 64), last: false, lastNode: false)
                offset += 64
            }
            compress(&h, message[offset...], UInt64(message.count), last: true, lastNode: lastNode)
            return h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }
        }

        static func blake2s(_ message: [UInt8]) -> String {
            hexString(hash(message, parameters: [0x0101_0020, 0, 0, 0, 0, 0, 0, 0]))
        }

        static func blake2sp(_ message: [UInt8]) -> String {
            var digests: [UInt8] = []
            for leaf in 0..<8 {
                var share: [UInt8] = []
                var offset = leaf * 64
                while offset < message.count {
                    share += message[offset..<min(offset + 64, message.count)]
                    offset += 512
                }
                digests += hash(share, parameters: [0x0208_0020, 0, UInt32(leaf), 0x2000_0000, 0, 0, 0, 0], lastNode: leaf == 7)
            }
            return hexString(hash(digests, parameters: [0x0208_0020, 0, 0, 0x2001_0000, 0, 0, 0, 0], lastNode: true))
        }

        static func hexString(_ bytes: [UInt8]) -> String {
            bytes.map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
        }
    }
}
