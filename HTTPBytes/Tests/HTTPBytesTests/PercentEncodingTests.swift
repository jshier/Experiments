import Bytes
import BytesTestSupport
import HTTPBytes
import Testing

struct PercentEncodingTests {
    /// One byte at a time, the plain way.
    private func reference(_ bytes: [UInt8], keeping kept: (UInt8) -> Bool, spacesAsPlus: Bool) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return bytes.flatMap { byte -> [UInt8] in
            if spacesAsPlus, byte == 0x20 { return [0x2B] }
            return kept(byte) ? [byte] : [0x25, digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        }
    }

    private func encoded(_ bytes: [UInt8], keeping kept: HTTPPercentEncoding.ByteSet = .unreserved, spacesAsPlus: Bool = false) -> [UInt8] {
        var output = Array("before ".utf8)
        HTTPPercentEncoding.append(bytes.span.bytes, keeping: kept, spacesAsPlus: spacesAsPlus, to: &output)
        #expect(output.starts(with: "before ".utf8))
        return Array(output.dropFirst(7))
    }

    @Test func everyByte() {
        let all = Array(UInt8.min...UInt8.max), unreserved = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~".utf8)
        let quoted = Set("\r\n\"".utf8)
        #expect(encoded(all) == reference(all, keeping: unreserved.contains, spacesAsPlus: false))
        #expect(encoded(all, spacesAsPlus: true) == reference(all, keeping: unreserved.contains, spacesAsPlus: true))
        #expect(encoded(all, keeping: .unreserved.union(.init("/ ")), spacesAsPlus: true)
            == reference(all, keeping: { unreserved.contains($0) || $0 == 0x2F }, spacesAsPlus: true))
        #expect(encoded(all, keeping: .init("\r\n\"").inverted) == reference(all, keeping: { !quoted.contains($0) }, spacesAsPlus: false))
        #expect(encoded(all, keeping: HTTPPercentEncoding.ByteSet(0x00...0x1F).inverted) == reference(all, keeping: { $0 >= 0x20 }, spacesAsPlus: false))
        #expect(encoded([]) == [])
    }

    /// Runs of every length around one another, and back through the decoder.
    @Test func runs() {
        var random = SplitMix64(seed: 7)
        for count in 0..<200 {
            let bytes = (0..<count).map { _ in UInt8.random(in: 0...9, using: &random) == 0 ? UInt8.random(in: 0...255, using: &random) : 0x61 }
            let result = encoded(bytes)
            #expect(result == reference(bytes, keeping: HTTPPercentEncoding.ByteSet.unreserved.contains, spacesAsPlus: false))
            #expect(HTTPPercentEncoding.decodedLeniently(result.span.bytes) == bytes)
        }
    }

    @Test(arguments: [("%41%zz%4", "A%zz%4"), ("%", "%"), ("%%41", "%A"), ("", ""), ("a+b%2b", "a+b+")]) func decodedLeniently(text: String, expected: String) {
        #expect(HTTPPercentEncoding.decodedLeniently(Array(text.utf8).span.bytes) == Array(expected.utf8))
    }

    @Test func escapes() {
        let bytes = Array("%4a%4g%4".utf8)
        #expect((0...8).filter { HTTPPercentEncoding.hasEscape(bytes.span.bytes, at: $0) } == [0])
    }
}
