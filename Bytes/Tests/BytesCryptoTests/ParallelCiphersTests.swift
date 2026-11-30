import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import CryptoKit
import Foundation
import Testing

/// The multi-core forms against the serial ones: the same ciphertext, tag, and counter, for lengths around the split
/// (whole chunks, a short last chunk, a last partial block) and lane counts that divide them unevenly; a forged tag
/// leaves the ciphertext as it was.
@Suite struct ParallelCiphersTests {
    /// Just over two minimum chunks, with odd tails, at a few lane counts.
    static let lengths = [2 * 65_536, 2 * 65_536 + 1, 2 * 65_536 + 15, 2 * 65_536 + 16 + 5, 200_003, 3 * 65_536 + 128]
    /// Uneven splits, and counts the API clamps (0 and 1 run serially, 33 and 1000 cap at 32).
    static let laneCounts = [0, 1, 2, 3, 7, 33, 1000]

    @Test func aesGCMMatchesSerial() throws { try Self.aesGCM(lengths: Self.lengths, lanes: Self.laneCounts) }
    @Test func chaCha20Poly1305MatchesSerial() throws { try Self.chaCha(lengths: Self.lengths, lanes: Self.laneCounts) }
    @Test func counterModeMatchesSerial() { Self.counterMode(lengths: Self.lengths, lanes: Self.laneCounts) }

    /// Below two minimum chunks the parallel forms are the serial ones.
    @Test func shortMessagesStaySerial() throws { try Self.aesGCM(lengths: [0, 1, 100, 131_071], lanes: [8]) }

    static func aesGCM(lengths: [Int], lanes: [Int]) throws {
        var rng = SplitMix64(seed: 0x6763_6D70)
        for keyLength in [16, 24, 32] {
            let key = rng.bytes(keyLength)
            let aead = AESGCM(key: key.span.bytes)
            for length in lengths {
                for laneCount in lanes {
                    let nonce = rng.bytes(12), aad = rng.bytes(length % 41), plaintext = rng.bytes(length)
                    var serial = plaintext, parallel = plaintext
                    let serialTag = seal(&serial) { aead.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }
                    let parallelTag = seal(&parallel) { aead.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes: laneCount) }
                    let label = "AES-\(keyLength * 8)-GCM, \(length) bytes, \(laneCount) lanes"
                    #expect(parallel == serial, "\(label)")
                    #expect(parallelTag == serialTag, "\(label)")
                    // And against CryptoKit, so a defect the two forms share can't pass.
                    let reference = try CryptoKit.AES.GCM.seal(
                        plaintext, using: SymmetricKey(data: key), nonce: CryptoKit.AES.GCM.Nonce(data: nonce), authenticating: aad
                    )
                    #expect(parallel == Array(reference.ciphertext) && parallelTag == Array(reference.tag), "\(label): CryptoKit")
                    // A forged tag: refused, the ciphertext as it was; the real one opens.
                    var forged = serialTag
                    forged[3] ^= 0x10
                    var opened = serial
                    #expect(throws: BytesError.mismatch) {
                        try open(&opened) { span throws(BytesError) in
                            try aead.open(&span, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: forged.span.bytes, lanes: laneCount)
                        }
                    }
                    #expect(opened == serial, "\(label): restored")
                    try open(&opened) { span throws(BytesError) in
                        try aead.open(&span, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: serialTag.span.bytes, lanes: laneCount)
                    }
                    #expect(opened == plaintext, "\(label): opened")
                }
            }
        }
    }

    static func chaCha(lengths: [Int], lanes: [Int]) throws {
        var rng = SplitMix64(seed: 0x6363_7030)
        let aead = ChaCha20Poly1305(key: rng.bytes(32).span.bytes)
        for length in lengths {
            for laneCount in lanes {
                let nonce = rng.bytes(12), aad = rng.bytes(length % 41), plaintext = rng.bytes(length)
                var serial = plaintext, parallel = plaintext
                let serialTag = seal(&serial) { aead.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }
                let parallelTag = seal(&parallel) { aead.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes: laneCount) }
                let label = "ChaCha20-Poly1305, \(length) bytes, \(laneCount) lanes"
                #expect(parallel == serial, "\(label)")
                #expect(parallelTag == serialTag, "\(label)")
                var forged = serialTag
                forged[9] ^= 0x01
                var opened = serial
                #expect(throws: BytesError.mismatch) {
                    try open(&opened) { span throws(BytesError) in
                        try aead.open(&span, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: forged.span.bytes, lanes: laneCount)
                    }
                }
                #expect(opened == serial, "\(label): restored")
                try open(&opened) { span throws(BytesError) in
                    try aead.open(&span, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: serialTag.span.bytes, lanes: laneCount)
                }
                #expect(opened == plaintext, "\(label): opened")
            }
        }
    }

    /// Every counter layout, from starts just below their wrapping points, then a second call continuing the stream
    /// (the counter and pending keystream left as the serial form leaves them).
    static func counterMode(lengths: [Int], lanes: [Int]) {
        var rng = SplitMix64(seed: 0x6374_7270)
        let aes = BytesCrypto.AES(key: rng.bytes(16).span.bytes)
        var nearWrap = [UInt8](repeating: 0xFF, count: 16)
        nearWrap[15] = 0xF0 // big-endian counters a few blocks below wrapping
        let counters: [(String, BytesCrypto.AES.Counter)] = [
            ("little-endian 128", BytesCrypto.AES.Counter(littleEndianFrom: UInt64.max - 3)),
            ("big-endian 32", BytesCrypto.AES.Counter(bigEndian32BitCounterIn: nearWrap.span.bytes)),
            ("big-endian 64", BytesCrypto.AES.Counter(bigEndian64BitCounterIn: nearWrap.span.bytes)),
        ]
        for (name, start) in counters {
            for length in lengths {
                for laneCount in lanes {
                    let input = rng.bytes(length), more = rng.bytes(37)
                    var serial = input, parallel = input
                    var serialCounter = start, parallelCounter = start
                    xor(&serial) { aes.counterMode(&$0, counter: &serialCounter) }
                    xor(&parallel) { aes.counterMode(&$0, counter: &parallelCounter, lanes: laneCount) }
                    #expect(parallel == serial, "\(name), \(length) bytes, \(laneCount) lanes")
                    var serialMore = more, parallelMore = more
                    xor(&serialMore) { aes.counterMode(&$0, counter: &serialCounter) }
                    xor(&parallelMore) { aes.counterMode(&$0, counter: &parallelCounter) }
                    #expect(parallelMore == serialMore, "\(name), \(length) bytes, \(laneCount) lanes: continued")
                }
            }
        }
    }

    /// The general product mod 2¹³⁰ − 5 that combines lanes' Poly1305 accumulators, against schoolbook arithmetic, on
    /// inputs up to 2¹³² with every limb at its extremes (the combining step's sums reach past 2¹³¹), and random ones.
    @Test func poly1305ProductMatchesReference() {
        let max = UInt64.max
        var values: [(UInt64, UInt64, UInt64)] = [
            (0, 0, 0), (1, 0, 0), (max, max, 3), (max, max, 15), (max - 5, max, 3), (max - 4, max, 3), (0, 0, 4),
            (max, 0, 0), (0, max, 0), (1 << 63, 1 << 63, 2), (0x3FF_FFFF, 0, 0), (max, max, 0),
        ]
        var rng = SplitMix64(seed: 0x706F_6C79)
        for _ in 0..<400 {
            values.append((rng.next(), rng.next(), rng.next() & 15))
        }
        for a in values {
            for b in values.prefix(40) {
                let ours = Self.canonical(Poly1305.multiply(a, b))
                let reference = Self.referenceProduct(a, b)
                #expect(ours == reference, "\(a) × \(b)")
            }
        }
    }

    /// (h0, h1, h2) as the 192-bit integer's words, reduced fully mod p = 2¹³⁰ − 5.
    static func canonical(_ x: (UInt64, UInt64, UInt64)) -> [UInt64] {
        reduce([x.0, x.1, x.2, 0, 0, 0])
    }

    /// a·b mod p by schoolbook multiplication and repeated folding (2¹³⁰ ≡ 5), then subtracting p.
    static func referenceProduct(_ a: (UInt64, UInt64, UInt64), _ b: (UInt64, UInt64, UInt64)) -> [UInt64] {
        let x = [a.0, a.1, a.2], y = [b.0, b.1, b.2]
        var product = [UInt64](repeating: 0, count: 6)
        for i in 0..<3 {
            var carry: UInt64 = 0
            for j in 0..<3 {
                let wide = UInt128(x[i]) * UInt128(y[j]) + UInt128(product[i + j]) + UInt128(carry)
                product[i + j] = UInt64(truncatingIfNeeded: wide)
                carry = UInt64(truncatingIfNeeded: wide >> 64)
            }
            product[i + 3] = carry
        }
        return reduce(product)
    }

    /// A six-word integer mod 2¹³⁰ − 5: fold the bits from 130 up (times 5) until they're gone, then subtract p once
    /// if needed. Returns three words.
    static func reduce(_ words: [UInt64]) -> [UInt64] {
        var value = words
        while value[2] >> 2 != 0 || value[3] != 0 || value[4] != 0 || value[5] != 0 {
            // high = value >> 130, low = value mod 2¹³⁰; value = low + 5·high.
            var high = [UInt64](repeating: 0, count: 6)
            for index in 0..<4 {
                let word = (index + 2 < 6 ? value[index + 2] >> 2 : 0) | (index + 3 < 6 ? value[index + 3] << 62 : 0)
                high[index] = word
            }
            var low = [value[0], value[1], value[2] & 3, 0, 0, 0]
            var carry: UInt128 = 0
            for index in 0..<6 {
                let sum = UInt128(low[index]) + UInt128(high[index]) * 5 + carry
                low[index] = UInt64(truncatingIfNeeded: sum)
                carry = sum >> 64
            }
            value = low
        }
        // Below 2¹³⁰: subtract p = 2¹³⁰ − 5 if at least p.
        let p: [UInt64] = [UInt64.max - 4, UInt64.max, 3]
        let atLeastP = value[2] > p[2] || (value[2] == p[2] && (value[1] > p[1] || (value[1] == p[1] && value[0] >= p[0])))
        if atLeastP {
            var borrow: UInt64 = 0
            for index in 0..<3 {
                let (d1, o1) = value[index].subtractingReportingOverflow(p[index])
                let (d2, o2) = d1.subtractingReportingOverflow(borrow)
                value[index] = d2
                borrow = (o1 || o2) ? 1 : 0
            }
        }
        return Array(value.prefix(3))
    }

    static func seal(_ bytes: inout [UInt8], _ body: (inout MutableRawSpan) -> InlineArray<16, UInt8>) -> [UInt8] {
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let tag = body(&raw)
        return (0..<16).map { tag[$0] }
    }

    static func open(_ bytes: inout [UInt8], _ body: (inout MutableRawSpan) throws(BytesError) -> Void) throws(BytesError) {
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        try body(&raw)
    }

    static func xor(_ bytes: inout [UInt8], _ body: (inout MutableRawSpan) -> Void) {
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        body(&raw)
    }
}

/// Longer messages and more lanes, up to the maximum.
@Suite(.bulk) struct ParallelCiphersBulkTests {
    static let lengths = [1 << 20, (1 << 20) + 13, 5 * 65_536 + 999, 4 << 20]
    static let laneCounts = [4, 10, 32]

    @Test func aesGCMMatchesSerial() throws { try ParallelCiphersTests.aesGCM(lengths: Self.lengths, lanes: Self.laneCounts) }
    @Test func chaCha20Poly1305MatchesSerial() throws { try ParallelCiphersTests.chaCha(lengths: Self.lengths, lanes: Self.laneCounts) }
    @Test func counterModeMatchesSerial() { ParallelCiphersTests.counterMode(lengths: Self.lengths, lanes: Self.laneCounts) }
}
