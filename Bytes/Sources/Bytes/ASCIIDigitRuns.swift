// Decimal digits up to whatever follows them: numbers in a text whose length isn't known beforehand. (`init(asciiDigits:)` reads delimited ones.)

public extension RawSpan {
    /// The number the ASCII digits at `offset` spell, and where they end: at the first byte that isn't a digit, or at the span's end.
    ///
    /// ```swift
    /// let port = text.asciiDigitRun(at: colon + 1)
    /// guard port.end > colon + 1 else { throw .invalidValue }
    /// ```
    ///
    /// Eight digits at a time while eight bytes remain: found, checked, and combined in one word, without a loop over them. (``GenericBytesReader/read(_:asciiDigitsUpTo:)``
    /// is the cursor's form, for a number with a limit; this one tells zeros before the number, and digits past any limit, by where it ends.)
    ///
    /// - Parameter offset: Where the digits start, 0 through `byteCount`.
    /// - Returns: The number, 0 if there are no digits, and the offset after its last digit. A number of 20 digits and more may have wrapped: the caller looks
    ///   at how many there were.
    /// - Precondition: `offset` is 0 through `byteCount`.
    @inlinable @inline(__always)
    func asciiDigitRun(at offset: Int) -> (value: UInt64, end: Int) {
        precondition(UInt(bitPattern: offset) <= UInt(bitPattern: byteCount), "Digits starting outside the span")
        var value: UInt64 = 0, end = offset
        while byteCount &- end >= 8 {
            // Unsafe: an unchecked load. Safe: `0 <= end <= byteCount - 8`.
            let values = unsafe Load.little(UInt64.self, from: self, at: end) ^ 0x3030_3030_3030_3030
            // The high bit of each byte that isn't a digit; a carry out of one only reaches bytes after it.
            let others = ((values &+ 0x7676_7676_7676_7676) | values) & 0x8080_8080_8080_8080
            guard others != 0 else {
                value = value &* 100_000_000 &+ GenericBytesReader<ByteAligned>._combineASCIIDigits(values)
                end &+= 8
                continue
            }
            let count = others.trailingZeroBitCount &>> 3
            guard count > 0 else { return (value, end) }
            // The digits moved to the word's top: zeros come in before them.
            let last = GenericBytesReader<ByteAligned>._combineASCIIDigits(values &<< UInt64(64 &- 8 &* count))
            if end > offset {
                for _ in 0..<count { value = value &* 10 }
            }
            return (value &+ last, end &+ count)
        }
        while end < byteCount {
            // Unsafe: an unchecked load. Safe: `0 <= end < byteCount`.
            let digit = unsafe unsafeLoad(fromUncheckedByteOffset: end, as: UInt8.self) &- 0x30
            guard digit < 10 else { break }
            value = value &* 10 &+ UInt64(digit)
            end &+= 1
        }
        return (value, end)
    }

    /// The number that the `count` bytes before `end` spell, or `nil` if one of them isn't a digit: for digits whose place is known already.
    ///
    /// No loop, and one branch, on whether there are more than eight.
    ///
    /// - Precondition: `count` is 1 through 16, and the span has 8 bytes before `end`, 16 if `count` is above 8.
    @inlinable @inline(__always)
    func asciiDigits(before end: Int, count: Int) -> UInt64? {
        precondition(count >= 1 && count <= 16 && end >= (count > 8 ? 16 : 8) && end <= byteCount, "Digits outside the span")
        // Unsafe, both: unchecked loads. Safe: 8 or 16 bytes before `end` are there (just checked).
        var last = unsafe Load.little(UInt64.self, from: self, at: end &- 8) ^ 0x3030_3030_3030_3030
        guard count > 8 else {
            // What's before the digits is shifted out, and in again as zeros.
            let shift = UInt64(64 &- 8 &* count)
            last = (last &>> shift) &<< shift
            guard ((last &+ 0x7676_7676_7676_7676) | last) & 0x8080_8080_8080_8080 == 0 else { return nil }
            return GenericBytesReader<ByteAligned>._combineASCIIDigits(last)
        }
        let shift = UInt64(128 &- 8 &* count)
        let first = unsafe ((Load.little(UInt64.self, from: self, at: end &- 16) ^ 0x3030_3030_3030_3030) &>> shift) &<< shift
        guard ((last &+ 0x7676_7676_7676_7676) | last | (first &+ 0x7676_7676_7676_7676) | first) & 0x8080_8080_8080_8080 == 0 else { return nil }
        return GenericBytesReader<ByteAligned>._combineASCIIDigits(first) &* 100_000_000 &+ GenericBytesReader<ByteAligned>._combineASCIIDigits(last)
    }
}
