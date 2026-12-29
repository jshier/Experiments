import Bytes
import BytesBase64
import Darwin
import FileBytes
import HTTPBytes

/// `--variable`'s names and values, and `--expand-…`, which puts them where `{{name}}` is.
struct Variables {
    /// curl's limit on a name.
    private static let maximumNameByteCount = 127
    private var values: [(name: [UInt8], content: [UInt8])] = []

    private struct Failure: Error {}

    // MARK: Setting one

    /// Reads `name=content`, `name@file`, `%NAME` (the environment's, with a default after it), each with `[start-end]` before
    /// the content for only that range of its bytes.
    ///
    /// - Returns: What's wrong, or `nil`. What curl skips with a warning is said here.
    mutating func set(_ text: String, _ messages: Messages) -> String? {
        let input = [UInt8](text.utf8)
        var rest = input[...]
        let isImported = rest.first == UInt8(ascii: "%")
        if isImported { rest.removeFirst() }
        let name = Array(rest.prefix(while: Self.isNamed))
        rest = rest.dropFirst(name.count)
        guard !name.isEmpty, name.count <= Self.maximumNameByteCount else {
            messages.warning("Bad variable name length (\(name.count)), skipping")
            return nil
        }
        // Unsafe: C's string for the variable. Safe: the name ends in a zero, and the value is copied at once.
        let imported = isImported ? unsafe FileIO.withPath(name) { name in unsafe getenv(name).map { unsafe [UInt8](String(cString: $0).utf8) } } : nil
        var range = 0...Int.max
        if rest.first == UInt8(ascii: "["), rest.dropFirst().first?.isASCIIDigit == true {
            guard let given = Self.readRange(&rest) else { return "syntax error in --variable argument" }
            range = given
        }
        let content: [UInt8]
        if let imported {
            content = imported
        } else if rest.isEmpty, isImported {
            messages.problem("Variable '\(String(decoding: name, as: UTF8.self))' import fail, not set")
            return "variable expansion failure"
        } else if rest.first == UInt8(ascii: "@") {
            let path = Array(rest.dropFirst())
            guard let read = contents(of: path, maximumByteCount: 1 << 30) else {
                messages.problem("Failed to open \(String(decoding: path, as: UTF8.self)): \(String(systemError: errno))")
                return "error encountered when reading a file"
            }
            content = read
        } else if rest.first == UInt8(ascii: "=") {
            content = Array(rest.dropFirst())
        } else {
            messages.warning("Bad --variable syntax, skipping: \(text)")
            return nil
        }
        let part = range.lowerBound < content.count ? Array(content[range.lowerBound...Swift.min(range.upperBound, content.count - 1)]) : []
        if let index = values.firstIndex(where: { $0.name == name }) {
            messages.note("Overwriting variable '\(String(decoding: name, as: UTF8.self))'")
            values[index].content = part
        } else {
            values.append((name, part))
        }
        return nil
    }

    private static func isNamed(_ byte: UInt8) -> Bool { byte.isASCIILetter || byte.isASCIIDigit || byte == UInt8(ascii: "_") }

    /// `[start-end]` or `[start-]`.
    private static func readRange(_ text: inout ArraySlice<UInt8>) -> ClosedRange<Int>? {
        func number() -> Int? {
            let digits = text.prefix(while: \.isASCIIDigit)
            text = text.dropFirst(digits.count)
            return Int(String(decoding: digits, as: UTF8.self))
        }
        text.removeFirst()
        guard let start = number(), text.popFirst() == UInt8(ascii: "-") else { return nil }
        if text.first == UInt8(ascii: "]") {
            text.removeFirst()
            return start...Int.max
        }
        guard let end = number(), text.popFirst() == UInt8(ascii: "]"), start <= end else { return nil }
        return start...end
    }

    // MARK: Using them

    /// `text` with each `{{name}}` replaced, and each `{{name:function:…}}`; `\{{` is `{{`. A name nothing has is empty.
    ///
    /// - Throws: Why it can't be; said already.
    func expanding(_ text: String, _ messages: Messages) throws -> String {
        let input = [UInt8](text.utf8), open: [UInt8] = [0x7B, 0x7B], close: [UInt8] = [0x7D, 0x7D]
        var output: [UInt8] = [], rest = input[...], isReplaced = false
        while let start = rest.firstRange(of: open)?.lowerBound {
            if start > rest.startIndex, rest[start - 1] == UInt8(ascii: "\\") {
                output += rest[..<(start - 1)]
                output += open
                rest = rest[(start + 2)...]
                isReplaced = true
                continue
            }
            guard let end = rest[start...].firstRange(of: close)?.lowerBound else {
                messages.warning("missing close '}}' in '\(text)'")
                break
            }
            let parts = rest[(start + 2)..<Swift.max(end, start + 2)].split(separator: UInt8(ascii: ":"), maxSplits: 1, omittingEmptySubsequences: false)
            let name = parts.first ?? [], after = rest[(end + 2)...]
            guard !name.isEmpty, name.count <= Self.maximumNameByteCount else {
                messages.warning("bad variable name length '\(text)'")
                output += rest[..<after.startIndex]
                rest = after
                continue
            }
            output += rest[..<start]
            guard name.allSatisfy(Self.isNamed) else {
                messages.warning("bad variable name: \(String(decoding: name, as: UTF8.self))")
                output += rest[start..<after.startIndex]
                rest = after
                continue
            }
            var value = values.first { $0.name.elementsEqual(name) }?.content ?? []
            if parts.count > 1 {
                for function in parts[1].split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false) {
                    guard let result = Self.apply(function, to: value) else {
                        messages.problem("unknown variable function in ':\(String(decoding: parts[1], as: UTF8.self))'")
                        throw Failure()
                    }
                    value = result
                }
            }
            guard !value.contains(0) else {
                messages.problem("variable contains NUL byte")
                throw Failure()
            }
            output += value
            isReplaced = true
            rest = after
        }
        return isReplaced ? String(decoding: output + rest, as: UTF8.self) : text
    }

    /// `nil` for a function there isn't.
    private static func apply(_ function: ArraySlice<UInt8>, to value: [UInt8]) -> [UInt8]? {
        switch String(decoding: function, as: UTF8.self) {
        case "trim": return Array(value.drop(while: \.isASCIIWhitespace).reversed().drop(while: \.isASCIIWhitespace).reversed())
        case "json":
            var quoted: [UInt8] = []
            quoted.append(jsonEscaping: value.span.bytes)
            return quoted
        case "url":
            var encoded: [UInt8] = []
            HTTPPercentEncoding.append(value.span.bytes, to: &encoded)
            return encoded
        case "b64": return [UInt8](Base64.encodedString(value.span.bytes).utf8)
        // (Nothing decoded is nothing, not a failure.)
        case "64dec": return value.isEmpty ? [] : (try? Base64.decodedBytes(value.span.bytes)) ?? [UInt8]("[64dec-fail]".utf8)
        default: return nil
        }
    }
}
