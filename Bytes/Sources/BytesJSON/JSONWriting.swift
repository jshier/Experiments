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
        // The shortest digits that read back as the same number. (No `.0` at their end: a whole number is an `Int64`, or so large that it has an exponent.)
        let text = number.description
        append(copying: text.utf8.span.bytes)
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
