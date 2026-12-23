import Bytes
import BytesTestSupport
import Testing

@Suite struct ByteSumTests {
    /// Every length across the 32- and 64-byte steps, at every alignment, against the plain sum.
    @Test func sumsMatchTheDefinition() {
        let bytes = SampleBytes.random(700)
        for start in 0..<17 {
            for end in start...600 {
                #expect(bytes.span.bytes.extracting(start..<end).byteSum() == bytes[start..<end].reduce(0) { $0 + UInt64($1) })
            }
        }
    }

    /// All 0xFF, long enough to pass every accumulator's limit.
    @Test func largestBytesDontOverflow() {
        let count = (1 << 24) + 65
        let bytes = [UInt8](repeating: 0xFF, count: count)
        #expect(bytes.span.bytes.byteSum() == UInt64(count) * 255)
    }

    private static func copied(_ source: [UInt8], upTo byte: UInt8, room: Int) -> (count: Int, output: [UInt8]) {
        var buffer = [UInt8](repeating: 0xEE, count: room)
        let count = buffer.withOutputRawSpan { output in output.append(copying: source.span.bytes, upTo: byte) }
        return (count, Array(buffer[..<count]))
    }

    /// The byte at every place, or nowhere, in sources and outputs of every length around the 16-byte step.
    @Test func copiesUpToTheByte() {
        for length in 0...50 {
            for place in 0...length {
                var source = (0..<length).map { UInt8($0 + 1) }
                if place < length { source[place] = 0x90 }
                for room in [0, 1, 15, 16, 17, 31, 33, 64] {
                    let expected = min(place, room)
                    let (count, output) = Self.copied(source, upTo: 0x90, room: room)
                    #expect(count == expected)
                    #expect(output == Array(source[..<expected]))
                }
            }
        }
    }
}
