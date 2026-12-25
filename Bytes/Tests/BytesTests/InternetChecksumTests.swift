import Bytes
import BytesTestSupport
import Testing

struct InternetChecksumTests {
    /// RFC 1071's words, one after the other, with a carry at a time.
    private static func reference(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        for index in stride(from: 0, to: bytes.count, by: 2) {
            sum += UInt32(bytes[index]) << 8 | (index + 1 < bytes.count ? UInt32(bytes[index + 1]) : 0)
            if sum > 0xFFFF { sum -= 0xFFFF }
        }
        return ~UInt16(sum)
    }

    @Test func `known sums`() {
        // RFC 1071 §3's example: 0001 f203 f4f5 f6f7 sum up to ddf2.
        let example: [UInt8] = [0x00, 0x01, 0xF2, 0x03, 0xF4, 0xF5, 0xF6, 0xF7]
        #expect(InternetChecksum.checksum(example.span.bytes) == ~0xDDF2)
        // An IPv4 header, and the same with its checksum in place.
        var header: [UInt8] = [0x45, 0, 0, 0x73, 0, 0, 0x40, 0, 0x40, 0x11, 0, 0, 0xC0, 0xA8, 0, 1, 0xC0, 0xA8, 0, 0xC7]
        #expect(InternetChecksum.checksum(header.span.bytes) == 0xB861)
        (header[10], header[11]) = (0xB8, 0x61)
        #expect(InternetChecksum.checksum(header.span.bytes) == 0)
        #expect(InternetChecksum.checksum([UInt8]().span.bytes) == 0xFFFF)
    }

    @Test func `every length, and every way to cut it`() {
        for count in 0...200 {
            let bytes = SampleBytes.random(count, seed: UInt64(count)), expected = Self.reference(bytes)
            #expect(InternetChecksum.checksum(bytes.span.bytes) == expected, "\(count) bytes")
            for cut in 0...count {
                var checksum = InternetChecksum()
                checksum.update(bytes.span.bytes.extracting(..<cut))
                checksum.update(bytes.span.bytes.extracting(cut...))
                guard checksum.value != expected else { continue }
                Issue.record("\(count) bytes cut at \(cut)")
            }
        }
    }

    /// As many carries as can be.
    @Test(arguments: [65535, 65536, 65537, 1 << 20]) func `all ones`(count: Int) {
        let bytes = [UInt8](repeating: 0xFF, count: count)
        #expect(InternetChecksum.checksum(bytes.span.bytes) == Self.reference(bytes))
    }

    @Test func `a part that stays the same is summed up once`() {
        let payload = SampleBytes.random(1001, seed: 7)
        var same = InternetChecksum()
        same.update(payload.span.bytes)
        // (Of an odd length: it comes last in the message, and so has to be added last, or have a zero after it.)
        same.update(([0] as [UInt8]).span.bytes)
        for number in 0..<50 {
            let header = SampleBytes.random(16, seed: UInt64(number))
            var checksum = same
            checksum.update(header.span.bytes)
            #expect(checksum.value == Self.reference(header + payload))
        }
    }
}
