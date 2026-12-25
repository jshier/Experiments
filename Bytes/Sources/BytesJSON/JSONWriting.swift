internal import Bytes

public extension JSONValue {
    /// How a value is laid out.
    enum Style: Sendable {
        /// Without blanks.
        case compact
        /// A line for each member of an object, indented by tabs, with a tab after its colon; an array's elements one after the other. (cJSON's layout, which
        /// iperf3's reports have.)
        case indented
    }

    /// The value as JSON text.
    func text(_ style: Style = .compact) -> [UInt8] {
        var output: [UInt8] = []
        output.append(self, style: style)
        return output
    }
}

public extension [UInt8] {
    /// Appends a value as JSON text.
    mutating func append(_ value: JSONValue, style: JSONValue.Style = .compact) { append(value, style, depth: 0) }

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

extension [UInt8] {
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

private extension [UInt8] {
    mutating func append(quoting text: String) {
        append(UInt8(ascii: "\""))
        append(jsonEscapingUTF8: text.utf8.span.bytes)
        append(UInt8(ascii: "\""))
    }

    mutating func append(number: Double) {
        guard number.isFinite else { return append(ascii: "null") }
        if let integer = Int64(exactly: number) { return append(asciiDecimal: Int(integer)) }
        // The shortest digits that read back as the same number.
        var digits = number.description[...]
        if digits.hasSuffix(".0") { digits.removeLast(2) }
        append(contentsOf: digits.utf8)
    }

    mutating func append(indentation depth: Int) {
        append(UInt8(ascii: "\n"))
        append(contentsOf: repeatElement(UInt8(ascii: "\t"), count: depth))
    }

    mutating func append(_ value: JSONValue, _ style: JSONValue.Style, depth: Int) {
        let isIndented = style == .indented
        switch value {
        case .null: append(ascii: "null")
        case .bool(true): append(ascii: "true")
        case .bool(false): append(ascii: "false")
        case let .integer(number): append(asciiDecimal: Int(number))
        case let .double(number): append(number: number)
        case let .string(text): append(quoting: text)
        case let .array(elements):
            append(UInt8(ascii: "["))
            for (index, element) in elements.enumerated() {
                if index > 0 { append(ascii: isIndented ? ", " : ",") }
                append(element, style, depth: depth &+ 1)
            }
            append(UInt8(ascii: "]"))
        case let .object(object):
            append(UInt8(ascii: "{"))
            for (index, member) in object.members.enumerated() {
                if index > 0 { append(UInt8(ascii: ",")) }
                if isIndented { append(indentation: depth &+ 1) }
                append(quoting: member.name)
                append(ascii: isIndented ? ":\t" : ":")
                append(member.value, style, depth: depth &+ 1)
            }
            if isIndented { append(indentation: depth) }
            append(UInt8(ascii: "}"))
        }
    }
}
