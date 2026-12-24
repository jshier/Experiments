import Bytes
import BytesTestSupport
import Foundation
import Testing

/// Arrays compared: a macro can't take a span.
private func areEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.span.bytes.equalsIgnoringASCIICase(b.span.bytes) }

/// Decimal text, comparisons without case, and sections in arrays, against plain definitions.
@Suite struct ASCIITextTests {
    @Test func decimalsAreFoundations() {
        var numbers = [0, 1, 9, 10, 99, 100, 12345, Int.max, Int.min, Int.min + 1]
        var random = SplitMix64(seed: 3)
        for _ in 0..<500 { numbers.append(Int(truncatingIfNeeded: random.next()) >> Int.random(in: 0..<64, using: &random)) }
        for number in numbers + numbers.map({ 0 &- $0 }) {
            for width in [0, 1, 2, 3, 7, 25] {
                var zeros: [UInt8] = [], spaces: [UInt8] = []
                zeros.append(asciiDecimal: number, minimumWidth: width)
                spaces.append(asciiDecimal: number, minimumWidth: width, fill: 0x20)
                // Unsafe: C's variable arguments. Safe: two integers, as the formats say.
                let expected = unsafe (String(format: "%0*ld", width, number), String(format: "%*ld", width, number))
                #expect(String(decoding: zeros, as: UTF8.self) == expected.0)
                #expect(String(decoding: spaces, as: UTF8.self) == expected.1)
            }
            var written = [UInt8](repeating: 0xEE, count: 24)
            var bytes = written.mutableSpan
            var writer = AlignedBytesWriter(&bytes)
            #expect(throws: Never.self) { try writer.write(asciiDecimal: number) }
            let count = writer.byteCount
            #expect(String(decoding: written[..<count], as: UTF8.self) == "\(number)")
        }
    }

    @Test func aDecimalThatDoesNotFitWritesNothing() {
        var room = [UInt8](repeating: 0, count: 3)
        var bytes = room.mutableSpan
        var writer = AlignedBytesWriter(&bytes)
        #expect(throws: BytesError.insufficientCapacity) { try writer.write(asciiDecimal: -123) }
        #expect(writer.byteCount == 0)
        _ = room
    }

    @Test func comparisonWithoutCaseIsTheByteLoops() {
        func plain(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { $0.asciiLowercased == $1.asciiLowercased }
        }
        // Every pair of bytes, in every lane of a word.
        for first in 0...255 {
            for second in 0...255 {
                let lane = (first ^ second) & 7
                var a = [UInt8](repeating: 0x51, count: 8), b = [UInt8](repeating: 0x71, count: 8)
                a[lane] = UInt8(first)
                b[lane] = UInt8(second)
                guard areEqual(a, b) == plain(a, b) else {
                    Issue.record("\(first) and \(second)")
                    return
                }
            }
        }
        // One byte changed, at every length and place.
        var random = SplitMix64(seed: 4)
        for count in 0...40 {
            let a = (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) }
            let b = a.map { Bool.random(using: &random) ? $0.asciiLowercased : $0.asciiUppercased }
            #expect(areEqual(a, b))
            #expect(!areEqual(a, b + [0]))
            for index in 0..<count {
                for flip in [0x01, 0x20, 0x80] as [UInt8] {
                    var changed = b
                    changed[index] ^= flip
                    #expect(areEqual(a, changed) == plain(a, changed), "\(count), \(index), \(flip)")
                }
            }
        }
    }

    @Test func startsAndEnds() {
        func starts(_ text: String, _ prefix: StaticString) -> Bool { Array(text.utf8).span.bytes.hasPrefixIgnoringASCIICase(prefix) }
        func ends(_ text: String, _ suffix: String) -> Bool {
            let suffix = Array(suffix.utf8)
            return Array(text.utf8).span.bytes.hasSuffixIgnoringASCIICase(suffix.span.bytes)
        }
        #expect(starts("HtTpS://Example.COM", "https:") && starts("a", "") && starts("ftP", "FTp"))
        #expect(!starts("HtTpS://Example.COM", "http:") && !starts("ht", "http"))
        #expect(ends("a.Example.COM", ".example.com") && ends("a", "") && !ends("com", ".com") && !ends("a.example.org", ".example.com"))
    }

    @Test func hexadecimal() {
        let bytes = (0...255).map { UInt8($0) }
        var lower: [UInt8] = [], upper: [UInt8] = []
        lower.append(asciiHexadecimalOf: bytes.span.bytes)
        upper.append(asciiHexadecimalOf: bytes.span.bytes, uppercase: true)
        #expect(String(decoding: lower, as: UTF8.self) == String(hexadecimal: bytes.span.bytes))
        #expect(String(decoding: upper, as: UTF8.self) == String(hexadecimal: bytes.span.bytes, uppercase: true))
    }

    @Test func sections() {
        var bytes: [UInt8] = [7]
        bytes.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0.append(ascii: "abc") }
        bytes.append(sectionPrefixedBy: Byte3.self, .littleEndian) { _ in }
        #expect(bytes == [7, 0, 3, 0x61, 0x62, 0x63, 0, 0, 0])
        bytes.append(sectionPrefixedBy: UInt8.self) { outer in
            outer.append(sectionPrefixedBy: Byte3.self, .littleEndian) { $0.append(contentsOf: repeatElement(1, count: 252)) }
        }
        #expect(bytes.count == 9 + 256 && bytes[9...13].elementsEqual([255, 252, 0, 0, 1]))
    }
}
