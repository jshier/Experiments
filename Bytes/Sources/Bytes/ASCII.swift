// ASCII in binary formats: tags and signatures ("IHDR", "qoif", "PK\u{3}\u{4}"), character classes, and numbers
// written as digits (dates, tar headers, HTTP lengths).
//
// Each test is written the way that compiles best, so callers needn't know the tricks: a range test as one
// subtraction and an unsigned compare (`byte &- 0x30 < 10`, no branch), case folding as an OR with 0x20, digits
// as one 8-byte load combined in three multiplies. The lane forms are arithmetic on whole vectors, with no
// per-lane branches or comparisons against scalars (which Swift 6.4 compiles a lane at a time).

// MARK: - Bytes

public extension UInt8 {
    /// Whether this is an ASCII digit, `0` through `9`.
    @inlinable @inline(__always)
    var isASCIIDigit: Bool { self &- 0x30 < 10 }

    /// The value of an ASCII digit (`0` through `9`), or `nil` for any other byte.
    @inlinable @inline(__always)
    var asciiDigitValue: UInt8? {
        let value = self &- 0x30
        return value < 10 ? value : nil
    }

    /// Whether this is an ASCII hexadecimal digit: `0`–`9`, `a`–`f`, or `A`–`F`.
    @inlinable @inline(__always)
    var isASCIIHexDigit: Bool { asciiHexDigitValue != nil }

    /// The value of an ASCII hexadecimal digit (`0`–`9`, `a`–`f`, `A`–`F`), or `nil` for any other byte.
    @inlinable @inline(__always)
    var asciiHexDigitValue: UInt8? {
        let digit = self &- 0x30
        if digit < 10 { return digit }
        let letter = (self | 0x20) &- 0x61 // `A`–`F` folded to `a`–`f`
        return letter < 6 ? letter &+ 10 : nil
    }

    /// Whether this is an ASCII letter, `a`–`z` or `A`–`Z`.
    @inlinable @inline(__always)
    var isASCIILetter: Bool { (self | 0x20) &- 0x61 < 26 }

    /// Whether this is ASCII whitespace: space, tab, line feed, vertical tab, form feed, or carriage return.
    @inlinable @inline(__always)
    var isASCIIWhitespace: Bool { self == 0x20 || self &- 0x09 < 5 }

    /// Whether this is an ASCII blank, space or tab: the whitespace within a line (C's `isblank`, HTTP's optional
    /// whitespace).
    @inlinable @inline(__always)
    var isASCIIBlank: Bool { self == 0x20 || self == 0x09 }

    /// The byte with an ASCII uppercase letter made lowercase; any other byte unchanged.
    @inlinable @inline(__always)
    var asciiLowercased: UInt8 { self &- 0x41 < 26 ? self | 0x20 : self }

    /// The byte with an ASCII lowercase letter made uppercase; any other byte unchanged.
    @inlinable @inline(__always)
    var asciiUppercased: UInt8 { self &- 0x61 < 26 ? self & 0xDF : self }
}

// MARK: - Tags and signatures

public extension Bits {
    /// The byte of an ASCII character: a separator or a one-byte tag.
    ///
    /// ```swift
    /// try reader.expect(Byte(ascii: "-"))
    /// ```
    ///
    /// - Parameter character: An ASCII character.
    /// - Precondition: This is a `Byte` (8 bits), and `character` is ASCII.
    @export(implementation) @inline(__always)
    init(ascii character: Unicode.Scalar) {
        precondition(width == 8, "An ASCII character is a Byte")
        precondition(character.isASCII, "Not an ASCII character")
        self.init(truncatingIfNeeded: character.value)
    }
}

public extension ByteGroup {
    /// The group whose bytes are `text`'s, in order: a format's ASCII tag or signature, such as a PNG chunk
    /// type or a file's magic number.
    ///
    /// ```swift
    /// try reader.expect(Byte4(ascii: "qoif"))
    /// switch try reader.read(Byte4.self) {
    /// case Byte4(ascii: "IHDR"): …
    /// case Byte4(ascii: "IEND"): …
    /// default: …
    /// }
    /// ```
    ///
    /// Inlined, it folds to the integer constant you'd otherwise write by hand in hex (`0x49_48_44_52`). Use it
    /// where it's evaluated, or in a computed property: a `static let` initialized with it is lazily initialized,
    /// as any global the compiler can't evaluate at compile time.
    ///
    /// - Parameter text: Exactly ``byteCount`` ASCII characters; escapes such as `"\u{0}"` give other bytes.
    /// - Precondition: `text` is ``byteCount`` bytes of UTF-8, each below 0x80.
    @export(implementation) @inline(__always)
    init(ascii text: StaticString) {
        precondition(text.hasPointerRepresentation && text.utf8CodeUnitCount == Self.byteCount,
                     "An ASCII literal must have exactly as many characters as the group has bytes")
        // Unsafe: reads the literal's UTF-8 unchecked. Safe: it has as many bytes as this (above).
        self = unsafe Self._ascii(text, from: 0)
    }

    /// The group written as its ASCII text: `let crlf: Byte2 = "\r\n"`, `case "IHDR":` in a switch over a
    /// ``Byte4``. The same as ``init(ascii:)``, and as cheap.
    ///
    /// - Parameter text: Exactly ``byteCount`` ASCII characters.
    /// - Precondition: `text` is ``byteCount`` bytes of UTF-8, each below 0x80.
    @export(implementation) @inline(__always)
    init(stringLiteral text: StaticString) {
        self.init(ascii: text)
    }
}

extension ByteGroup {
    /// The ``byteCount`` ASCII bytes of `text` from `offset`, first byte least significant.
    ///
    /// - Precondition: `text` has a pointer representation and at least `offset + byteCount` code units (the
    ///   caller checks); each byte is below 0x80.
    @unsafe @export(implementation) @inline(__always)
    static func _ascii(_ text: StaticString, from offset: Int) -> Self {
        var value: Integer = 0
        for index in 0..<byteCount {
            // Unsafe: reads the literal's UTF-8. Safe: the caller checked it has `offset + byteCount` code units.
            let byte = unsafe text.utf8Start[offset &+ index]
            precondition(byte < 0x80, "An ASCII literal must be ASCII")
            value |= Integer(truncatingIfNeeded: byte) &<< (8 &* index)
        }
        return Self(littleEndian: value)
    }
}

extension Bits: ExpressibleByUnicodeScalarLiteral where width == 8 {
    /// A byte written as its ASCII character: `let separator: Byte = "/"`, `writer.write("/")`, `case "5":`.
    /// The same as ``init(ascii:)-(Unicode.Scalar)``, and as cheap: it folds to the constant.
    ///
    /// A one-character literal passed where a `Byte` overload exists (`write`, `expect`, `hasPrefix`) is this
    /// byte, so a non-ASCII one traps rather than becoming its UTF-8 bytes. `hasPrefix` compares UTF-8 text given
    /// `as StaticString` (`hasPrefix("\u{FEFF}" as StaticString)`); `write` and `expect` take ASCII only.
    ///
    /// - Parameter character: An ASCII character.
    /// - Precondition: `character` is ASCII.
    @export(implementation) @inline(__always)
    public init(unicodeScalarLiteral character: Unicode.Scalar) {
        precondition(character.isASCII, "Not an ASCII character (a one-character literal here is a Byte)")
        self.init(ascii: character)
    }
}

public extension GenericBytesWriter {
    /// Writes the ASCII bytes of `text`: `writer.write("\r\n")`, `writer.write("HTTP/1.1")`. With a literal it
    /// stores constants, as writing ``ByteGroup/init(ascii:)`` groups does; a one-character literal is a ``Byte``
    /// (``write(_:)-(Byte)``). Works mid-byte after a bit-level write.
    ///
    /// - Parameter text: ASCII text, usually a literal.
    /// - Throws: ``BytesError/insufficientCapacity`` if fewer whole bytes remain than `text` has. Nothing is
    ///   written.
    /// - Precondition: every byte of `text` is below 0x80.
    // `@inline(always)`: `__always` was declined in Base64's encoder, leaving a call there (and the literal unfolded).
    @export(implementation) @inline(always) @_disfavoredOverload
    mutating func write(_ text: StaticString) throws(BytesError) {
        guard text.hasPointerRepresentation else { return try write(Byte(ascii: text.unicodeScalar)) }
        let count = text.utf8CodeUnitCount
        var offset = 0
        // (Unsafe, here and below: reads the literal's UTF-8 unchecked. Safe: what's read is never more than the `count - offset` bytes that are left.)
        if count > 16 {
            // Whole 16-byte groups first, each with room (checked once, so nothing is written on failure).
            guard remainingByteCount >= count else { throw .insufficientCapacity }
            while count &- offset > 16 {
                try unsafe write(Byte16._ascii(text, from: offset))
                offset &+= 16
            }
        }
        switch count &- offset {
        case 0: break
        case 1:
            let byte = unsafe text.utf8Start[offset]
            precondition(byte < 0x80, "An ASCII literal must be ASCII")
            try write(Byte(_unchecked: byte))
        case 2: try unsafe write(Byte2._ascii(text, from: offset))
        case 3: try unsafe write(Byte3._ascii(text, from: offset))
        case 4: try unsafe write(Byte4._ascii(text, from: offset))
        case 5: try unsafe write(Byte5._ascii(text, from: offset))
        case 6: try unsafe write(Byte6._ascii(text, from: offset))
        case 7: try unsafe write(Byte7._ascii(text, from: offset))
        case 8: try unsafe write(Byte8._ascii(text, from: offset))
        case 9: try unsafe write(Byte9._ascii(text, from: offset))
        case 10: try unsafe write(Byte10._ascii(text, from: offset))
        case 11: try unsafe write(Byte11._ascii(text, from: offset))
        case 12: try unsafe write(Byte12._ascii(text, from: offset))
        case 13: try unsafe write(Byte13._ascii(text, from: offset))
        case 14: try unsafe write(Byte14._ascii(text, from: offset))
        case 15: try unsafe write(Byte15._ascii(text, from: offset))
        default: try unsafe write(Byte16._ascii(text, from: offset))
        }
    }
}

public extension GenericBytesReader {
    /// Consumes `text`'s ASCII bytes if they're next: `try reader.expect("qoif")`. With a literal it compares
    /// against a constant, as expecting a ``ByteGroup/init(ascii:)`` group does; a one-character literal is a
    /// ``Byte`` (``expect(_:)-(Byte)``).
    ///
    /// - Parameter text: ASCII text, usually a literal.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain; ``BytesError/mismatch`` if the
    ///   next bytes differ. Nothing is consumed either way.
    /// - Precondition: every byte of `text` is below 0x80.
    @export(implementation) @inline(__always) @_disfavoredOverload
    mutating func expect(_ text: StaticString) throws(BytesError) {
        guard text.hasPointerRepresentation else { return try expect(Byte(ascii: text.unicodeScalar)) }
        let count = text.utf8CodeUnitCount
        // (Unsafe, here and below: reads the literal's UTF-8 unchecked. Safe: what's read is never more than the `count - offset` bytes that are left.)
        if count <= 16 { return try unsafe _expectASCII(text, from: 0, count: count) }
        // Longer text: whole 16-byte groups, then the rest, back to the start on a mismatch (groups consume
        // whole bytes, so the byte offset is all that moves).
        guard remainingByteCount >= count else { throw .insufficientData }
        let start = _byteOffset
        do throws(BytesError) {
            var offset = 0
            while count &- offset > 16 {
                try unsafe expect(Byte16._ascii(text, from: offset))
                offset &+= 16
            }
            try unsafe _expectASCII(text, from: offset, count: count &- offset)
        } catch {
            _byteOffset = start
            throw error
        }
    }

    /// Expects `count` (0 through 16) of `text`'s ASCII bytes from `offset`, as one group.
    ///
    /// - Precondition: `text` has a pointer representation and at least `offset + count` code units (the caller
    ///   checks); each byte is below 0x80.
    @unsafe @export(implementation) @inline(__always)
    mutating func _expectASCII(_ text: StaticString, from offset: Int, count: Int) throws(BytesError) {
        // (Unsafe, throughout: reads the literal's UTF-8 unchecked. Safe: `count` bytes from `offset` on, which the caller checked are there.)
        switch count {
        case 0: break
        case 1:
            let byte = unsafe text.utf8Start[offset]
            precondition(byte < 0x80, "An ASCII literal must be ASCII")
            try expect(Byte(_unchecked: byte))
        case 2: try unsafe expect(Byte2._ascii(text, from: offset))
        case 3: try unsafe expect(Byte3._ascii(text, from: offset))
        case 4: try unsafe expect(Byte4._ascii(text, from: offset))
        case 5: try unsafe expect(Byte5._ascii(text, from: offset))
        case 6: try unsafe expect(Byte6._ascii(text, from: offset))
        case 7: try unsafe expect(Byte7._ascii(text, from: offset))
        case 8: try unsafe expect(Byte8._ascii(text, from: offset))
        case 9: try unsafe expect(Byte9._ascii(text, from: offset))
        case 10: try unsafe expect(Byte10._ascii(text, from: offset))
        case 11: try unsafe expect(Byte11._ascii(text, from: offset))
        case 12: try unsafe expect(Byte12._ascii(text, from: offset))
        case 13: try unsafe expect(Byte13._ascii(text, from: offset))
        case 14: try unsafe expect(Byte14._ascii(text, from: offset))
        case 15: try unsafe expect(Byte15._ascii(text, from: offset))
        default: try unsafe expect(Byte16._ascii(text, from: offset))
        }
    }
}

// MARK: - Lanes

public extension ByteLanes {
    /// The lanes with each ASCII uppercase letter made lowercase, every other byte unchanged (bytes past ASCII
    /// included): the per-byte rule of folding ASCII names for a case-insensitive match, sixteen at a time, in three
    /// vector instructions (a subtraction, a comparison, an `orr` of the masked bit).
    ///
    /// ```swift
    /// let folded = ByteLanes(block).asciiLowercased.vector
    /// ```
    @inlinable @inline(__always)
    var asciiLowercased: ByteLanes {
        ByteLanes(vector | matching(in: 0x41...0x5A)._fullLanes & SIMD16(repeating: 0x20))
    }

    /// Tests which lanes fall in `range`, as unsigned bytes: one subtraction and one vector comparison, with no
    /// per-lane work.
    ///
    /// - Parameter range: The bytes to look for.
    /// - Returns: The lanes in `range`.
    @inlinable @inline(__always)
    func matching(in range: ClosedRange<UInt8>) -> ByteMatches {
        // `v - lower` is at most `upper - lower` exactly for the lanes in range (lanes below wrap high).
        let offset = vector &- SIMD16(repeating: range.lowerBound)
        let width = SIMD16(repeating: range.upperBound &- range.lowerBound)
        // Two vectors compared: one instruction (`cmhs`). (`pointwiseMin` was a call.) A range from 0 folds to the
        // comparison alone.
        return ByteMatches(offset .<= width)
    }

    /// Tests which lanes equal an ASCII character.
    ///
    /// ```swift
    /// let separators = lanes.matching("/") | lanes.matching("+") | lanes.matching("#")
    /// ```
    ///
    /// - Parameter character: An ASCII character.
    /// - Returns: The lanes equal to `character`.
    /// - Precondition: `character` is ASCII.
    @inlinable @inline(__always)
    func matching(_ character: Unicode.Scalar) -> ByteMatches {
        precondition(character.isASCII, "Not an ASCII character")
        return matching(UInt8(truncatingIfNeeded: character.value))
    }

    /// The lanes holding ASCII digits, `0` through `9`.
    @inlinable @inline(__always)
    var asciiDigits: ByteMatches { matching(in: 0x30...0x39) }

    /// The lanes holding ASCII letters, `a`–`z` or `A`–`Z`.
    @inlinable @inline(__always)
    var asciiLetters: ByteMatches { ByteLanes(vector | SIMD16(repeating: 0x20)).matching(in: 0x61...0x7A) }

    /// The lanes holding ASCII whitespace: space, tab, line feed, vertical tab, form feed, or carriage return.
    @inlinable @inline(__always)
    var asciiWhitespace: ByteMatches { matching(0x20) | matching(in: 0x09...0x0D) }

    /// The lanes holding ASCII control characters (below 0x20, and 0x7F).
    @inlinable @inline(__always)
    var asciiControl: ByteMatches { matching(in: 0x00...0x1F) | matching(0x7F) }

    /// Tests which lanes hold a member of `set`: two one-register lookups, an AND, and a comparison per 16
    /// bytes, whatever the set. Bytes 0x80 and above are never members.
    ///
    /// ```swift
    /// let end = text.firstByteOffset(where: { $0.matching(HTTPToken.delimiters) })
    /// ```
    ///
    /// - Parameter set: The bytes to look for.
    /// - Returns: The lanes holding a member.
    @inlinable @inline(__always)
    func matching(_ set: ASCIISet) -> ByteMatches {
        // The low nibble picks the column: which high nibbles are members with it. The high nibble picks its bit
        // (none for 8 through 15: bytes that aren't ASCII).
        let columns = ByteLanes(vector & SIMD16(repeating: 0x0F)).lookup(in: set.columns.vector)
        let rowBits: Byte16 = 0x01_02_04_08_10_20_40_80_00_00_00_00_00_00_00_00
        let bits = ByteLanes(vector &>> SIMD16(repeating: 4)).lookup(in: rowBits.vector)
        return ByteMatches((columns & bits) .!= SIMD16(repeating: 0))
    }

    /// Tests which lanes hold a byte that isn't a member of `set`, bytes 0x80 and above included: where a run of
    /// members ends. The same lookups as ``matching(_:)-(ASCIISet)``, compared with zero instead of against it, so no
    /// complement is computed.
    ///
    /// ```swift
    /// let tokenEnd = text.firstByteOffset(where: { $0.notMatching(HTTPCharacters.token) }) ?? text.byteCount
    /// ```
    ///
    /// - Parameter set: The bytes a run may hold.
    /// - Returns: The lanes holding anything else.
    @inlinable @inline(__always)
    func notMatching(_ set: ASCIISet) -> ByteMatches {
        let columns = ByteLanes(vector & SIMD16(repeating: 0x0F)).lookup(in: set.columns.vector)
        let rowBits: Byte16 = 0x01_02_04_08_10_20_40_80_00_00_00_00_00_00_00_00
        let bits = ByteLanes(vector &>> SIMD16(repeating: 4)).lookup(in: rowBits.vector)
        return ByteMatches((columns & bits) .== SIMD16(repeating: 0))
    }
}

/// A set of ASCII bytes, tested 16 bytes at a time with ``ByteLanes/matching(_:)-(ASCIISet)`` or one at a time
/// with ``contains(_:)``: the characters a token may hold, the delimiters that end a field.
///
/// ```swift
/// static let delimiters = ASCIISet(members: "\"(),/:;<=>?@[\\]{}".utf8)
/// ```
///
/// The table is 16 bytes: bit `h` of byte `l` (in memory order) is set when the byte `h << 4 | l` is a member.
/// Code that builds sets in a hot path or a literal `static let` writes the table itself
/// (`ASCIISet(columns: 0x…)`); the `BytesMacros` product's `#asciiSet("…")` writes it from the characters.
@frozen
public struct ASCIISet: Hashable, Sendable {
    /// Bit `h` of byte `l` is set when `h << 4 | l` is a member, for `h` from 0 through 7.
    public let columns: Byte16

    /// A set from its table.
    ///
    /// - Parameter columns: Bit `h` of byte `l` set for each member `h << 4 | l`.
    @inlinable @inline(__always)
    public init(columns: Byte16) {
        self.columns = columns
    }

    /// A set of `members`: for tests, setup, and code that runs once.
    ///
    /// - Parameter members: ASCII bytes.
    /// - Precondition: Every member is below 0x80.
    @inlinable
    public init(members: some Sequence<UInt8>) {
        var table = SIMD16<UInt8>(repeating: 0)
        for byte in members {
            precondition(byte < 0x80, "An ASCII set's members are ASCII")
            table[Int(byte & 0x0F)] |= 1 &<< (byte &>> 4)
        }
        columns = Byte16(table)
    }

    /// Whether `byte` is a member.
    ///
    /// - Parameter byte: The byte to test.
    /// - Returns: `true` if it's in the set.
    @inlinable @inline(__always)
    public func contains(_ byte: UInt8) -> Bool {
        // The columns as two words, byte `l` of the table at bits `8 * (l & 7)` of word `l >> 3`: a select and a shift
        // (9 instructions, no branch) where indexing the vector shifted all 128 bits (16).
        let words = unsafe unsafeBitCast(columns.vector, to: SIMD2<UInt64>.self) // Unsafe: 16 bytes as 16 bytes.
        let low = words.x, high = words.y
        let word = byte & 8 != 0 ? high : low
        return byte < 0x80 && (word &>> UInt64((byte & 7) &<< 3 | byte &>> 4)) & 1 != 0
    }

    /// The bytes in either set.
    @inlinable @inline(__always)
    public static func |(lhs: Self, rhs: Self) -> Self {
        Self(columns: Byte16(lhs.columns.vector | rhs.columns.vector))
    }
}

// MARK: - Numbers written as digits

public extension GenericBytesReader {
    /// Reads a number written as exactly `digitCount` ASCII digits, `0` through `9`, most significant first: a
    /// fixed-width field such as a date's `2026`, a tar header's size, or an HTTP status code.
    ///
    /// ```swift
    /// let year = try reader.read(Int.self, asciiDigits: 4)
    /// try reader.expect("-")
    /// let month = try reader.read(Int.self, asciiDigits: 2)
    /// ```
    ///
    /// Up to 8 digits are one 8-byte load (while 8 bytes remain), checked and combined in a few word operations
    /// instead of a multiply-add per digit; up to 16, two.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - digitCount: How many digits, 1 through 19.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `digitCount` bytes remain;
    ///   ``BytesError/invalidValue`` if one isn't a digit, `digitCount` isn't 1 through 19, or `I` can't
    ///   represent the number. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiDigits digitCount: Int) throws(BytesError) -> I {
        let start = position
        let value = try _readASCIIDigits(digitCount)
        guard let result = I(exactly: value) else {
            rewind(to: start)
            throw .invalidValue
        }
        return result
    }

    /// The value of the next `digitCount` ASCII digits. Consumes nothing if it throws.
    @export(implementation) @inline(__always)
    internal mutating func _readASCIIDigits(_ digitCount: Int) throws(BytesError) -> UInt64 {
        guard digitCount >= 1 && digitCount <= 19 else { throw .invalidValue }
        _assumeInvariant()
        let remaining = span.byteCount &- _byteOffset
        if _bitOffset == 0 && digitCount <= 8 && likely(remaining >= 8) {
            // Unsafe: an unchecked load. Safe: 8 bytes remain (just checked).
            let word = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            // The digits' values, moved to the word's top: the bytes shifted in are leading zeros.
            let digits = (word ^ 0x3030_3030_3030_3030) &<< UInt64(64 &- 8 &* digitCount)
            guard Self._areASCIIDigitValues(digits) else { throw .invalidValue }
            _byteOffset &+= digitCount
            return Self._combineASCIIDigits(digits)
        }
        if _bitOffset == 0 && digitCount > 8 && digitCount <= 16 && likely(remaining >= digitCount) {
            // Two loads: the first `digitCount - 8` digits, then the last 8. Unsafe: unchecked loads. Safe:
            // `digitCount` (9 or more) bytes remain, so both 8-byte loads are inside the span.
            let first = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            let last = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset &+ digitCount &- 8))
            let high = (first ^ 0x3030_3030_3030_3030) &<< UInt64(128 &- 8 &* digitCount)
            let low = last ^ 0x3030_3030_3030_3030
            // Each word checked on its own: ORing two digit values can exceed 9 (9 | 6 is 15).
            guard Self._areASCIIDigitValues(high), Self._areASCIIDigitValues(low) else { throw .invalidValue }
            _byteOffset &+= digitCount
            return Self._combineASCIIDigits(high) &* 100_000_000 &+ Self._combineASCIIDigits(low)
        }
        // Near the end of the data, or 17 to 19 digits: a digit at a time, out of line and not generic.
        let start = position
        if _bitOffset == 0 {
            let digits = try read(byteCount: digitCount)
            guard let value = _ASCIIDigits.value(of: digits) else {
                rewind(to: start)
                throw .invalidValue
            }
            return value
        }
        // Past a bit boundary (a bit cursor only; for byte cursors the offset is the constant 0).
        guard remainingByteCount >= digitCount else { throw .insufficientData }
        var value: UInt64 = 0
        for _ in 0..<digitCount {
            // Can't throw: `digitCount` bytes remain. 19 digits fit in a `UInt64`, so nothing overflows.
            let digit = try read(UInt8.self) &- 0x30
            guard digit < 10 else {
                rewind(to: start)
                throw .invalidValue
            }
            value = value &* 10 &+ UInt64(digit)
        }
        return value
    }

    /// Whether every byte of `values` is 0 through 9. Adding 0x76 keeps 0–9 below 0x80 and pushes 10–0x7F to or
    /// above it; ORing the original catches bytes already at 0x80 or above. A carry out of a byte comes only from
    /// a byte that already fails, so it can't hide one that does.
    @export(implementation) @inline(__always)
    internal static func _areASCIIDigitValues(_ values: UInt64) -> Bool {
        ((values &+ 0x7676_7676_7676_7676) | values) & 0x8080_8080_8080_8080 == 0
    }

    /// Eight digit values, most significant in the low byte, as a number: pairs, then fours, then all eight, each
    /// one multiply.
    @export(implementation) @inline(__always)
    internal static func _combineASCIIDigits(_ values: UInt64) -> UInt64 {
        let pairs = (values &* (10 &<< 8 &+ 1)) &>> 8 & 0x00FF_00FF_00FF_00FF
        let fours = (pairs &* (100 &<< 16 &+ 1)) &>> 16 & 0x0000_FFFF_0000_FFFF
        return (fours &* (10_000 &<< 32 &+ 1)) &>> 32
    }

    /// Reads a number written as 1 through `maximumDigitCount` ASCII digits, most significant first, stopping
    /// before the first byte that isn't a digit (or at the end of the data): a length or a port in text, such as
    /// HTTP's `Content-Length: 1024\r\n`.
    ///
    /// ```swift
    /// let length = try reader.read(Int.self, asciiDigitsUpTo: 10)
    /// try reader.expect("\r\n")
    /// ```
    ///
    /// Up to 8 digits are one 8-byte load while 8 bytes remain, as for ``read(_:asciiDigits:)``.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - maximumDigitCount: The most digits to read, 1 through 19; a digit after them is left unread.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if no bytes remain; ``BytesError/invalidValue`` if the next byte
    ///   isn't a digit, `maximumDigitCount` isn't 1 through 19, or `I` can't represent the number. Nothing is
    ///   consumed either way.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiDigitsUpTo maximumDigitCount: Int) throws(BytesError) -> I {
        guard maximumDigitCount >= 1 && maximumDigitCount <= 19 else { throw .invalidValue }
        _assumeInvariant()
        let start = position
        let value: UInt64
        if _bitOffset == 0 && maximumDigitCount <= 8 && likely(span.byteCount &- _byteOffset >= 8) {
            // Unsafe: an unchecked load. Safe: 8 bytes remain (just checked).
            let word = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            let values = word ^ 0x3030_3030_3030_3030
            // Bit 7 of each byte that isn't a digit (see `_areASCIIDigitValues`), and one past the limit.
            let others = ((values &+ 0x7676_7676_7676_7676) | values) & 0x8080_8080_8080_8080
            let limit: UInt64 = maximumDigitCount == 8 ? 0 : 0x80 &<< UInt64(8 &* maximumDigitCount)
            let count = (others | limit).trailingZeroBitCount &>> 3 // 8 when all eight are digits.
            guard count > 0 else { throw .invalidValue }
            _byteOffset &+= count
            value = Self._combineASCIIDigits(values &<< UInt64(64 &- 8 &* count))
        } else {
            guard remainingByteCount > 0 else { throw .insufficientData }
            // Near the end of the data, past a bit boundary, or more than 8 digits: a digit at a time.
            var number: UInt64 = 0
            var count = 0
            while count < maximumDigitCount, remainingByteCount > 0 {
                // Can't throw: a byte remains (just checked).
                let digit = try peek(UInt8.self) &- 0x30
                guard digit < 10 else { break }
                try skip(byteCount: 1)
                number = number &* 10 &+ UInt64(digit) // 19 digits fit in a `UInt64`.
                count &+= 1
            }
            guard count > 0 else { throw .invalidValue }
            value = number
        }
        guard let result = I(exactly: value) else {
            rewind(to: start)
            throw .invalidValue
        }
        return result
    }

    /// Reads a number written as exactly `digitCount` ASCII octal digits, `0` through `7`, most significant
    /// first: a tar header's size, mode, and modification time, or a cpio header's fields.
    ///
    /// ```swift
    /// let size = try reader.read(Int.self, asciiOctalDigits: 11)
    /// ```
    ///
    /// Up to 8 digits are one 8-byte load while 8 bytes remain, checked and combined in a few word operations
    /// (pairs by a shift of 3, fours of 6, eights of 12); up to 16, two.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - digitCount: How many digits, 1 through 21.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `digitCount` bytes remain;
    ///   ``BytesError/invalidValue`` if one isn't an octal digit, `digitCount` isn't 1 through 21, or `I` can't
    ///   represent the number. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiOctalDigits digitCount: Int) throws(BytesError) -> I {
        guard digitCount >= 1 && digitCount <= 21 else { throw .invalidValue }
        _assumeInvariant()
        let start = position
        let remaining = span.byteCount &- _byteOffset
        let value: UInt64
        if _bitOffset == 0 && digitCount <= 8 && likely(remaining >= 8) {
            // Unsafe: an unchecked load. Safe: 8 bytes remain (just checked).
            let word = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            // The digits' values, moved to the word's top: the bytes shifted in are leading zeros.
            let digits = (word ^ 0x3030_3030_3030_3030) &<< UInt64(64 &- 8 &* digitCount)
            guard digits & 0xF8F8_F8F8_F8F8_F8F8 == 0 else { throw .invalidValue }
            _byteOffset &+= digitCount
            value = _ASCIIDigits.combineOctal(digits)
        } else if _bitOffset == 0 && digitCount > 8 && digitCount <= 16 && likely(remaining >= digitCount) {
            // Two loads: the first `digitCount - 8` digits, then the last 8. Unsafe: unchecked loads. Safe:
            // `digitCount` (9 or more) bytes remain, so both 8-byte loads are inside the span.
            let first = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            let last = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset &+ digitCount &- 8))
            let high = (first ^ 0x3030_3030_3030_3030) &<< UInt64(128 &- 8 &* digitCount)
            let low = last ^ 0x3030_3030_3030_3030
            guard (high | low) & 0xF8F8_F8F8_F8F8_F8F8 == 0 else { throw .invalidValue }
            _byteOffset &+= digitCount
            value = _ASCIIDigits.combineOctal(high) &<< 24 | _ASCIIDigits.combineOctal(low)
        } else {
            // Near the end of the data, past a bit boundary, or 17 to 21 digits: a digit at a time.
            guard remainingByteCount >= digitCount else { throw .insufficientData }
            var number: UInt64 = 0
            for _ in 0..<digitCount {
                // Can't throw: `digitCount` bytes remain. 21 octal digits are 63 bits, so nothing overflows.
                let digit = try read(UInt8.self) &- 0x30
                guard digit < 8 else {
                    rewind(to: start)
                    throw .invalidValue
                }
                number = number &<< 3 | UInt64(digit)
            }
            value = number
        }
        guard let result = I(exactly: value) else {
            rewind(to: start)
            throw .invalidValue
        }
        return result
    }

    /// Reads a tar header's numeric field of `width` bytes: leading spaces, then octal digits ended by a NUL, a
    /// space, or the field's end. Anything after the end is ignored, and a field of only spaces and NULs is 0.
    /// Consumes the whole field.
    ///
    /// ```swift
    /// let size = try header.read(Int.self, asciiOctalField: 12)   // "00000001750 " → 1000
    /// ```
    ///
    /// GNU tar's base-256 numbers (the first byte's high bit set) aren't octal: check for one first, with
    /// ``peek(_:)->Byte``, and read it as big-endian bytes.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - width: The field's width in bytes, 1 or more.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bytes remain; ``BytesError/invalidValue``
    ///   if a byte before the end isn't an octal digit, there are more than 21 digits, `width` is less than 1,
    ///   or `I` can't represent the number. Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiOctalField width: Int) throws(BytesError) -> I {
        guard width >= 1 else { throw .invalidValue }
        let start = _byteOffset
        let field = try read(byteCount: width)
        guard let value = _ASCIIDigits.octalField(field), let result = I(exactly: value) else {
            _byteOffset = start
            throw .invalidValue
        }
        return result
    }

    /// Reads a number written as exactly `digitCount` ASCII hexadecimal digits (`0`–`9`, `a`–`f`, `A`–`F`), most
    /// significant first: a cpio (newc) header's fields.
    ///
    /// ```swift
    /// let inode = try reader.read(Int.self, asciiHexDigits: 8)
    /// ```
    ///
    /// Up to 8 digits are one 8-byte load while 8 bytes remain, checked and combined in a few word operations
    /// (pairs by a shift of 4, fours of 8, eights of 16); up to 16, two.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - digitCount: How many digits, 1 through 16.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `digitCount` bytes remain;
    ///   ``BytesError/invalidValue`` if one isn't a hexadecimal digit, `digitCount` isn't 1 through 16, or `I` can't
    ///   represent the number. Nothing is consumed either way.
    @export(implementation) @inline(always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiHexDigits digitCount: Int) throws(BytesError) -> I {
        guard digitCount >= 1 && digitCount <= 16 else { throw .invalidValue }
        _assumeInvariant()
        let start = position
        let remaining = span.byteCount &- _byteOffset
        let value: UInt64
        if _bitOffset == 0 && digitCount <= 8 && likely(remaining >= 8) {
            // Unsafe: an unchecked load. Safe: 8 bytes remain (just checked).
            let word = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            // The bytes past the field shifted out the top; the lanes shifted in are zeros: valid, and worth 0.
            let shift = UInt64(64 &- 8 &* digitCount)
            guard _ASCIIDigits.hexInvalid(word) &<< shift == 0 else { throw .invalidValue }
            _byteOffset &+= digitCount
            value = _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(word) &<< shift)
        } else if _bitOffset == 0 && digitCount > 8 && likely(remaining >= digitCount) {
            // Two loads: the first `digitCount - 8` digits, then the last 8. Unsafe: unchecked loads. Safe:
            // `digitCount` (9 or more) bytes remain, so both 8-byte loads are inside the span.
            let first = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            let last = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset &+ digitCount &- 8))
            let shift = UInt64(128 &- 8 &* digitCount)
            guard (_ASCIIDigits.hexInvalid(first) &<< shift) | _ASCIIDigits.hexInvalid(last) == 0 else { throw .invalidValue }
            _byteOffset &+= digitCount
            value = _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(first) &<< shift) &<< 32
                | _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(last))
        } else {
            // Near the end of the data, or past a bit boundary: a digit at a time.
            guard remainingByteCount >= digitCount else { throw .insufficientData }
            var number: UInt64 = 0
            for _ in 0..<digitCount {
                // Can't throw: `digitCount` bytes remain. 16 hex digits are 64 bits, so nothing overflows.
                let byte = try read(UInt8.self)
                let digit: UInt8
                switch byte {
                case 0x30...0x39: digit = byte &- 0x30
                case 0x41...0x46: digit = byte &- 0x37
                case 0x61...0x66: digit = byte &- 0x57
                default:
                    rewind(to: start)
                    throw .invalidValue
                }
                number = number &<< 4 | UInt64(digit)
            }
            value = number
        }
        guard let result = I(exactly: value) else {
            rewind(to: start)
            throw .invalidValue
        }
        return result
    }

    /// Reads a number written as 1 through `maximumDigitCount` ASCII hexadecimal digits, most significant first,
    /// stopping before the first byte that isn't one (or at the end of the data): an HTTP/1.1 chunk's size.
    ///
    /// ```swift
    /// let size = try reader.read(Int.self, asciiHexDigitsUpTo: 16)
    /// try reader.expect("\r\n")   // after any chunk extensions
    /// ```
    ///
    /// Up to 8 digits are one 8-byte load while 8 bytes remain, as for ``read(_:asciiHexDigits:)``; 9 to 16, a
    /// second load while 16 remain. Otherwise a digit at a time.
    ///
    /// - Parameters:
    ///   - type: The integer type to read, such as `Int.self`.
    ///   - maximumDigitCount: The most digits to read, 1 through 16; a digit after them is left unread.
    /// - Returns: The number.
    /// - Throws: ``BytesError/insufficientData`` if no bytes remain; ``BytesError/invalidValue`` if the next byte
    ///   isn't a hexadecimal digit, `maximumDigitCount` isn't 1 through 16, or `I` can't represent the number.
    ///   Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asciiHexDigitsUpTo maximumDigitCount: Int) throws(BytesError) -> I {
        guard maximumDigitCount >= 1 && maximumDigitCount <= 16 else { throw .invalidValue }
        _assumeInvariant()
        let start = position
        var wordValue: UInt64?
        if _bitOffset == 0 && likely(span.byteCount &- _byteOffset >= 8) {
            // Unsafe: an unchecked load. Safe: 8 bytes remain (just checked).
            let first = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset))
            // Bit 7 of each byte that isn't a digit, and one past the limit (none in this word above 7).
            let limit: UInt64 = maximumDigitCount >= 8 ? 0 : 0x80 &<< UInt64(8 &* maximumDigitCount)
            let firstCount = (_ASCIIDigits.hexInvalid(first) | limit).trailingZeroBitCount &>> 3 // 8: all digits.
            guard firstCount > 0 else { throw .invalidValue }
            if firstCount < 8 || maximumDigitCount <= 8 {
                _byteOffset &+= firstCount
                wordValue = _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(first) &<< UInt64(64 &- 8 &* firstCount))
            } else if likely(span.byteCount &- _byteOffset >= 16) {
                // 8 digits and up to 8 more. Unsafe: an unchecked load. Safe: 16 bytes remain (just checked).
                let second = UInt64(littleEndian: unsafe Load.rawBytes(UInt64.self, from: span, at: _byteOffset &+ 8))
                // Bit 7 of the first byte past the limit: 9 to 15 digits stop the second word early.
                let limit: UInt64 = maximumDigitCount == 16 ? 0 : 0x80 &<< UInt64(8 &* (maximumDigitCount &- 8))
                let secondCount = (_ASCIIDigits.hexInvalid(second) | limit).trailingZeroBitCount &>> 3
                _byteOffset &+= 8 &+ secondCount
                let high = _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(first))
                // A shift of 64 is a shift of 0 for `&<<`: no second digits takes the first word alone.
                let low = _ASCIIDigits.combineHex(_ASCIIDigits.hexValues(second) &<< UInt64(64 &- 8 &* secondCount))
                wordValue = secondCount == 0 ? high : high &<< UInt64(4 &* secondCount) | low
            } // Else 8 digits and under 16 bytes: the loop, from the start.
        }
        let value: UInt64
        if let wordValue {
            value = wordValue
        } else {
            guard remainingByteCount > 0 else { throw .insufficientData }
            // Near the end of the data, or past a bit boundary: a digit at a time.
            var number: UInt64 = 0
            var count = 0
            while count < maximumDigitCount, remainingByteCount > 0 {
                // Can't throw: a byte remains (just checked).
                let byte = try peek(UInt8.self)
                let digit: UInt8 = switch byte {
                case 0x30...0x39: byte &- 0x30
                case 0x41...0x46: byte &- 0x37
                case 0x61...0x66: byte &- 0x57
                default: 0xFF
                }
                guard digit != 0xFF else { break }
                try skip(byteCount: 1)
                number = number &<< 4 | UInt64(digit) // 16 digits fit in a `UInt64`.
                count &+= 1
            }
            guard count > 0 else { throw .invalidValue }
            value = number
        }
        guard let result = I(exactly: value) else {
            rewind(to: start)
            throw .invalidValue
        }
        return result
    }

    /// Consumes the next `T.byteCount` bytes if they're the integer `expected`, stored in `byteOrder`: a magic
    /// number as a format's specification writes it, with its byte order, rather than as bytes in memory order.
    ///
    /// ```swift
    /// try reader.expect(0x184D_2204 as UInt32, .littleEndian)   // LZ4's frame magic
    /// ```
    ///
    /// - Parameters:
    ///   - expected: The value that must come next.
    ///   - byteOrder: The byte order it's stored in.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain; ``BytesError/mismatch`` if the next
    ///   value differs. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect<I: FixedWidthInteger & ConvertibleFromBytes>(_ expected: I, _ byteOrder: ByteOrder) throws(BytesError) {
        let raw = try peekLoad(I.self)
        let value = switch byteOrder { // A `switch`: the standard library's `ByteOrder.==` is a call.
        case .bigEndian: I(bigEndian: raw)
        case .littleEndian: I(littleEndian: raw)
        }
        guard value == expected else { throw .mismatch }
        try skip(byteCount: MemoryLayout<I>.size) // Can't throw: the bytes were just loaded.
    }
}

public extension FixedWidthInteger {
    /// The number `digits` spell in ASCII decimal, most significant first: a number already delimited, such as
    /// an HTTP header's value or a field between separators.
    ///
    /// ```swift
    /// let length = try Int(asciiDigits: value)   // "1024" → 1024
    /// ```
    ///
    /// Up to 8 digits are gathered into one word, then checked and combined together, inline and without a loop
    /// (faster than a loop at every length up to 8, mostly because varying lengths mispredict a loop's exit); 9 to
    /// 16, two words the same way; 17 and more, a digit at a time out of line.
    ///
    /// - Parameter digits: The digits, at least one; no sign, spaces, or other characters.
    /// - Throws: ``BytesError/invalidValue`` if `digits` is empty, a byte isn't a digit, or `Self` can't represent
    ///   the number.
    @export(implementation) @inline(__always)
    init(asciiDigits digits: RawSpan) throws(BytesError) {
        let count = digits.byteCount
        // 1 to 8 digits in one word (a length, a port, a status), 9 to 16 in two, inline; more, and none, out of line.
        let value: UInt64? = if UInt(bitPattern: count &- 1) < 8 {
            _ASCIIDigits.shortValue(of: digits)
        } else if UInt(bitPattern: count &- 9) < 8 {
            _ASCIIDigits.mediumValue(of: digits)
        } else if count > 0 {
            count <= 19 ? _ASCIIDigits.value(of: digits) : _ASCIIDigits.checkedValue(of: digits)
        } else {
            nil
        }
        guard let value, let result = Self(exactly: value) else { throw .invalidValue }
        self = result
    }
}

@usableFromInline
enum _ASCIIDigits {
    /// The number 1 to 8 digits spell, or `nil` if one isn't an ASCII digit: the digits gathered into one word
    /// without reading past them (two overlapping 4-byte loads from 4 digits, three byte loads below that), then the
    /// cursor's SWAR check and combination.
    @inlinable @inline(__always)
    static func shortValue(of digits: RawSpan) -> UInt64? {
        let count = digits.byteCount
        let word: UInt64
        // Unsafe: unchecked loads. Safe: every offset is in `0..<count` (the 4-byte loads need `count >= 4`, which
        // the branch checks; the byte loads use 0, `count / 2`, and `count - 1`, all in bounds for `count >= 1`).
        if count >= 4 {
            let low = UInt64(unsafe Load.little(UInt32.self, from: digits, at: 0))
            let high = UInt64(unsafe Load.little(UInt32.self, from: digits, at: count &- 4))
            word = low | high &<< UInt64(8 &* (count &- 4)) // The overlap holds the same bytes in both.
        } else {
            let middle = count &>> 1
            word = UInt64(unsafe Load.native(UInt8.self, from: digits, at: 0))
                | UInt64(unsafe Load.native(UInt8.self, from: digits, at: middle)) &<< UInt64(8 &* middle)
                | UInt64(unsafe Load.native(UInt8.self, from: digits, at: count &- 1)) &<< UInt64(8 &* (count &- 1))
        }
        // The digits' values at the word's top; the bytes shifted in are leading zeros.
        let values = (word ^ 0x3030_3030_3030_3030) &<< UInt64(64 &- 8 &* count)
        guard GenericBytesReader<ByteAligned>._areASCIIDigitValues(values) else { return nil }
        return GenericBytesReader<ByteAligned>._combineASCIIDigits(values)
    }

    /// The number 9 to 16 digits spell, or `nil` if one isn't an ASCII digit: the last 8 digits from one load, the
    /// 1 to 8 before them from a load at the start shifted to the word's top (the overlap shifted out), each word
    /// combined as ``shortValue(of:)``'s, then `high × 10⁸ + low` (below 10¹⁶: no overflow).
    @inlinable @inline(__always)
    static func mediumValue(of digits: RawSpan) -> UInt64? {
        let count = digits.byteCount
        // Unsafe: unchecked loads. Safe: `count >= 9`, so offsets 0 and `count - 8` both have 8 bytes after them.
        let first = unsafe Load.little(UInt64.self, from: digits, at: 0)
        let last = unsafe Load.little(UInt64.self, from: digits, at: count &- 8)
        // The leading `count - 8` digits' values at the top of the word; the bytes shifted in are leading zeros.
        let high = (first ^ 0x3030_3030_3030_3030) &<< UInt64(128 &- 8 &* count)
        let low = last ^ 0x3030_3030_3030_3030
        // Both words' digit checks in one test (`_areASCIIDigitValues` on each, ORed: one branch, not two).
        let checks = (high &+ 0x7676_7676_7676_7676) | high | (low &+ 0x7676_7676_7676_7676) | low
        guard checks & 0x8080_8080_8080_8080 == 0 else { return nil }
        return GenericBytesReader<ByteAligned>._combineASCIIDigits(high) &* 100_000_000
            &+ GenericBytesReader<ByteAligned>._combineASCIIDigits(low)
    }

    /// The number `digits` spell, or `nil` if one isn't an ASCII digit. At most 19 digits, so it can't overflow.
    @usableFromInline @inline(never)
    static func value(of digits: RawSpan) -> UInt64? {
        var value: UInt64 = 0
        for index in 0..<digits.byteCount {
            let digit = digits.byte(at: index) &- 0x30
            guard digit < 10 else { return nil }
            value = value &* 10 &+ UInt64(digit)
        }
        return value
    }

    /// The number `digits` spell at any length, or `nil` if one isn't an ASCII digit or the number passes
    /// `UInt64`: leading zeros beyond 19 digits are allowed.
    @usableFromInline @inline(never)
    static func checkedValue(of digits: RawSpan) -> UInt64? {
        var value: UInt64 = 0
        for index in 0..<digits.byteCount {
            let digit = digits.byte(at: index) &- 0x30
            guard digit < 10 else { return nil }
            let (times10, overflow) = value.multipliedReportingOverflow(by: 10)
            let (sum, carry) = times10.addingReportingOverflow(UInt64(digit))
            guard !overflow && !carry else { return nil }
            value = sum
        }
        return value
    }

    /// A tar numeric field's value (see ``GenericBytesReader/read(_:asciiOctalField:)``), or `nil` if a byte
    /// before its end isn't an octal digit or it has more than 21 digits.
    @usableFromInline @inline(never)
    static func octalField(_ field: RawSpan) -> UInt64? {
        let width = field.byteCount
        var index = 0
        while index < width, field.byte(at: index) == 0x20 {
            index &+= 1
        }
        var value: UInt64 = 0
        var digits = 0
        while index < width {
            let byte = field.byte(at: index)
            if byte == 0 || byte == 0x20 { break }
            let digit = byte &- 0x30
            guard digit < 8 else { return nil }
            digits &+= 1
            guard digits <= 21 else { return nil } // 21 octal digits are 63 bits.
            value = value &<< 3 | UInt64(digit)
            index &+= 1
        }
        return value
    }

    /// Eight octal digit values, most significant in the low byte, as a number: pairs (shift 3), fours (6), then
    /// all eight (12). Each step's halves have no bits in common, so an OR adds them.
    @inlinable @inline(__always)
    static func combineOctal(_ values: UInt64) -> UInt64 {
        let pairs = (values & 0x00FF_00FF_00FF_00FF) &<< 3 | (values &>> 8) & 0x00FF_00FF_00FF_00FF
        let fours = (pairs & 0x0000_FFFF_0000_FFFF) &<< 6 | (pairs &>> 16) & 0x0000_FFFF_0000_FFFF
        return (fours & 0xFFFF_FFFF) &<< 12 | fours &>> 32
    }

    /// The lanes of `word` that aren't ASCII hexadecimal digits, as each lane's high bit. With the high bits set
    /// aside, no lane carries into the next: a digit is `byte ^ 0x30` in 0...9 (adding 0x76 leaves the high bit
    /// clear), a letter `(byte | 0x20) ^ 0x60` in 1...6 (adding 0x7F sets it, adding 0x79 doesn't); every sum is
    /// at most 0xFE.
    @inlinable @inline(__always)
    static func hexInvalid(_ word: UInt64) -> UInt64 {
        let low = word & 0x7F7F_7F7F_7F7F_7F7F
        let notDigit = (low ^ 0x3030_3030_3030_3030) &+ 0x7676_7676_7676_7676
        let letter = (low | 0x2020_2020_2020_2020) ^ 0x6060_6060_6060_6060
        let notLetter = ~(letter &+ 0x7F7F_7F7F_7F7F_7F7F) | (letter &+ 0x7979_7979_7979_7979)
        return (word | notDigit & notLetter) & 0x8080_8080_8080_8080
    }

    /// Each lane's digit value, for lanes `hexInvalid` passed: the low nibble, plus 9 for a letter (bit 6 set).
    @inlinable @inline(__always)
    static func hexValues(_ word: UInt64) -> UInt64 {
        (word & 0x0F0F_0F0F_0F0F_0F0F) &+ ((word &>> 6) & 0x0101_0101_0101_0101) &* 9
    }

    /// Eight hexadecimal digit values, most significant in the low byte, as a number: pairs (shift 4), fours (8),
    /// then all eight (16). Each step's halves have no bits in common, so an OR adds them.
    @inlinable @inline(__always)
    static func combineHex(_ values: UInt64) -> UInt64 {
        let pairs = (values & 0x00FF_00FF_00FF_00FF) &<< 4 | (values &>> 8) & 0x00FF_00FF_00FF_00FF
        let fours = (pairs & 0x0000_FFFF_0000_FFFF) &<< 8 | (pairs &>> 16) & 0x0000_FFFF_0000_FFFF
        return (fours & 0xFFFF_FFFF) &<< 16 | fours &>> 32
    }
}

public extension GenericBytesWriter {
    /// Writes `value` as exactly `digitCount` ASCII digits, most significant first, with leading zeros: the
    /// counterpart of ``GenericBytesReader/read(_:asciiDigits:)``.
    ///
    /// - Parameters:
    ///   - value: A number from 0 to 10^`digitCount` − 1.
    ///   - digitCount: How many digits, 1 through 19.
    /// - Throws: ``BytesError/invalidValue`` if `value` is negative or needs more digits, or `digitCount` isn't 1
    ///   through 19; ``BytesError/insufficientCapacity`` if fewer than `digitCount` bytes are free. Nothing is
    ///   written either way.
    @export(implementation)
    mutating func write<I: BinaryInteger>(_ value: I, asciiDigits digitCount: Int) throws(BytesError) {
        guard digitCount >= 1 && digitCount <= 19, value >= 0, let number = UInt64(exactly: value) else { throw .invalidValue }
        var digits = InlineArray<19, UInt8>(repeating: 0x30)
        var remaining = number
        var index = digitCount
        while index > 0 {
            index &-= 1
            digits[index] = 0x30 &+ UInt8(truncatingIfNeeded: remaining % 10)
            remaining /= 10
        }
        guard remaining == 0 else { throw .invalidValue }
        try write(digits.span.bytes.extracting(first: digitCount))
    }

    /// Writes `value` as exactly `digitCount` ASCII octal digits, most significant first, with leading zeros: the
    /// counterpart of ``GenericBytesReader/read(_:asciiOctalDigits:)``.
    ///
    /// - Parameters:
    ///   - value: A number from 0 to 8^`digitCount` − 1.
    ///   - digitCount: How many digits, 1 through 21.
    /// - Throws: ``BytesError/invalidValue`` if `value` is negative or needs more digits, or `digitCount` isn't 1
    ///   through 21; ``BytesError/insufficientCapacity`` if fewer than `digitCount` bytes are free. Nothing is
    ///   written either way.
    @export(implementation)
    mutating func write<I: BinaryInteger>(_ value: I, asciiOctalDigits digitCount: Int) throws(BytesError) {
        // 21 digits are 63 bits, so the shift is at most 63.
        guard digitCount >= 1 && digitCount <= 21, value >= 0, let number = UInt64(exactly: value),
              number &>> UInt64(3 &* digitCount) == 0 else { throw .invalidValue }
        var digits = InlineArray<21, UInt8>(repeating: 0x30)
        var remaining = number
        var index = digitCount
        while index > 0 {
            index &-= 1
            digits[index] = 0x30 | UInt8(truncatingIfNeeded: remaining & 7)
            remaining &>>= 3
        }
        try write(digits.span.bytes.extracting(first: digitCount))
    }

    /// Writes `value` as exactly `digitCount` ASCII hexadecimal digits, most significant first, with leading zeros:
    /// the counterpart of ``GenericBytesReader/read(_:asciiHexDigits:)``.
    ///
    /// - Parameters:
    ///   - value: A number from 0 to 16^`digitCount` − 1.
    ///   - digitCount: How many digits, 1 through 16.
    ///   - uppercase: Whether to write `A`–`F` rather than `a`–`f`.
    /// - Throws: ``BytesError/invalidValue`` if `value` is negative or needs more digits, or `digitCount` isn't 1
    ///   through 16; ``BytesError/insufficientCapacity`` if fewer than `digitCount` bytes are free. Nothing is
    ///   written either way.
    @export(implementation)
    mutating func write<I: BinaryInteger>(_ value: I, asciiHexDigits digitCount: Int, uppercase: Bool = false) throws(BytesError) {
        // 16 digits hold every `UInt64`; a shift of 64 would wrap (`&>>`), so it's checked only below 16.
        guard digitCount >= 1 && digitCount <= 16, value >= 0, let number = UInt64(exactly: value),
              digitCount == 16 || number &>> UInt64(4 &* digitCount) == 0 else { throw .invalidValue }
        let letters: UInt8 = uppercase ? 0x37 : 0x57 // "A" − 10, "a" − 10.
        var digits = InlineArray<16, UInt8>(repeating: 0x30)
        var remaining = number
        var index = digitCount
        while index > 0 {
            index &-= 1
            let digit = UInt8(truncatingIfNeeded: remaining & 0xF)
            digits[index] = digit &+ (digit < 10 ? 0x30 : letters)
            remaining &>>= 4
        }
        try write(digits.span.bytes.extracting(first: digitCount))
    }
}
