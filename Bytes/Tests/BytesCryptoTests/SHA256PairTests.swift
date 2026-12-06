import Bytes
import BytesCrypto
import BytesTestSupport
import CryptoKit
import Foundation
import Testing

// Two SHA-256 messages hashed together (`SHA256.compress(_:blocks:_:blocks:)`, `SHA256.update(_:with:_:with:)`, and
// HMAC's two-message update) against one at a time: the block function on equal runs (and the portable one), every
// pair of lengths through three blocks and a bit from fresh hashes, partial blocks before and bytes after, RFC 4231's
// HMAC vectors, and long, very unequal messages against CryptoKit.

@Suite struct SHA256PairTests {
    /// `bytes` hashed by one-stream updates in pieces split at `splits`, then finished.
    static func digest(_ bytes: [UInt8], splits: [Int] = []) -> [UInt8] {
        hashed(SHA256.self, bytes, splits: splits)
    }

    static func finish(_ hash: inout SHA256) -> [UInt8] {
        hash.finalize().array
    }

    @Test(arguments: [0, 1, 2, 7, 33])
    func blockFunctionMatchesOneStream(blocks: Int) {
        var rng = SplitMix64(seed: UInt64(blocks) &+ 256)
        let first = rng.bytes(64 * blocks), second = rng.bytes(64 * blocks)
        var pairedFirst = SHA256().state, pairedSecond = SHA256().state
        // From states other than the initial one too: the pair must carry each state in, not reset it.
        for _ in 0..<2 {
            SHA256.compress(&pairedFirst, blocks: first.span.bytes, &pairedSecond, blocks: second.span.bytes)
        }
        var oneFirst = SHA256().state, oneSecond = SHA256().state
        var portableFirst = SHA256().state, portableSecond = SHA256().state
        for _ in 0..<2 {
            SHA256.compress(&oneFirst, blocks: first.span.bytes)
            SHA256.compress(&oneSecond, blocks: second.span.bytes)
            SHA256.compressPortably(&portableFirst, blocks: first.span.bytes)
            SHA256.compressPortably(&portableSecond, blocks: second.span.bytes)
        }
        #expect(pairedFirst == oneFirst && pairedSecond == oneSecond, "\(blocks) blocks")
        #expect(pairedFirst == portableFirst && pairedSecond == portableSecond, "\(blocks) blocks")
    }

    /// Every pair of lengths from 0 through 200 bytes (the common whole blocks 0–3, either one longer, tails of every
    /// size, the padding in the last block or one more), from fresh hashes.
    @Test func everyPairOfLengths() {
        var rng = SplitMix64(seed: 2)
        let first = rng.bytes(200), second = rng.bytes(200)
        let firstDigests = (0...200).map { Self.digest(Array(first[..<$0])) }
        let secondDigests = (0...200).map { Self.digest(Array(second[..<$0])) }
        var failures = 0
        for firstCount in 0...200 {
            for secondCount in 0...200 {
                var a = SHA256(), b = SHA256()
                SHA256.update(&a, with: first.span.bytes.extracting(first: firstCount), &b, with: second.span.bytes.extracting(first: secondCount))
                if Self.finish(&a) != firstDigests[firstCount] || Self.finish(&b) != secondDigests[secondCount] {
                    failures += 1
                    if failures <= 5 { Issue.record("lengths \(firstCount) and \(secondCount)") }
                }
            }
        }
        #expect(failures == 0)
    }

    /// Partial blocks before the pair (completed alone, or not completed), lengths around block boundaries, and bytes
    /// after it (the tails each kept): the same digests as one-stream updates split at the same places.
    @Test func partialBlocksBeforeAndBytesAfter() {
        var rng = SplitMix64(seed: 3)
        let first = rng.bytes(400), second = rng.bytes(400)
        let lengths = [0, 1, 2, 30, 55, 56, 63, 64, 65, 100, 127, 128, 129, 192, 200]
        for prefixes in [(0, 0), (1, 0), (0, 63), (31, 17), (63, 1), (64, 5)] {
            for firstCount in lengths {
                for secondCount in lengths {
                    var a = SHA256(), b = SHA256()
                    a.update(first.span.bytes.extracting(first: prefixes.0))
                    b.update(second.span.bytes.extracting(first: prefixes.1))
                    let firstEnd = prefixes.0 + firstCount, secondEnd = prefixes.1 + secondCount
                    SHA256.update(
                        &a, with: first.span.bytes.extracting(prefixes.0..<firstEnd), &b, with: second.span.bytes.extracting(prefixes.1..<secondEnd)
                    )
                    a.update(first.span.bytes.extracting(firstEnd..<(firstEnd + 70)))
                    b.update(second.span.bytes.extracting(secondEnd..<(secondEnd + 70)))
                    let context = "prefixes \(prefixes), lengths \(firstCount) and \(secondCount)"
                    #expect(Self.finish(&a) == Self.digest(Array(first[..<(firstEnd + 70)]), splits: [prefixes.0, firstEnd]), "\(context)")
                    #expect(Self.finish(&b) == Self.digest(Array(second[..<(secondEnd + 70)]), splits: [prefixes.1, secondEnd]), "\(context)")
                }
            }
        }
    }

    /// RFC 4231's HMAC-SHA256 test cases 1, 2, 6, and 7, every two in both orders and each with itself (7's two whole
    /// blocks, the only ones two of these have in common, through the two-stream block function; identical messages
    /// can't show one stream reading the other's words, which the tests above can).
    @Test func hmacPublishedVectors() {
        let longKey = [UInt8](repeating: 0xAA, count: 131)
        let cases: [(key: [UInt8], message: [UInt8], mac: String)] = [
            ([UInt8](repeating: 0x0B, count: 20), Array("Hi There".utf8), "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
            (Array("Jefe".utf8), Array("what do ya want for nothing?".utf8), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
            (longKey, Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"),
            (
                longKey,
                Array(("This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed "
                        + "before being used by the HMAC algorithm.").utf8),
                "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"
            ),
        ]
        for i in cases.indices {
            for j in cases.indices {
                let (one, other) = (cases[i], cases[j]) // Locals, whose spans outlive the calls.
                var first = HMAC<SHA256>(key: one.key.span.bytes), second = HMAC<SHA256>(key: other.key.span.bytes)
                HMAC.update(&first, with: one.message.span.bytes, &second, with: other.message.span.bytes)
                #expect(first.finalize() == hex(cases[i].mac), "case \(i) with \(j)")
                #expect(second.finalize() == hex(cases[j].mac), "case \(j) with \(i)")
            }
        }
    }

    /// Random runs of single and paired updates across three hashes (lengths at block edges, zero included): a pair
    /// after a pair with partial blocks kept, a hash paired with each of the others, and a copy finished before its
    /// original, against CryptoKit.
    @Test func mixedSingleAndPairedUpdates() {
        var rng = SplitMix64(seed: 77)
        let edges = [0, 0, 1, 55, 56, 63, 64, 65, 119, 120, 127, 128, 129, 191, 192, 193, 1_000, 4_096, 4_097]
        for round in 0..<400 {
            var hashes = [SHA256(), SHA256(), SHA256()]
            var messages: [[UInt8]] = [[], [], []]
            for _ in 0..<Int(rng.next() % 12) {
                func length() -> Int { rng.next() % 3 == 0 ? Int(rng.next() % 300) : edges[Int(rng.next() % UInt64(edges.count))] }
                let i = Int(rng.next() % 3), j = Int(rng.next() % 3)
                let a = rng.bytes(length()), b = rng.bytes(length())
                if i == j || rng.next() % 4 == 0 {
                    hashes[i].update(a.span.bytes)
                    messages[i] += a
                } else {
                    var first = hashes[i], second = hashes[j]
                    SHA256.update(&first, with: a.span.bytes, &second, with: b.span.bytes)
                    hashes[i] = first
                    hashes[j] = second
                    messages[i] += a
                    messages[j] += b
                }
            }
            for i in 0..<3 {
                var copy = hashes[i]
                let expected = Array(CryptoKit.SHA256.hash(data: messages[i]))
                #expect(copy.finalize().array == expected, "round \(round), hash \(i), a copy")
                #expect(hashes[i].finalize().array == expected, "round \(round), hash \(i)")
            }
        }
    }

    /// Long messages, equal and very unequal (one empty, one a block, odd lengths of a megabyte), against CryptoKit's
    /// HMAC.
    static let longLengths: [(Int, Int)] = [
        (1_048_576, 1_048_576), (1_048_576, 0), (0, 1_048_577), (1_048_589, 65), (64, 1_048_577), (300_001, 299_999),
    ]

    @Test(arguments: longLengths)
    func hmacLongAndUnequal(_ lengths: (Int, Int)) {
        var rng = SplitMix64(seed: UInt64(lengths.0 &* 3 &+ lengths.1))
        let firstKey = rng.bytes(32), secondKey = rng.bytes(32)
        let first = rng.bytes(lengths.0), second = rng.bytes(lengths.1)
        var a = HMAC<SHA256>(key: firstKey.span.bytes), b = HMAC<SHA256>(key: secondKey.span.bytes)
        HMAC.update(&a, with: first.span.bytes, &b, with: second.span.bytes)
        #expect(a.finalize() == Array(CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: first, using: SymmetricKey(data: firstKey))))
        #expect(b.finalize() == Array(CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: second, using: SymmetricKey(data: secondKey))))
    }
}
