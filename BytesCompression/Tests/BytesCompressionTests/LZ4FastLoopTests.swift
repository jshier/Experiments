import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Testing

/// `LZ4Decoder`'s fast loop, whose copies write up to 63 bytes past a sequence and stop short of the buffers' ends for it: hand-made
/// sequences of every kind, each ending at every distance from the ends that matters, between guards that must come back untouched
/// (and in exact allocations, so that `--sanitize=address` catches reads).
@Suite struct LZ4FastLoopTests {
    /// Decodes `block` into `capacity` bytes, `size` of them its own, and checks what came of it: `expected`, or a failure (`nil`).
    static func check(_ block: [UInt8], size: Int, capacity: Int? = nil, expected: [UInt8]?, _ name: @autoclosure () -> String) {
        let (result, output, intact) = guardedDecode(block, capacity: capacity ?? size) { input, output throws(BytesError) in
            try LZ4Decoder().decompressRaw(input, into: &output, decodedSize: size)
            return output.byteCount
        }
        #expect(intact, "\(name()): wrote outside")
        if let expected {
            #expect(result == .success(size) && output == expected, "\(name()): \(result)")
        } else {
            #expect((try? result.get()) == nil, "\(name()): decoded")
        }
    }

    /// Every offset from 1 to 40, under and past the moves' 8 and 16 bytes, with matches on both sides of each length the copies change
    /// at, followed by enough to stay in the fast loop, by a few bytes, and by nothing.
    @Test(arguments: 1...40) func everyShortOffset(offset: Int) {
        let history = SampleBytes.random(offset, seed: UInt64(offset))
        for matchLength in [4, 8, 9, 16, 17, 18, 19, 20, 32, 33, 63, 64, 65, 80, 129, 300] {
            let matched = lz4Expected(history: [], history, offset: offset, matchLength: matchLength)
            // A second match reads what the first one's moves left past its end, had they been wrong, and the first one itself.
            let twice = lz4Expected(history: matched, [7], offset: min(matched.count, matchLength + 1), matchLength: 18)
            let start = lz4Sequence(history, offset: offset, matchLength: matchLength)
                + lz4Sequence([7], offset: min(matched.count, matchLength + 1), matchLength: 18)
            for count in [0, 5, 200] {
                let tail = SampleBytes.random(count, seed: 5)
                let expected = twice + tail
                Self.check(start + lz4Sequence(tail, offset: nil), size: expected.count, expected: expected, "\(offset), \(matchLength), \(count) after")
            }
        }
    }

    /// Sequences of every kind ending at each distance from the buffers' ends, 0 to 100 bytes: where the fast loop leaves off.
    @Test func everyDistanceFromTheEnds() {
        let history = SampleBytes.random(70, seed: 1)
        let first = lz4Sequence(history, offset: 70, matchLength: 4)
        let start = lz4Expected(history: [], history, offset: 70, matchLength: 4)
        for literalCount in [0, 1, 14, 15, 16, 64, 65, 130] {
            let literals = SampleBytes.random(literalCount, seed: 2)
            for (offset, matchLength) in [(1, 4), (1, 70), (9, 18), (16, 18), (17, 66), (64, 18), (70, 19), (70, 64), (70, 65)] {
                let block = first + lz4Sequence(literals, offset: offset, matchLength: matchLength)
                let decoded = lz4Expected(history: start, literals, offset: offset, matchLength: matchLength)
                for distance in 0...100 {
                    let tail = [UInt8](repeating: UInt8(distance), count: distance)
                    let expected = decoded + tail
                    let whole = block + lz4Sequence(tail, offset: nil)
                    Self.check(whole, size: expected.count, expected: expected, "\(literalCount), \(offset), \(matchLength), \(distance) from the end")
                    // Told a size that ends inside the last sequences, in a buffer with room after it: refused, not passed.
                    if distance % 9 == 0 { Self.check(whole, size: expected.count - 1 - distance, capacity: expected.count + 64, expected: nil, "one short") }
                }
            }
        }
    }

    /// Blocks of random sequences, short and long mixed: decoded whole in an exact buffer and with room after, and cut at every byte,
    /// which fails.
    @Test func randomSequences() {
        var generator = SplitMix64(seed: 77)
        func random(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(generator.next() % UInt64(range.count)) }
        for round in 0..<40 {
            var block: [UInt8] = []
            var expected: [UInt8] = []
            for _ in 0..<random(1...20) {
                let literals = SampleBytes.random(random(0...3) == 0 ? random(15...300) : random(expected.isEmpty ? 1...14 : 0...14), seed: generator.next())
                let offset = random(1...min(expected.count + literals.count, random(0...1) == 0 ? 40 : 65535))
                let matchLength = random(0...3) == 0 ? random(19...600) : random(4...18)
                block += lz4Sequence(literals, offset: offset, matchLength: matchLength)
                expected = lz4Expected(history: expected, literals, offset: offset, matchLength: matchLength)
            }
            let tail = SampleBytes.random(random(1...40), seed: 3)
            block += lz4Sequence(tail, offset: nil)
            expected += tail
            Self.check(block, size: expected.count, expected: expected, "round \(round)")
            Self.check(block, size: expected.count, capacity: expected.count + 200, expected: expected, "round \(round), with room")
            for cut in 0..<block.count where cut < 200 || cut % 7 == 0 || cut > block.count - 100 {
                Self.check(Array(block[..<cut]), size: expected.count, expected: nil, "round \(round), cut at \(cut)")
            }
        }
    }

    /// Offsets of 0 and past the output's start, and lengths whose bytes go on to the input's end, in the middle of a block (the fast
    /// loop's to refuse).
    @Test func malformedSequences() {
        let history = SampleBytes.random(100, seed: 4)
        let first = lz4Sequence(history, offset: 100, matchLength: 50)
        let after = lz4Sequence(SampleBytes.random(300, seed: 5), offset: nil)
        for literalCount in [0, 14, 15, 80] {
            let literals = SampleBytes.random(literalCount, seed: 6)
            for matchLength in [4, 18, 19, 100] {
                let size = 150 + literalCount + matchLength + 300
                for offset in [0, 151 + literalCount, 65535] {
                    let block = first + lz4Sequence(literals, offset: offset, matchLength: matchLength) + after
                    Self.check(block, size: size, expected: nil, "\(literalCount), \(offset), \(matchLength)")
                }
                // The farthest there is.
                let expected = lz4Expected(history: lz4Expected(history: [], history, offset: 100, matchLength: 50), literals, offset: 150 + literalCount, matchLength: matchLength)
                let block = first + lz4Sequence(literals, offset: 150 + literalCount, matchLength: matchLength) + after
                Self.check(block, size: size, expected: expected + SampleBytes.random(300, seed: 5), "\(literalCount), \(matchLength), the first byte")
            }
        }
        for token in [0xF0, 0x0F, 0xFF] as [UInt8] {
            let block = first + [token] + (token < 0x10 ? [1, 0] : []) + [UInt8](repeating: 255, count: 200)
            for size in [150, 400, 100_000] { Self.check(block, size: size, expected: nil, "\(token) without an end") }
        }
    }
}
