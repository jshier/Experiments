import Bytes
import BytesTestSupport
import Testing

@Suite struct BitPlaneTests {
    private static func words(_ planes: BitPlanes) -> [UInt64] { [planes.bit0, planes.bit1, planes.bit2, planes.bit3, planes.bit4, planes.bit5, planes.bit6, planes.bit7] }

    private static func expected(_ bytes: [UInt8]) -> [UInt64] {
        (0..<8).map { bit in bytes.indices.reduce(0) { $0 | UInt64(bytes[$1] >> UInt8(bit) & 1) << UInt64($1) } }
    }

    @Test func `each bit of 64 bytes, and masks of them`() {
        var random = SplitMix64(seed: 11)
        var blocks = (0..<200).map { _ in (0..<64).map { _ in UInt8(truncatingIfNeeded: random.next()) } }
        // Each bit alone, at each place.
        for place in 0..<64 { blocks += (0..<8).map { bit in (0..<64).map { $0 == place ? 1 << UInt8(bit) : 0 } } }
        blocks += [Array(repeating: 0, count: 64), Array(repeating: 0xFF, count: 64), Array(0..<64), Array(192...255)]
        for bytes in blocks {
            let block = bytes.span.bytes.interleavedByteBlock(at: 0), expected = Self.expected(bytes)
            #expect(Self.words(block.bitPlanes) == expected)
            #expect((0..<8).map(block.bit) == expected)
            let same: UInt64 = bytes.indices.reduce(0) { $0 | (bytes[$1] == bytes[5] ? 1 : 0) << UInt64($1) }
            #expect(block.mask { $0.matching(bytes[5]) } == same)
        }
    }

    /// Against the places one by one, over runs that cross words.
    @Test func `marks moved along, and over runs`() {
        var random = SplitMix64(seed: 12)
        for _ in 0..<2000 {
            // (A mark beside a run where another's end is would be the same bit twice, which an addition carries on: so, only on runs.)
            let words = 4, sparse = random.next() % 4
            var runs = (0..<words).map { _ in random.next() | (sparse == 0 ? ~0 : random.next()) }
            if sparse == 1 { runs[Int(random.next() % 4)] = ~0 }
            func isRun(_ place: Int) -> Bool { runs[place / 64] >> UInt64(place % 64) & 1 != 0 }
            // One mark a run at the most, at any place on it.
            var marks = [UInt64](repeating: 0, count: words), ends = marks, shifted = marks, isMarked = false, isPending = false
            for place in 0..<words * 64 {
                if !isRun(place) { isMarked = false }
                guard isRun(place), !isMarked, random.next() % 3 == 0 else { continue }
                marks[place / 64] |= 1 << UInt64(place % 64)
                isMarked = true
                if place + 1 < words * 64 { shifted[(place + 1) / 64] |= 1 << UInt64((place + 1) % 64) }
                let end = (place..<words * 64).first { !isRun($0) }
                if let end { ends[end / 64] |= 1 << UInt64(end % 64) } else { isPending = true }
            }
            var scan = RunScan(), shift = MarkShift()
            #expect((0..<words).map { scan.end(from: marks[$0], over: runs[$0]) } == ends)
            #expect(scan.isPending == isPending)
            #expect((0..<words).map { shift.next(marks[$0]) } == shifted)
            #expect(shift.isPending == (marks[words - 1] >> 63 != 0))
        }
    }

    @Test func `digits before an end`() {
        var random = SplitMix64(seed: 13)
        for count in 1...16 {
            for _ in 0..<200 {
                let digits = (0..<count).map { _ in UInt8(ascii: "0") + UInt8(random.next() % 10) }, before = (0..<16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                var text = before + digits + [UInt8(ascii: "7")]
                #expect(text.span.bytes.asciiDigits(before: 16 + count, count: count) == UInt64(String(decoding: digits, as: UTF8.self)))
                // Any other byte in any place of them.
                let place = 16 + Int(random.next() % UInt64(count)), byte = UInt8(truncatingIfNeeded: random.next())
                text[place] = byte
                #expect((text.span.bytes.asciiDigits(before: 16 + count, count: count) == nil) == !(0x30...0x39).contains(byte))
            }
        }
    }

    @Test func `arrays made in place`() {
        for count in [0, 1, 2, 7, 1000] {
            var order: [Int] = []
            let strings = [String](exactCount: count) { index in
                order.append(index)
                return "element \(index), which has memory of its own"
            }
            #expect(strings == (0..<count).map { "element \($0), which has memory of its own" })
            #expect(order == Array(0..<count))
        }
    }
}
