import Bytes
import BytesTestSupport
import Testing

/// `UInt64.prefixXOR` and `RawSpan.asciiDigitRun(at:)`, against loops.
@Suite struct BitMaskTests {
    @Test func `each bit is the XOR of those up to it`() {
        var random = SplitMix64(seed: 1)
        for bits in [0, 1, .max, 1 << 63, 0b0100_0010] + (0..<200).map({ _ in random.next() & random.next() }) as [UInt64] {
            var expected: UInt64 = 0
            for index in 0..<64 where (bits & (.max >> UInt64(63 - index))).nonzeroBitCount & 1 == 1 { expected |= 1 << UInt64(index) }
            #expect(bits.prefixXOR == expected)
        }
    }

    @Test func `digits up to whatever follows them`() {
        let digits = Array("98765432109876543210123".utf8)
        for count in 0...digits.count {
            for start in [0, 1, 7, 9] {
                // Every byte next to the digits, one with its high bit set, and the span's end. (`0xFF` carries out of its byte in the check.)
                for after in [[], [0x2F], [0x3A], [0xB0], [0xFF, 0x31], [0x2C, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39], [0x00], [0x20, 0xFF]] as [[UInt8]] {
                    let text = Array(repeating: 0x39, count: start) + digits[..<count] + after
                    let run = text.span.bytes.asciiDigitRun(at: start)
                    #expect(run.end == start + count)
                    #expect(run.value == digits[..<count].reduce(0) { $0 &* 10 &+ UInt64($1 - 0x30) })
                }
            }
        }
    }
}
