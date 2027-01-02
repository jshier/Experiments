import Bytes
import BytesCrypto
import Darwin

/// The command line, and what files and variables add to it, as text that has every byte: the parser wants `String`s, and those are UTF-8, where a password or some data may be
/// anything.
///
/// A byte that's no part of UTF-8 is a character of its own in them, `U+10FF00` and the byte's value: the last of Unicode's private ones, which no font has and nobody types.
/// (Those themselves, if somebody does, are four such bytes, so that each text is one row of bytes and the other way round.) ``Swift/StringProtocol/commandLineBytes`` has the bytes
/// again: whoever takes what an option says takes it by that.
enum CommandLineText {
    /// The program's arguments, its own name first.
    static var arguments: [String] {
        // Unsafe: C's strings. Safe: there are as many as it says, each ends in a zero, and they're the process's as long as it lives (and read before secrets are written over).
        (0..<Int(CommandLine.argc)).compactMap { index in
            unsafe CommandLine.unsafeArgv[index].map { text in
                unsafe string(Span(_unsafeBytes: UnsafeRawBufferPointer(start: text, count: strlen(text))))
            }
        }
    }

    static func string(_ bytes: [UInt8]) -> String { string(bytes.span) }
    static func string(_ bytes: ArraySlice<UInt8>) -> String { string(bytes.span) }

    // (By spans and bytes: the standard library's generic ways to check UTF-8 and to read it a character at a time are eight symbols more to look up at each launch.)
    private static func string(_ bytes: Span<UInt8>) -> String {
        // (Nearly always. Only the private characters begin with this byte, and a few others that nobody uses.)
        if let text = try? UTF8Span(validating: bytes), bytes.bytes.firstByteOffset(where: { $0.matching(0xF4) }) == nil { return String(copying: text) }
        var text: [UInt8] = [], position = 0
        while position < bytes.count {
            let rest = bytes.extracting(droppingFirst: position), valid: Int, count: Int
            do {
                _ = try UTF8Span(validating: rest)
                (valid, count) = (rest.count, rest.count)
            } catch { (valid, count) = (error.byteOffsets.lowerBound, error.byteOffsets.upperBound) }
            var index = 0
            while index < valid {
                if rest[index] == 0xF4, rest[index + 1] == 0x8F, rest[index + 2] >= 0xBE {
                    for byte in index..<(index + 4) { escape(rest[byte], to: &text) }
                    index += 4
                } else {
                    text.append(rest[index])
                    index += 1
                }
            }
            for index in valid..<count { escape(rest[index], to: &text) }
            position += count
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Appends the character that stands for a byte: U+10FF00 and its value, F4 8F BC 80 and up.
    private static func escape(_ byte: UInt8, to text: inout [UInt8]) { text += [0xF4, 0x8F, 0xBC | byte >> 6, 0x80 | byte & 0x3F] }
}

package extension StringProtocol {
    /// Its bytes, those among them that aren't UTF-8 as they came (``CommandLineText``).
    var commandLineBytes: [UInt8] {
        let bytes = [UInt8](utf8)
        guard var index = bytes.firstIndex(of: 0xF4) else { return bytes }
        var result = Array(bytes[..<index])
        while index < bytes.count {
            // U+10FF80 to U+10FFFF: F4 8F BE 80 to F4 8F BF BF, whose last seven bits are the byte's.
            if bytes[index] == 0xF4, bytes[index + 1] == 0x8F, bytes[index + 2] >= 0xBE {
                result.append(0x80 | (bytes[index + 2] & 1) << 6 | bytes[index + 3] & 0x3F)
                index += 4
            } else {
                result.append(bytes[index])
                index += 1
            }
        }
        return result
    }
}

extension SecretBytes {
    /// A secret that an option gave.
    convenience init(commandLine text: some StringProtocol) {
        var bytes = text.commandLineBytes
        self.init(copying: bytes.span.bytes)
        secureZero(&bytes)
    }
}
