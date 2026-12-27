import Bytes

/// Whether text that comes in pieces is UTF-8, each piece looked at once. A character cut in two is wrong as soon as no other bytes could make it right (RFC 6455
/// §8.1: fail as soon as it's known).
struct StreamedUTF8: Sendable {
    /// The bytes of a character that isn't all there, the first one lowest.
    private var character: UInt32 = 0
    private var count = 0

    /// Whether the text could end here.
    var isComplete: Bool { count == 0 }

    mutating func reset() { count = 0 }

    /// Checks the next piece.
    mutating func isValid(_ piece: RawSpan) -> Bool {
        var start = 0
        let end = piece.byteCount
        while count > 0, start < end {
            character |= UInt32(piece.byte(at: start)) &<< UInt32(truncatingIfNeeded: count &* 8)
            count &+= 1
            start &+= 1
            guard Self.isPossible(character, count) else { return false }
            if count == Self.byteCount(startingWith: UInt8(truncatingIfNeeded: character)) { (character, count) = (0, 0) }
        }
        guard start < end else { return true }
        // A character begun in the last three bytes and not ended by them.
        var bodyEnd = end
        if piece.byte(at: end &- 1) >= 0x80 {
            for back in 1...min(3, end &- start) {
                let byte = piece.byte(at: end &- back)
                guard byte < 0x80 || byte >= 0xC0 else { continue }
                if Self.byteCount(startingWith: byte) > back { bodyEnd = end &- back }
                break
            }
        }
        guard UTF8Span(validating: piece.extracting(start..<bodyEnd)) != nil else { return false }
        guard bodyEnd < end else { return true }
        for offset in bodyEnd..<end {
            character |= UInt32(piece.byte(at: offset)) &<< UInt32(truncatingIfNeeded: count &* 8)
            count &+= 1
        }
        return Self.isPossible(character, count)
    }

    /// How many bytes a character has that starts with this one; 1 for a byte no character starts with, which is then found invalid where it stands.
    private static func byteCount(startingWith byte: UInt8) -> Int {
        byte < 0xC0 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : byte < 0xF8 ? 4 : 1
    }

    /// Whether `count` bytes are a character or could begin one (RFC 3629 §4).
    private static func isPossible(_ character: UInt32, _ count: Int) -> Bool {
        let first = UInt8(truncatingIfNeeded: character)
        guard first >= 0xC2, first <= 0xF4 else { return false }
        guard count > 1 else { return true }
        let second = UInt8(truncatingIfNeeded: character &>> 8)
        let range: ClosedRange<UInt8> = switch first {
        case 0xE0: 0xA0...0xBF
        case 0xED: 0x80...0x9F
        case 0xF0: 0x90...0xBF
        case 0xF4: 0x80...0x8F
        default: 0x80...0xBF
        }
        guard range.contains(second) else { return false }
        // The third and the fourth: 10xxxxxx.
        if count > 2, character &>> 16 & 0xC0 != 0x80 { return false }
        return count < 4 || character &>> 24 & 0xC0 == 0x80
    }
}
