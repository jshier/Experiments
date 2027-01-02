public import Bytes
import BytesBase64

/// The Structured Fields parser's steps (RFC 9651 §4.2), each a static function over the field value's bytes and an
/// offset in them (taken and returned in locals, so a member's walk keeps its state in registers), validating as it
/// goes.
///
/// Strings, tokens, byte sequences, and display strings, which can be long, are scanned 16 bytes at a time
/// (`firstByteOffset(where:)` with a lane test for the bytes that end or can't be in each); keys, numbers, and
/// whitespace, which are short, a byte at a time.
///
/// Unsafe, throughout: ``byte(_:_:)`` and ``part(_:_:_:)`` don't check. Safe: each offset is compared with the count just before the read, was found
/// in the bytes by a scan, or is where an item begins, whose first byte whoever calls has looked at; and a part is from where a scan began to where
/// it stopped.
@usableFromInline
package enum StructuredFieldScan {
    // MARK: Bytes

    /// The byte at `offset`, unchecked.
    ///
    /// - Precondition: `0 <= offset < bytes.byteCount`: every caller compares `offset` with the count first.
    @unsafe @inlinable @inline(__always)
    static func byte(_ bytes: RawSpan, _ offset: Int) -> UInt8 {
        assert(offset >= 0 && offset < bytes.byteCount, "byte offset out of bounds")
        // Unsafe: an unchecked load. Safe: the precondition above, which every caller says how it meets.
        return unsafe bytes.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self)
    }

    /// The offset of the first byte at or after `start` that isn't a space (SP), or the count.
    @inlinable @inline(__always)
    static func spacesEnd(_ bytes: RawSpan, from start: Int) -> Int {
        var position = start
        while position < bytes.byteCount, unsafe byte(bytes, position) == 0x20 {
            position &+= 1
        }
        return position
    }

    /// The offset of the first byte at or after `start` that isn't optional whitespace (SP or HTAB), or the count.
    @inlinable @inline(__always)
    static func whitespaceEnd(_ bytes: RawSpan, from start: Int) -> Int {
        var position = start
        while position < bytes.byteCount, unsafe byte(bytes, position).isASCIIBlank {
            position &+= 1
        }
        return position
    }

    // MARK: Lane tests

    /// Lanes outside printable ASCII (0x20–0x7E): one subtraction and one comparison (bytes below 0x20 wrap high).
    @inlinable @inline(__always)
    static func outsidePrintable(_ vector: SIMD16<UInt8>) -> SIMDMask<SIMD16<Int8>> {
        (vector &- SIMD16(repeating: 0x20)) .>= SIMD16(repeating: 0x5F)
    }

    /// Lanes outside printable ASCII.
    @inlinable @inline(__always)
    static func nonPrintable(_ lanes: ByteLanes) -> ByteMatches {
        ByteMatches(outsidePrintable(lanes.vector))
    }

    /// Lanes that end a String's run of plain bytes: `"`, `\`, and bytes outside printable ASCII.
    @inlinable @inline(__always)
    static func stringStop(_ lanes: ByteLanes) -> ByteMatches {
        let vector = lanes.vector
        return ByteMatches(outsidePrintable(vector) .| (vector .== SIMD16(repeating: 0x22))
            .| (vector .== SIMD16(repeating: 0x5C)))
    }

    /// Lanes that end a Display String's run of plain bytes: `"`, `%`, and bytes outside printable ASCII.
    @inlinable @inline(__always)
    static func displayStop(_ lanes: ByteLanes) -> ByteMatches {
        let vector = lanes.vector
        return ByteMatches(outsidePrintable(vector) .| (vector .== SIMD16(repeating: 0x22))
            .| (vector .== SIMD16(repeating: 0x25)))
    }

    /// A Token's characters after its first byte: the token characters (`HTTPCharacters.token`), `:`, and `/`.
    @inlinable @inline(__always)
    package static var tokenCharacters: ASCIISet { ASCIISet(columns: 0xE8_FC_F8_FC_FC_FC_FC_FC_F8_F8_FC_54_D0_54_F4_74) }

    /// Lanes that can't be in a Token after its first byte (not ``tokenCharacters``): two one-register lookups, as
    /// `HTTPCharacters.nonToken`.
    @inlinable @inline(__always)
    static func tokenStop(_ lanes: ByteLanes) -> ByteMatches {
        lanes.notMatching(tokenCharacters)
    }

    /// Lanes that aren't Base64 characters (`=` included: padding ends the characters).
    @inlinable @inline(__always)
    static func base64Stop(_ lanes: ByteLanes) -> ByteMatches {
        let vector = lanes.vector
        let letter = ((vector | SIMD16(repeating: 0x20)) &- SIMD16(repeating: 0x61)) .< SIMD16(repeating: 26)
        let digit = (vector &- SIMD16(repeating: 0x30)) .< SIMD16(repeating: 10)
        let symbol = (vector .== SIMD16(repeating: 0x2B)) .| (vector .== SIMD16(repeating: 0x2F))
        return ByteMatches(.!(letter .| digit .| symbol))
    }

    // MARK: Small classes

    /// Whether `byte` can be in a key after its first byte: lowercase letters, digits, `_`, `-`, `.`, `*`. A 128-bit
    /// set in two words.
    @inlinable @inline(__always)
    static func isKeyCharacter(_ byte: UInt8) -> Bool {
        // `*` 42, `-` 45, `.` 46, digits 48–57; then (from 64) `_` 95, `a`–`z` 97–122.
        let low: UInt64 = 1 &<< 42 | 1 &<< 45 | 1 &<< 46 | 0x3FF &<< 48
        let high: UInt64 = 1 &<< 31 | 0x3FF_FFFF &<< 33
        return byte < 128 && ((byte < 64 ? low : high) &>> UInt64(byte & 63)) & 1 != 0
    }

    /// Whether `byte` can start a key: a lowercase letter or `*`.
    @inlinable @inline(__always)
    static func isKeyStart(_ byte: UInt8) -> Bool {
        byte &- 0x61 < 26 || byte == 0x2A
    }

    /// The value of a lowercase hexadecimal digit, or 0xFF.
    @inlinable @inline(__always)
    static func hexValue(_ byte: UInt8) -> UInt8 {
        if byte &- 0x30 < 10 { return byte &- 0x30 }
        if byte &- 0x61 < 6 { return byte &- 0x61 &+ 10 }
        return 0xFF
    }

    /// The value of a Base64 character (standard alphabet), which the caller has checked is one.
    @inlinable @inline(__always)
    static func base64Value(_ byte: UInt8) -> UInt8 {
        if byte &- 0x41 < 26 { return byte &- 0x41 }
        if byte &- 0x61 < 26 { return byte &- 0x61 &+ 26 }
        if byte &- 0x30 < 10 { return byte &- 0x30 &+ 52 }
        return byte == 0x2B ? 62 : 63
    }

    /// The Base64 character (standard alphabet) for a 6-bit value.
    @inlinable @inline(__always)
    static func base64Character(_ value: UInt8) -> UInt8 {
        if value < 26 { return 0x41 &+ value }
        if value < 52 { return 0x61 &+ value &- 26 }
        if value < 62 { return 0x30 &+ value &- 52 }
        return value == 62 ? 0x2B : 0x2F
    }

    /// Decodes whole groups of 4 Base64 characters, validated when parsed, into `writer`, which has room.
    @usableFromInline
    static func decodeBase64Groups(_ text: RawSpan, into writer: inout AlignedBytesWriter) {
        do throws(LocatedBytesError) {
            try Base64.decode(text, into: &writer, padding: false)
        } catch {
            preconditionFailure("byte sequences are validated when parsed, and the caller checked the room")
        }
    }

    /// Encodes `bytes` as padded Base64 into `writer`.
    @usableFromInline
    static func encodeBase64(_ bytes: RawSpan, into writer: inout AlignedBytesWriter) throws(BytesError) {
        try Base64.encode(bytes, into: &writer)
    }

    // MARK: Bare items

    /// An Integer or Decimal at `position` (its first byte, a digit or `-`, is there): its value (thousandths for a
    /// Decimal) and whether it's a Decimal.
    @inlinable @inline(__always)
    static func number(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> (value: Int64, isDecimal: Bool) {
        let count = bytes.byteCount
        var offset = position
        let isNegative = unsafe byte(bytes, offset) == 0x2D
        if isNegative { offset &+= 1 }
        let start = offset
        var value: Int64 = 0
        while offset < count {
            let digit = unsafe byte(bytes, offset) &- 0x30
            guard digit < 10 else { break }
            guard offset &- start < 15 else { throw .invalidInteger }
            value = value &* 10 &+ Int64(digit)
            offset &+= 1
        }
        guard offset > start else { throw .invalidInteger }
        if unsafe unlikely(offset < count && byte(bytes, offset) == 0x2E) {
            guard offset &- start <= 12 else { throw .invalidDecimal }
            (value, position) = try thousandths(bytes, from: offset &+ 1, whole: value)
            return (isNegative ? -value : value, true)
        }
        position = offset
        return (isNegative ? -value : value, false)
    }

    /// A Decimal's value in thousandths, and its end: `whole`, and the digits from `start`, after the point.
    @inlinable @inline(never)
    static func thousandths(_ bytes: RawSpan, from start: Int, whole: Int64) throws(HTTPStructuredFieldError) -> (value: Int64, end: Int) {
        var offset = start
        var value = whole
        while offset < bytes.byteCount, case let digit = unsafe byte(bytes, offset) &- 0x30, digit < 10 {
            guard offset &- start < 3 else { throw .invalidDecimal }
            value = value &* 10 &+ Int64(digit)
            offset &+= 1
        }
        switch offset &- start {
        case 1: return (value &* 100, offset)
        case 2: return (value &* 10, offset)
        case 3: return (value, offset)
        default: throw .invalidDecimal
        }
    }

    /// The bytes from `start` to `end`.
    ///
    /// - Precondition: `0 <= start <= end <= bytes.byteCount`: both are offsets that a scan of `bytes` stopped at.
    @unsafe @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func part(_ bytes: RawSpan, _ start: Int, _ end: Int) -> RawSpan {
        assert(start >= 0 && start <= end && end <= bytes.byteCount, "part out of bounds")
        // Unsafe: an unchecked sub-span. Safe: the precondition above, which every caller says how it meets.
        return unsafe bytes.extracting(unchecked: Range(uncheckedBounds: (start, end)))
    }

    /// A String at `position` (its opening quote).
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func string(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredString {
        let count = bytes.byteCount
        let start = position &+ 1
        var offset = start
        var isEscaped = false
        while true {
            guard offset < count, let found = bytes.firstByteOffset(where: stringStop, from: offset) else {
                throw .invalidString
            }
            offset = found
            let stop = unsafe byte(bytes, offset)
            if stop == 0x22 {
                position = offset &+ 1
                return unsafe HTTPStructuredString(uncheckedBytes: part(bytes, start, offset), isEscaped: isEscaped)
            }
            // A backslash, then `"` or `\`.
            guard stop == 0x5C, offset &+ 1 < count, case let escaped = unsafe byte(bytes, offset &+ 1), escaped == 0x22 || escaped == 0x5C else {
                throw .invalidString
            }
            isEscaped = true
            offset &+= 2
        }
    }

    /// The end of the Token at `position` (its first byte, a letter or `*`, is there).
    @inlinable @inline(__always)
    static func tokenEnd(_ bytes: RawSpan, from position: Int) -> Int {
        bytes.firstByteOffset(where: tokenStop, from: position &+ 1) ?? bytes.byteCount
    }

    /// A Byte Sequence at `position` (its opening colon).
    ///
    /// Lenient as RFC 9651 §4.2.7 asks: padding may be missing (or longer than needed, up to 2), and the last
    /// character's unused bits needn't be zero. A last group of one character, which no Base64 encoder writes, fails.
    @inlinable
    @_lifetime(copy bytes)
    static func byteSequence(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredByteSequence {
        let count = bytes.byteCount
        let start = position &+ 1
        let end = bytes.firstByteOffset(where: base64Stop, from: start) ?? count
        var offset = end
        while offset < count, unsafe byte(bytes, offset) == 0x3D {
            offset &+= 1
        }
        guard offset < count, unsafe byte(bytes, offset) == 0x3A, offset &- end <= 2, (end &- start) & 3 != 1 else {
            throw .invalidByteSequence
        }
        position = offset &+ 1
        return HTTPStructuredByteSequence(uncheckedBase64: bytes.extracting(start..<end))
    }

    /// A Display String at `position` (its `%`), its escapes checked to be UTF-8.
    @inlinable
    @_lifetime(copy bytes)
    static func displayString(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredDisplayString {
        let count = bytes.byteCount
        guard position &+ 1 < count, unsafe byte(bytes, position &+ 1) == 0x22 else { throw .invalidDisplayString }
        let start = position &+ 2
        var offset = start
        var isPercentEncoded = false
        // UTF-8 validation of the decoded bytes: how many continuation bytes are still expected, and the range the
        // next must be in (narrower after E0, ED, F0, F4: no overlong forms, surrogates, or code points past U+10FFFF).
        var pending = 0
        var lower: UInt8 = 0x80, upper: UInt8 = 0xBF
        while true {
            guard offset < count, let found = bytes.firstByteOffset(where: displayStop, from: offset) else {
                throw .invalidDisplayString
            }
            // Plain bytes are ASCII: none can continue a sequence.
            guard found == offset || pending == 0 else { throw .invalidDisplayString }
            offset = found
            let stop = unsafe byte(bytes, offset)
            if stop == 0x22 {
                guard pending == 0 else { throw .invalidDisplayString }
                position = offset &+ 1
                return HTTPStructuredDisplayString(uncheckedBytes: bytes.extracting(start..<offset), isPercentEncoded: isPercentEncoded)
            }
            guard stop == 0x25, offset &+ 2 < count else { throw .invalidDisplayString }
            let high = unsafe hexValue(byte(bytes, offset &+ 1)), low = unsafe hexValue(byte(bytes, offset &+ 2))
            guard high | low < 16 else { throw .invalidDisplayString }
            let decoded = high &<< 4 | low
            if pending == 0 {
                switch decoded {
                case 0x00...0x7F: break
                case 0xC2...0xDF: pending = 1
                case 0xE0: pending = 2; lower = 0xA0
                case 0xE1...0xEC, 0xEE, 0xEF: pending = 2
                case 0xED: pending = 2; upper = 0x9F
                case 0xF0: pending = 3; lower = 0x90
                case 0xF1...0xF3: pending = 3
                case 0xF4: pending = 3; upper = 0x8F
                default: throw .invalidDisplayString
                }
            } else {
                guard decoded >= lower, decoded <= upper else { throw .invalidDisplayString }
                pending &-= 1
                lower = 0x80
                upper = 0xBF
            }
            isPercentEncoded = true
            offset &+= 3
        }
    }

    /// A bare item at `position`, by its first byte: those that most fields have in their callers' own code, the others in `rareBareItem`.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func bareItem(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredBareItem {
        guard position < bytes.byteCount else { throw .invalidBareItem }
        let first = unsafe byte(bytes, position)
        switch first {
        case 0x30...0x39, 0x2D:
            let number = try Self.number(bytes, &position)
            return number.isDecimal ? .decimal(HTTPStructuredDecimal(uncheckedThousandths: number.value)) : .integer(number.value)
        case 0x22:
            return try .string(string(bytes, &position))
        case 0x41...0x5A, 0x61...0x7A, 0x2A:
            let start = position
            position = tokenEnd(bytes, from: start)
            return unsafe .token(part(bytes, start, position))
        case 0x3F:
            guard position &+ 1 < bytes.byteCount, case let value = unsafe byte(bytes, position &+ 1), value | 1 == 0x31 else {
                throw .invalidBoolean
            }
            position &+= 2
            return .boolean(value == 0x31)
        default:
            // (A copy: `position` stays in a register.)
            var end = position
            let item = try rareBareItem(bytes, &end)
            position = end
            return item
        }
    }

    /// A Byte Sequence, Date, or Display String at `position`, whose first byte is there.
    @inlinable @inline(never)
    @_lifetime(copy bytes)
    static func rareBareItem(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredBareItem {
        switch unsafe byte(bytes, position) {
        case 0x3A:
            return try .byteSequence(byteSequence(bytes, &position))
        case 0x40:
            position &+= 1
            guard position < bytes.byteCount, case let next = unsafe byte(bytes, position), next &- 0x30 < 10 || next == 0x2D else {
                throw .invalidInteger
            }
            let number = try Self.number(bytes, &position)
            guard !number.isDecimal else { throw .invalidDate }
            return .date(number.value)
        case 0x25:
            return try .displayString(displayString(bytes, &position))
        default:
            throw .invalidBareItem
        }
    }

    // MARK: Keys and parameters

    /// The end of the key at `start`.
    @inlinable @inline(__always)
    static func keyEnd(_ bytes: RawSpan, from start: Int) throws(HTTPStructuredFieldError) -> Int {
        let count = bytes.byteCount
        guard start < count, unsafe isKeyStart(byte(bytes, start)) else { throw .invalidKey }
        var offset = start &+ 1
        // (Keys of one letter, and what usually follows: no need to look it up.)
        if offset < count, unsafe byte(bytes, offset) == 0x3D { return offset }
        while offset < count, unsafe isKeyCharacter(byte(bytes, offset)) {
            offset &+= 1
        }
        return offset
    }

    /// The parameter whose `;` is at `position`.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func parameter(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredParameter {
        let keyStart = spacesEnd(bytes, from: position &+ 1)
        var offset = try keyEnd(bytes, from: keyStart)
        let key = unsafe part(bytes, keyStart, offset)
        guard offset < bytes.byteCount, unsafe byte(bytes, offset) == 0x3D else {
            position = offset
            return HTTPStructuredParameter(key: key, value: .boolean(true))
        }
        offset &+= 1
        let value = try bareItem(bytes, &offset)
        position = offset
        return HTTPStructuredParameter(key: key, value: value)
    }

    /// The end of the parameters at `start` (none if no `;` is there), each validated.
    @inlinable @inline(__always)
    static func parametersEnd(_ bytes: RawSpan, from start: Int) throws(HTTPStructuredFieldError) -> Int {
        guard start < bytes.byteCount, unsafe byte(bytes, start) == 0x3B else { return start }
        return try someParametersEnd(bytes, from: start)
    }

    /// The end of the parameters at `start`, where a `;` is, each validated.
    @inlinable @inline(never)
    static func someParametersEnd(_ bytes: RawSpan, from start: Int) throws(HTTPStructuredFieldError) -> Int {
        var position = start
        repeat {
            _ = try parameter(bytes, &position)
        } while unsafe position < bytes.byteCount && byte(bytes, position) == 0x3B
        return position
    }

    // MARK: Items, inner lists, members

    /// The item at `position`: a bare item and its parameters.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func item(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredItem {
        var offset = position
        let bareItem = try bareItem(bytes, &offset)
        let end = try parametersEnd(bytes, from: offset)
        let parameters = unsafe HTTPStructuredParameters(validated: part(bytes, offset, end))
        position = end
        return HTTPStructuredItem(bareItem: bareItem, parameters: parameters)
    }

    /// The inner list whose `(` is at `position`, and its parameters.
    @inlinable @inline(never)
    @_lifetime(copy bytes)
    static func innerList(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredInnerList {
        let count = bytes.byteCount
        let start = position &+ 1
        var offset = start
        while true {
            offset = spacesEnd(bytes, from: offset)
            guard offset < count else { throw .invalidInnerList }
            if unsafe byte(bytes, offset) == 0x29 { break }
            _ = try item(bytes, &offset)
            guard offset < count, case let next = unsafe byte(bytes, offset), next == 0x20 || next == 0x29 else { throw .invalidInnerList }
        }
        let items = unsafe part(bytes, start, offset)
        let parametersStart = offset &+ 1
        let end = try parametersEnd(bytes, from: parametersStart)
        position = end
        return unsafe HTTPStructuredInnerList(validated: items, parameters: HTTPStructuredParameters(validated: part(bytes, parametersStart, end)))
    }

    /// The List member, or Dictionary value, at `position`: an inner list if it starts with `(`, otherwise an item.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func member(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredMember {
        if position < bytes.byteCount, unsafe byte(bytes, position) == 0x28 {
            var end = position
            let list = try innerList(bytes, &end)
            position = end
            return .innerList(list)
        }
        return try .item(item(bytes, &position))
    }

    /// The Dictionary member at `position`: a key, then `=` and a value, or parameters (the value is `true`).
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    static func dictionaryMember(_ bytes: RawSpan, _ position: inout Int) throws(HTTPStructuredFieldError) -> HTTPStructuredDictionaryMember {
        let keyEnd = try keyEnd(bytes, from: position)
        let key = unsafe part(bytes, position, keyEnd)
        var offset = keyEnd
        if offset < bytes.byteCount, unsafe byte(bytes, offset) == 0x3D {
            offset &+= 1
            let value = try member(bytes, &offset)
            position = offset
            return HTTPStructuredDictionaryMember(key: key, value: value)
        }
        let end = try parametersEnd(bytes, from: offset)
        let item = unsafe HTTPStructuredItem(bareItem: .boolean(true), parameters: HTTPStructuredParameters(validated: part(bytes, offset, end)))
        position = end
        return HTTPStructuredDictionaryMember(key: key, value: .item(item))
    }

    // MARK: Lists and dictionaries

    /// Moves past what comes before the next List or Dictionary member (a comma and whitespace after a member), and
    /// returns whether one follows; `false` at the end of the field line.
    @inlinable @inline(__always)
    static func memberFollows(_ bytes: RawSpan, _ position: inout Int, _ state: inout StructuredFieldListState) throws(HTTPStructuredFieldError) -> Bool {
        let count = bytes.byteCount
        switch state {
        case .start:
            guard position < count else {
                state = .endEmpty
                return false
            }
        case .needsMember:
            guard position < count else { throw .missingMember }
        case .afterMember:
            var offset = whitespaceEnd(bytes, from: position)
            guard offset < count else {
                position = offset
                state = .endAfterMember
                return false
            }
            guard unsafe byte(bytes, offset) == 0x2C else { throw .missingSeparator }
            offset = whitespaceEnd(bytes, from: offset &+ 1)
            guard offset < count else { throw .missingMember }
            position = offset
        case .endEmpty, .endAfterMember:
            return false
        }
        return true
    }

    /// The state for the next field line of a List or Dictionary.
    @inlinable
    static func continueState(_ state: inout StructuredFieldListState) throws(HTTPStructuredFieldError) {
        switch state {
        case .endAfterMember: state = .needsMember
        case .endEmpty: throw .missingMember
        default: preconditionFailure("appending a field line before the one before it has ended")
        }
    }
}
