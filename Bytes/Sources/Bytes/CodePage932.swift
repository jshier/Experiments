// Code page 932 (Windows' and MS-DOS's Japanese code page: Shift-JIS with NEC's and IBM's additions): what names from
// Japanese systems are in the formats of the 1990s (LHA above all; ZIP and RAR archives made on Japanese Windows too)
// when they aren't Unicode. Nothing in those archives says so, hence ``CodePage932/Evidence``.
//
// Out of line, not `@inlinable`, as `CodePage437`.

/// Code page 932, Japanese Windows' and MS-DOS's: Shift-JIS with NEC's and IBM's additions.
///
/// A character is one byte (ASCII, or half-width katakana, 0xA1–0xDF) or two: a lead byte (0x81–0x9F, 0xE0–0xFC) and a
/// trail byte (0x40–0x7E, 0x80–0xFC). Trail bytes include ASCII ones, `\` (0x5C) and `|` (0x7C) among them, so text in it
/// is split at such characters only after it's converted. 0xFF and `/` never occur inside a character.
///
/// Codes convert as Windows converts them (`\` stays `\`, 0x8160 is U+FF5E, the user-defined rows 0xF0–0xF9 are the private
/// use area's first 1,880 scalars), but bytes without a character, for which Windows has fallbacks, are errors here.
public enum CodePage932 {
    /// Whether `byte` starts a two-byte character.
    static func isLeadByte(_ byte: UInt8) -> Bool {
        (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
    }

    /// The character a one-byte code stands for: ASCII, or half-width katakana. `nil` for a lead byte, and for 0x80, 0xA0,
    /// and 0xFD–0xFF.
    public static func scalar(_ byte: UInt8) -> Unicode.Scalar? {
        if byte < 0x80 { return Unicode.Scalar(byte) }
        guard (0xA1...0xDF).contains(byte) else { return nil }
        return Unicode.Scalar(0xFF61 &+ UInt32(byte &- 0xA1))
    }

    /// The character a two-byte code stands for, or `nil` for a code without one.
    public static func scalar(lead: UInt8, trail: UInt8) -> Unicode.Scalar? {
        guard isLeadByte(lead), (0x40...0xFC).contains(trail), trail != 0x7F else { return nil }
        let column = Int(trail) &- (trail < 0x7F ? 0x40 : 0x41)
        let row: Int
        switch lead {
        case ...0x9F: row = Int(lead) &- 0x81
        case ...0xEF: row = Int(lead) &- 0xE0 &+ 31
        case ...0xF9: return Unicode.Scalar(0xE000 &+ UInt32(lead &- 0xF0) &* 188 &+ UInt32(truncatingIfNeeded: column))
        default: row = Int(lead) &- 0xFA &+ 47
        }
        let index = row &* 188 &+ column
        let value = UInt16(truncatingIfNeeded: doubleBytes[index &>> 2] &>> UInt64(truncatingIfNeeded: (index & 3) &* 16))
        return value == 0 ? nil : Unicode.Scalar(value)
    }

    /// Appends `bytes`, read as code page 932, to `output` as UTF-8.
    ///
    /// - Returns: `false`, with nothing appended, if a byte or a pair isn't a character.
    public static func appendUTF8(of bytes: Span<UInt8>, to output: inout [UInt8]) -> Bool {
        let start = output.count
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index &+= 1
            if byte < 0x80 {
                output.append(byte)
                continue
            }
            var character = scalar(byte)
            if character == nil, index < bytes.count {
                character = scalar(lead: byte, trail: bytes[index])
                index &+= 1
            }
            guard let character else {
                output.removeSubrange(start...)
                return false
            }
            output.append(contentsOf: UTF8.encode(character)!)
        }
        return true
    }

    /// Whether names of unknown encoding, all from one archive, are in code page 932: add every name that is neither
    /// ASCII nor UTF-8, then ask ``isLikely``.
    ///
    /// Being valid isn't enough: `référence` is valid code page 932 whether it was written in code page 437 or Latin-1,
    /// since an accented letter takes the plain one after it as its trail byte. So two-byte characters count for the
    /// code page if they can't be that (a trail byte of 0x80 or more, or a lead of 0x81 or 0x83, punctuation and katakana,
    /// whose trails are often low: `ソース`), and against it if they can (any other lead before an ASCII letter). It's likely
    /// if every name is valid, some name has two two-byte characters in a row, and more count for than against. A single
    /// character alone (`表.txt`), and half-width katakana alone, aren't enough.
    public struct Evidence: Sendable, Hashable {
        /// Two-byte characters that can't be an accented letter and a plain one, and those that can.
        private var supporting = 0
        private var opposing = 0
        private var hasRun = false
        private var hasInvalidName = false

        /// No names yet.
        public init() {}

        /// Whether the names added so far are likely to be in code page 932.
        public var isLikely: Bool { !hasInvalidName && hasRun && supporting > opposing }

        /// Counts a name's (or one folder's) characters. ASCII ones count for nothing.
        public mutating func add(_ name: Span<UInt8>) {
            var index = 0
            var previousWasDouble = false
            while index < name.count {
                let byte = name[index]
                index &+= 1
                if scalar(byte) != nil {
                    previousWasDouble = false
                    continue
                }
                guard index < name.count, scalar(lead: byte, trail: name[index]) != nil else {
                    hasInvalidName = true
                    return
                }
                let trail = name[index]
                index &+= 1
                let isUserDefined = (0xF0...0xF9).contains(byte)
                if !isUserDefined && (trail >= 0x80 || byte == 0x81 || byte == 0x83) {
                    supporting &+= 1
                } else if isUserDefined || (0x41...0x5A).contains(trail) || (0x61...0x7A).contains(trail) {
                    opposing &+= 1
                }
                hasRun = hasRun || previousWasDouble
                previousWasDouble = true
            }
        }
    }
}
