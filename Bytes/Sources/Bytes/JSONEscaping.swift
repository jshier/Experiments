// (Here and not in BytesJSON, whose values would come along into programs that only write a string: 0.3 M instructions more to launch swurl, 2026-12-25.)

public extension [UInt8] {
    /// Appends what a JSON string has between its quotes for `text`: quotes, backslashes, and control characters escaped, and a byte that isn't
    /// part of UTF-8 as `\u00XX`, so that what's written can always be read.
    mutating func append(jsonEscaping text: RawSpan) {
        // Text is checked as a whole, faster than a sequence at a time.
        guard UTF8Span(validating: text) == nil else { return append(jsonEscapingUTF8: text) }
        var start = 0, index = 0
        while index < text.byteCount {
            let byte = text.byte(at: index)
            guard byte < 0x20 || byte >= 0x80 || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") else {
                index &+= 1
                continue
            }
            if byte >= 0x80, let count = text.extracting(droppingFirst: index).utf8SequenceByteCount {
                index &+= count
                continue
            }
            append(copying: text.extracting(start..<index))
            append(jsonEscape: byte)
            index &+= 1
            start = index
        }
        append(copying: text.extracting(start..<index))
    }
}

package extension [UInt8] {
    /// The same for text known to be UTF-8: the bytes to escape are found 16 at a time, and those between them copied together.
    mutating func append(jsonEscapingUTF8 text: RawSpan) {
        var start = 0
        while let index = text.firstByteOffset(where: { lanes in
            lanes.matching(UInt8(ascii: "\"")) | lanes.matching(UInt8(ascii: "\\")) | ByteMatches(lanes.vector .< SIMD16(repeating: 0x20))
        }, from: start) {
            append(copying: text.extracting(start..<index))
            append(jsonEscape: text.byte(at: index))
            start = index &+ 1
        }
        append(copying: text.extracting(start..<text.byteCount))
    }

    /// One byte as an escape.
    private mutating func append(jsonEscape byte: UInt8) {
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"):
            append(UInt8(ascii: "\\"))
            append(byte)
        case 0x08: append(ascii: "\\b")
        case 0x0C: append(ascii: "\\f")
        case 0x0A: append(ascii: "\\n")
        case 0x0D: append(ascii: "\\r")
        case 0x09: append(ascii: "\\t")
        default:
            append(ascii: "\\u00")
            append(asciiHexadecimalOf: CollectionOfOne(byte).span.bytes)
        }
    }
}

private extension RawSpan {
    /// The size of the UTF-8 sequence these bytes start with, or `nil`.
    var utf8SequenceByteCount: Int? {
        var bytes = InlineArray<4, UInt8>(repeating: 0)
        for index in 0..<Swift.min(byteCount, 4) { bytes[index] = byte(at: index) }
        let count = switch bytes[0] {
        case 0..<0x80: 1
        case 0xC2..<0xE0: 2
        case 0xE0..<0xF0: 3
        case 0xF0..<0xF5: 4
        default: 0
        }
        guard count > 0, count <= byteCount else { return nil }
        for index in 1..<Swift.max(count, 1) where bytes[index] & 0xC0 != 0x80 { return nil }
        // Longer than need be, surrogates, and past U+10FFFF: told by the second byte.
        switch (bytes[0], bytes[1]) {
        case (0xE0, 0..<0xA0), (0xED, 0xA0...), (0xF0, 0..<0x90), (0xF4, 0x90...): return nil
        default: return count
        }
    }
}
