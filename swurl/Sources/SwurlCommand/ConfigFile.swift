import Darwin

/// A file of options (`-K`), as curl reads one: a line has an option, with or without its dashes, and its value after blanks,
/// `=`, or `:`. A value with blanks is in double quotes.
package enum ConfigFile {
    package struct Line: Equatable {
        package var number: Int
        package var option: String
        package var value: String?
        /// The value isn't in quotes, and more follows it.
        package var hasMore = false
        package var startsWithSingleQuote = false
    }

    /// Its lines but the empty ones and comments.
    package static func lines(of text: [UInt8]) -> [Line] {
        var lines: [Line] = [], number = 0
        for bytes in text.split(separator: 0x0A, omittingEmptySubsequences: false) {
            number += 1
            var rest = bytes.drop(while: isSpace)
            guard let first = rest.first, first != UInt8(ascii: "#") else { continue }
            let hasDash = first == UInt8(ascii: "-")
            func isSeparator(_ byte: UInt8) -> Bool { !hasDash && (byte == UInt8(ascii: "=") || byte == UInt8(ascii: ":")) }
            let option = rest.prefix { !isSpace($0) && !isSeparator($0) }
            rest = rest[option.endIndex...].drop { isBlank($0) || isSeparator($0) }
            var line = Line(number: number, option: String(decoding: option, as: UTF8.self))
            if rest.first == UInt8(ascii: "\"") {
                line.value = String(decoding: unquoted(rest.dropFirst()), as: UTF8.self)
            } else {
                line.startsWithSingleQuote = rest.first == UInt8(ascii: "'")
                let value = rest.prefix { !isSpace($0) }
                if !value.isEmpty { line.value = String(decoding: value, as: UTF8.self) }
                let next = rest[value.endIndex...].dropFirst().drop(while: isBlank).first
                line.hasMore = next.map { $0 != 0x0D && $0 != UInt8(ascii: "#") } ?? false
            }
            lines.append(line)
        }
        return lines
    }

    /// What's between double quotes, up to the second one, or the line's end.
    private static func unquoted(_ text: ArraySlice<UInt8>) -> [UInt8] {
        var result: [UInt8] = [], bytes = text.makeIterator()
        while let byte = bytes.next(), byte != UInt8(ascii: "\"") {
            guard byte == UInt8(ascii: "\\") else {
                result.append(byte)
                continue
            }
            switch bytes.next() {
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "v"): result.append(0x0B)
            case let other?: result.append(other)
            case nil: return result
            }
        }
        return result
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte &- 0x09 < 5 }
}
