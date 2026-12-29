import Bytes
import BytesTestSupport
import Foundation
import Synchronization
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

    /// As `printf` has them: exact halves go to the even digit, what's only nearly one doesn't.
    @Test func `decimals after a point`() {
        func text(_ number: Double, _ digits: Int) -> String {
            var text: [UInt8] = []
            text.append(asciiDecimal: number, fractionDigits: digits)
            return String(decoding: text, as: UTF8.self)
        }
        func reference(_ number: Double, _ digits: Int) -> String { unsafe String(format: "%.\(digits)f", number) }
        for number in [0, -0.0, 0.5, 1.5, 2.5, 0.25, 0.35, 6.25, 31.25, 0.0005, 0.1445, 1.0005, 99.95, 100, 1e9 + 0.125, -0.0004, -3.25, 1e12 / 3] {
            for digits in 0...3 { #expect(text(number, digits) == reference(number, digits), "\(number)") }
        }
        // Every share of up to 100 packets, and round trips in every microsecond.
        var wrong: [Double] = []
        for sent in 1...100 {
            for lost in 0...sent {
                let share = Double(lost) * 100 / Double(sent)
                if text(share, 1) != reference(share, 1) { wrong.append(share) }
            }
        }
        var generator = SplitMix64(seed: 5)
        for _ in 0..<5000 {
            let number = Double(generator.next() >> 34) / 16384
            if text(number, 3) != reference(number, 3) { wrong.append(number) }
        }
        #expect(wrong.isEmpty)
        // Up to 2^53 units, the limit documented: numbers around it, and the largest ones below.
        wrong = []
        for digits in [0, 1, 2, 3, 6, 9, 15] {
            let scale = pow(10, Double(digits)), limit = 0x1p53 / scale
            var numbers = [limit.nextDown, limit.nextDown.nextDown, limit / 2, (limit / 2).nextDown, (limit / 2).nextUp, limit / 4, (limit / 4).nextUp]
            for _ in 0..<500 { numbers.append(limit * (1 - Double(generator.next() >> 12) * 0x1p-53)) }
            wrong += numbers.filter { $0 < limit && text($0, digits) != reference($0, digits) }
        }
        #expect(wrong.isEmpty)
        #expect(text(.nan, 3) == "nan" && text(-.infinity, 1) == "-inf" && text(1e300, 0) == "9223372036854775807")
    }

    @Test func hexadecimal() {
        let bytes = (0...255).map { UInt8($0) }
        var lower: [UInt8] = [], upper: [UInt8] = []
        lower.append(asciiHexadecimalOf: bytes.span.bytes)
        upper.append(asciiHexadecimalOf: bytes.span.bytes, uppercase: true)
        #expect(String(decoding: lower, as: UTF8.self) == String(hexadecimal: bytes.span.bytes))
        #expect(String(decoding: upper, as: UTF8.self) == String(hexadecimal: bytes.span.bytes, uppercase: true))
    }

    /// As C's `%0*lx` has it.
    @Test func hexadecimalNumbers() {
        for number in [0, 1, 9, 10, 15, 16, 0x40, 0xFFFF, 0x10000, 0xABCDEF, 1 << 63, UInt.max] {
            for width in [-1, 0, 1, 2, 4, 8, 16] {
                var lower: [UInt8] = [7], upper: [UInt8] = []
                lower.append(asciiHexadecimal: number, minimumWidth: width)
                upper.append(asciiHexadecimal: number, minimumWidth: width, uppercase: true)
                // Unsafe: C's formats. Safe: each asks for the one `long` that it's given.
                let expected = unsafe (String(format: "%0\(max(width, 1))lx", number), String(format: "%0\(max(width, 1))lX", number))
                #expect(String(decoding: lower.dropFirst(), as: UTF8.self) == expected.0 && String(decoding: upper, as: UTF8.self) == expected.1)
            }
        }
    }

    /// `strerror`'s texts, also for numbers it doesn't know, and from many threads at once.
    @Test func systemErrors() {
        // Unsafe: C's text. Safe: it ends in a zero, and is copied before the next is asked for.
        func reference(_ code: Int32) -> String { unsafe String(cString: strerror(code)) }
        let texts = (Int32(-2)...300).map(reference)
        #expect((Int32(-2)...300).map { String(systemError: $0) } == texts)
        #expect(String(systemError: ENOENT) == "No such file or directory" && String(systemError: .max) == reference(.max))
        let wrong = Atomic(0)
        DispatchQueue.concurrentPerform(iterations: 8) { offset in
            for index in 0..<2000 {
                let place = (index + offset * 37) % texts.count
                if String(systemError: Int32(place) - 2) != texts[place] { wrong.add(1, ordering: .relaxed) }
            }
        }
        #expect(wrong.load(ordering: .relaxed) == 0)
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
