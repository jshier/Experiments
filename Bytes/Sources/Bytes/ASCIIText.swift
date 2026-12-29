// ASCII text built in arrays and compared without case: numbers in decimal, literals, host and field names.

// MARK: - Decimal numbers

/// The digits of a number in decimal, at the end of 20 bytes: enough for `UInt64.max`.
@usableFromInline @frozen
struct _DecimalDigits {
    @usableFromInline var bytes = InlineArray<20, UInt8>(repeating: 0)
    @usableFromInline var start = 20

    @inlinable @inline(__always)
    init(_ magnitude: UInt) {
        var rest = magnitude
        repeat {
            let quotient = rest / 10
            start &-= 1
            bytes[start] = 0x30 | UInt8(truncatingIfNeeded: rest &- quotient &* 10)
            rest = quotient
        } while rest != 0
    }

    @inlinable
    var span: RawSpan {
        @_lifetime(borrow self) @inline(__always) borrowing get { bytes.span.bytes.extracting(start..<20) }
    }
}

public extension [UInt8] {
    /// Appends `number` in decimal, with `-` before a negative one, right aligned in at least `minimumWidth` bytes.
    ///
    /// ```swift
    /// head.append(asciiDecimal: body.count)                        // 1234
    /// text.append(asciiDecimal: minutes, minimumWidth: 2)          // 07, C's %02d
    /// text.append(asciiDecimal: percent, minimumWidth: 3, fill: 0x20) // "  7", C's %3d
    /// ```
    ///
    /// - Parameters:
    ///   - number: The number to append.
    ///   - minimumWidth: The fewest bytes to append, the sign's included; a longer number isn't cut.
    ///   - fill: What goes before a shorter number: zeros, which follow the sign, or another byte, which precedes it.
    @inlinable
    mutating func append(asciiDecimal number: Int, minimumWidth: Int = 0, fill: UInt8 = 0x30) {
        let digits = _DecimalDigits(number.magnitude)
        let isNegative = number < 0
        let padding = minimumWidth &- (20 &- digits.start) &- (isNegative ? 1 : 0)
        if isNegative, fill == 0x30 || padding <= 0 { append(0x2D) }
        if padding > 0 {
            append(contentsOf: repeatElement(fill, count: padding))
            if isNegative, fill != 0x30 { append(0x2D) }
        }
        append(copying: digits.span)
    }

    /// Appends `number` in decimal with `fractionDigits` digits after the point, rounded as C's `%.3f` rounds: to the nearest, and to the even one of two.
    ///
    /// ```swift
    /// line.append(asciiDecimal: 0.1445, fractionDigits: 3) // 0.144
    /// ```
    ///
    /// It isn't for numbers of any size. It rounds as C does up to about 2^53 / 10^`fractionDigits` (9 × 10^12 with three digits); past that the last digits may
    /// differ from C's, and from 2^63 / 10^`fractionDigits` on, it's the largest that is.
    ///
    /// - Parameters:
    ///   - number: The number to append; `nan` and `inf` if it's that.
    ///   - fractionDigits: How many digits follow the point, 15 at most; none, and no point, for 0.
    @inlinable
    mutating func append(asciiDecimal number: Double, fractionDigits: Int) {
        if number.sign == .minus, !number.isNaN { append(0x2D) }
        guard number.isFinite else { return append(contentsOf: number.isNaN ? [0x6E, 0x61, 0x6E] : [0x69, 0x6E, 0x66]) }
        var scale: UInt = 1
        for _ in 0..<fractionDigits { scale &*= 10 }
        // The product is rounded once itself, which may turn what's nearly a half into one: what that took away says where it was.
        let magnitude = number.magnitude, product = magnitude * Double(scale)
        var units = product < 0x1p63 ? UInt(product) : UInt(Int.max)
        if product < 0x1p52 {
            let rest = product - Double(units), error = (-product).addingProduct(magnitude, Double(scale))
            if rest > 0.5 || rest == 0.5 && (error > 0 || error == 0 && units & 1 == 1) { units &+= 1 }
        }
        append(copying: _DecimalDigits(units / scale).span)
        guard fractionDigits > 0 else { return }
        append(0x2E)
        append(asciiDecimal: Int(units % scale), minimumWidth: fractionDigits)
    }

    /// Appends two hexadecimal digits for each of `bytes`: a digest in a header, an escape.
    ///
    /// ```swift
    /// text.append(asciiHexadecimalOf: digest.span.bytes)
    /// ```
    ///
    /// - Parameters:
    ///   - bytes: The bytes to spell.
    ///   - uppercase: Whether the letters are `A` to `F`, not `a` to `f`.
    @inlinable
    mutating func append(asciiHexadecimalOf bytes: RawSpan, uppercase: Bool = false) {
        let letters: UInt8 = uppercase ? 0x37 : 0x57
        for offset in 0..<bytes.byteCount {
            let byte = bytes.byte(at: offset), high = byte &>> 4, low = byte & 15
            append(high < 10 ? 0x30 | high : letters &+ high)
            append(low < 10 ? 0x30 | low : letters &+ low)
        }
    }

    /// Appends `number` in hexadecimal, after zeros if it has fewer than `minimumWidth` digits.
    ///
    /// ```swift
    /// line.append(asciiHexadecimal: offset, minimumWidth: 4) // 0040, C's %04lx
    /// ```
    ///
    /// - Parameters:
    ///   - number: The number to append.
    ///   - minimumWidth: The fewest digits to append, 16 at most; a longer number isn't cut.
    ///   - uppercase: Whether the letters are `A` to `F`, not `a` to `f`.
    /// - Precondition: `minimumWidth` is 16 at most.
    @inlinable
    mutating func append(asciiHexadecimal number: UInt, minimumWidth: Int = 1, uppercase: Bool = false) {
        precondition(minimumWidth <= 16, "A number has at most 16 hexadecimal digits")
        let letters: UInt8 = uppercase ? 0x37 : 0x57
        let digitCount = Swift.max((UInt.bitWidth &- number.leadingZeroBitCount &+ 3) &>> 2, minimumWidth, 1)
        for place in (0..<digitCount).reversed() {
            let digit = UInt8(truncatingIfNeeded: number &>> UInt(4 &* place)) & 15
            append(digit < 10 ? 0x30 | digit : letters &+ digit)
        }
    }

    /// Appends a literal's bytes.
    ///
    /// ```swift
    /// head.append(ascii: "HTTP/1.1 ")
    /// ```
    @inlinable @inline(__always)
    mutating func append(ascii text: StaticString) { append(copying: text.bytes) }
}

public extension GenericBytesWriter {
    /// Writes `number` in decimal, with `-` before a negative one: a length or a port in a text format.
    ///
    /// - Throws: ``BytesError/insufficientCapacity`` if it doesn't fit. Nothing is written then.
    @export(implementation) @inline(__always)
    mutating func write(asciiDecimal number: Int) throws(BytesError) {
        var digits = _DecimalDigits(number.magnitude)
        if number < 0 {
            // At most 19 digits: `Int.min`'s magnitude is 2^63.
            digits.start &-= 1
            digits.bytes[digits.start] = 0x2D
        }
        try write(digits.span)
    }
}

// MARK: - Trimming

public extension RawSpan {
    /// These bytes without the blanks (spaces and tabs) at their start and end; empty if they're all blanks. Line ends
    /// stay: a value read up to a line feed keeps its carriage return.
    ///
    /// ```swift
    /// let value = line.extracting((colon + 1)...).trimmingASCIIBlanks()
    /// ```
    @inlinable
    @_lifetime(copy self)
    func trimmingASCIIBlanks() -> RawSpan {
        var start = 0, end = byteCount
        while start < end, byte(at: start).isASCIIBlank {
            start &+= 1
        }
        while end > start, byte(at: end &- 1).isASCIIBlank {
            end &-= 1
        }
        return extracting(start..<end)
    }
}

// MARK: - Comparing without case

public extension RawSpan {
    /// Whether `other` has the same bytes, ASCII letters compared without case: host names, field names, schemes.
    ///
    /// Only letters fold: `@` isn't `` ` ``, and bytes from 0x80 up are compared as they are. Eight bytes at a time. Not constant time: never
    /// for secrets.
    @inlinable
    func equalsIgnoringASCIICase(_ other: RawSpan) -> Bool {
        let count = byteCount
        guard count == other.byteCount else { return false }
        if count >= 8 {
            var offset = 0
            // Unsafe: unchecked loads. Safe: `offset` is at most `count - 8`, and both have `count` bytes.
            while offset < count &- 8 {
                guard unsafe _CaseFolding.areEqual(Load.rawBytes(UInt64.self, from: self, at: offset),
                                                   Load.rawBytes(UInt64.self, from: other, at: offset)) else { return false }
                offset &+= 8
            }
            // The last eight, some of them again. Unsafe and safe as above: `count` is at least 8.
            return unsafe _CaseFolding.areEqual(Load.rawBytes(UInt64.self, from: self, at: count &- 8),
                                                Load.rawBytes(UInt64.self, from: other, at: count &- 8))
        }
        if count >= 4 {
            // The first four and the last four, in one word. Unsafe: unchecked loads. Safe: both have at least four bytes.
            let first = unsafe UInt64(Load.rawBytes(UInt32.self, from: self, at: 0)) &<< 32
                | UInt64(Load.rawBytes(UInt32.self, from: self, at: count &- 4))
            let second = unsafe UInt64(Load.rawBytes(UInt32.self, from: other, at: 0)) &<< 32
                | UInt64(Load.rawBytes(UInt32.self, from: other, at: count &- 4))
            return _CaseFolding.areEqual(first, second)
        }
        for offset in 0..<count where byte(at: offset).asciiLowercased != other.byte(at: offset).asciiLowercased {
            return false
        }
        return true
    }

    /// Whether these are `text`'s bytes, ASCII letters compared without case.
    @inlinable @inline(__always)
    func equalsIgnoringASCIICase(_ text: StaticString) -> Bool { equalsIgnoringASCIICase(text.bytes) }

    /// Whether the first bytes are `prefix`, ASCII letters compared without case.
    @inlinable @inline(__always)
    func hasPrefixIgnoringASCIICase(_ prefix: RawSpan) -> Bool {
        byteCount >= prefix.byteCount && extracting(first: prefix.byteCount).equalsIgnoringASCIICase(prefix)
    }

    /// Whether the first bytes are `prefix`'s, ASCII letters compared without case: a scheme before its `:`.
    @inlinable @inline(__always)
    func hasPrefixIgnoringASCIICase(_ prefix: StaticString) -> Bool { hasPrefixIgnoringASCIICase(prefix.bytes) }

    /// Whether the last bytes are `suffix`, ASCII letters compared without case: a domain a host may be in.
    @inlinable @inline(__always)
    func hasSuffixIgnoringASCIICase(_ suffix: RawSpan) -> Bool {
        byteCount >= suffix.byteCount && extracting(last: suffix.byteCount).equalsIgnoringASCIICase(suffix)
    }
}

/// Eight bytes compared without case, in one word.
@usableFromInline
enum _CaseFolding {
    /// Whether the lanes of `a` and `b` are equal, or the same letter in two cases.
    @inlinable @inline(__always)
    static func areEqual(_ a: UInt64, _ b: UInt64) -> Bool {
        let low7: UInt64 = 0x7F7F_7F7F_7F7F_7F7F
        let lowered = a | 0x2020_2020_2020_2020
        // Bit 7 of each lane of `lowered` from `a` up, and of each past `z`; a lane from 0x80 up is neither. No sum carries into the next lane.
        let fromA = (lowered & low7) &+ 0x1F1F_1F1F_1F1F_1F1F
        let pastZ = (lowered & low7) &+ 0x0505_0505_0505_0505
        let letters = fromA & ~pastZ & ~lowered & ~low7
        // All that may differ is bit 5, where `a` has a letter: then `b` has it too, in the other case.
        return (a ^ b) & ~(letters &>> 2) == 0
    }
}

// MARK: - Sections

public extension [UInt8] {
    /// Appends what `body` appends, after its length as `lengthType` in `byteOrder`: TLS's vectors, a DNS message over TCP.
    ///
    /// ```swift
    /// message.append(sectionPrefixedBy: Byte2.self, .bigEndian) { names in
    ///     names.append(copying: host)
    /// }
    /// ```
    ///
    /// The array form of ``GenericBytesWriter/write(sectionPrefixedBy:_:_:)``. `body` only appends.
    ///
    /// - Precondition: The section's length fits `lengthType`, as for ``append(_:as:_:)``.
    @inlinable @inline(__always)
    mutating func append<L: ByteGroup>(sectionPrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, _ body: (inout [UInt8]) -> Void) {
        _append(lengthByteCount: L.byteCount, byteOrder, body)
    }

    /// Appends what `body` appends, after its length in one byte.
    ///
    /// - Precondition: The section has at most 255 bytes.
    @inlinable @inline(__always)
    mutating func append(sectionPrefixedBy _: UInt8.Type, _ body: (inout [UInt8]) -> Void) {
        _append(lengthByteCount: 1, .bigEndian, body)
    }

    @inlinable
    internal mutating func _append(lengthByteCount: Int, _ byteOrder: ByteOrder, _ body: (inout [UInt8]) -> Void) {
        let start = count
        append(contentsOf: repeatElement(0, count: lengthByteCount))
        body(&self)
        let length = count - start - lengthByteCount
        precondition(length >= 0 && UInt64(length) >> UInt64(8 * lengthByteCount) == 0, "A section too long for its length field")
        for index in 0..<lengthByteCount {
            let place = byteOrder == .bigEndian ? lengthByteCount - 1 - index : index
            self[start + index] = UInt8(truncatingIfNeeded: length >> (8 * place))
        }
    }
}
