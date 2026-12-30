// UTF-16 as archives and certificates store it, in either byte order, to UTF-8: names of 7z, TNEF, LHA (UNLHA32's), X.509's BMP strings.
//
// Out of line, not `@inlinable`, as the code pages are: a name is converted once.

/// UTF-16 text in memory, in either byte order: its end found, and converted to UTF-8.
///
/// ```swift
/// let name = UTF16Text.string(field, .bigEndian)
/// UTF16Text.appendUTF8(of: field, .littleEndian, to: &names)
/// ```
///
/// A surrogate without its other half becomes U+FFFD, one for each, as `String(decoding:as:)` makes it; ``appendUTF8(of:_:to:)`` says how many there were, for formats that refuse them. The last
/// byte of an odd count isn't a unit, and is left out.
public enum UTF16Text {
    /// Where `unit` is first, in units: text's end, at its first 0.
    ///
    /// - Parameters:
    ///   - unit: The code unit to find.
    ///   - bytes: The text.
    ///   - byteOrder: The text's byte order.
    /// - Returns: The count of units before it, or `nil` where there's none.
    public static func firstIndex(of unit: UInt16, in bytes: RawSpan, _ byteOrder: ByteOrder) -> Int? {
        // Compared as it's stored.
        let stored = isBigEndian(byteOrder) ? unit.bigEndian : unit.littleEndian
        let count = bytes.byteCount &>> 1, wanted = SIMD8(repeating: stored)
        // Unsafe: loads without checks. Safe: `count` units of two bytes are in the span, and each load ends within them.
        let bytes = UncheckedRawSpan(bytes)
        var index = 0
        while index &+ 8 <= count {
            let matches = unsafe ByteMatches(highBits: bitCast((vector(bytes, at: index) .== wanted)._storage, to: SIMD16<UInt8>.self))
            if let lane = matches.firstIndex { return index &+ lane &>> 1 }
            index &+= 8
        }
        while index < count {
            if unsafe UInt16(truncatingIfNeeded: self.unit(bytes, at: index)) == stored { return index }
            index &+= 1
        }
        return nil
    }

    /// The text as a string.
    ///
    /// - Parameters:
    ///   - bytes: The text, whole: a 0 in it is a character.
    ///   - byteOrder: Its byte order.
    /// - Returns: The string, as large as its UTF-8.
    public static func string(_ bytes: RawSpan, _ byteOrder: ByteOrder) -> String {
        let count = bytes.byteCount &>> 1
        // On the stack for a name's length, then copied: the string takes no more than it needs, and UTF-8 made here needn't be validated.
        return withUnsafeTemporaryAllocation(byteCount: count &* 3, alignment: 1) { room in
            // Unsafe: raw memory, and UTF-8 taken as valid. Safe: there are three bytes for each unit, as `convert` asks, which writes the bytes it counts, valid ones, and
            // the string copies them. An empty buffer may have no address: then there's no unit.
            guard count > 0, let start = room.baseAddress else { return "" }
            let byteCount = unsafe convert(bytes, byteOrder, to: start).byteCount
            let utf8 = unsafe Span<UInt8>(_unsafeStart: start.assumingMemoryBound(to: UInt8.self), count: byteCount)
            return unsafe String(copying: UTF8Span(unchecked: utf8, isKnownASCII: byteCount == count))
        }
    }

    /// Appends the text as UTF-8. Nothing is written past what's appended, not into the array's spare room either (a password's characters).
    ///
    /// - Parameters:
    ///   - bytes: The text, whole: a 0 in it is a character.
    ///   - byteOrder: Its byte order.
    ///   - output: What the UTF-8 is appended to. An array with room for three bytes a unit isn't reallocated.
    /// - Returns: How many surrogates had no other half, each now U+FFFD.
    @discardableResult
    public static func appendUTF8(of bytes: RawSpan, _ byteOrder: ByteOrder, to output: inout [UInt8]) -> Int {
        let count = bytes.byteCount &>> 1
        guard count > 0 else { return 0 }
        var unpaired = 0
        output.append(addingCapacity: count &* 3) { (span: inout OutputSpan<UInt8>) in
            // Unsafe: the span's free memory. Safe: there are three bytes for each unit, as `convert` asks, and the bytes it wrote are those counted.
            unsafe span.withUnsafeMutableBufferPointer { buffer, initializedCount in
                let start = unsafe UnsafeMutableRawPointer(buffer.baseAddress.unsafelyUnwrapped + initializedCount)
                let result = unsafe convert(bytes, byteOrder, to: start)
                initializedCount &+= result.byteCount
                unpaired = result.unpaired
            }
        }
        return unpaired
    }

    // MARK: Conversion

    /// Writes `bytes` as UTF-8 at `output`, which has room for three bytes a unit: how many bytes, and how many surrogates had no other half.
    ///
    /// A loop for each byte order, so that neither asks at each unit.
    @unsafe
    static func convert(_ bytes: RawSpan, _ byteOrder: ByteOrder, to output: UnsafeMutableRawPointer) -> (byteCount: Int, unpaired: Int) {
        isBigEndian(byteOrder) ? unsafe convertBigEndian(bytes, to: output) : unsafe convertLittleEndian(bytes, to: output)
    }

    /// (A `switch`: the standard library's `ByteOrder.==` is a call.)
    @inline(__always)
    private static func isBigEndian(_ byteOrder: ByteOrder) -> Bool {
        switch byteOrder {
        case .bigEndian: true
        case .littleEndian: false
        }
    }

    @unsafe @inline(never)
    private static func convertLittleEndian(_ bytes: RawSpan, to output: UnsafeMutableRawPointer) -> (byteCount: Int, unpaired: Int) {
        unsafe convert(UncheckedRawSpan(bytes), swapped: false, to: output)
    }

    @unsafe @inline(never)
    private static func convertBigEndian(_ bytes: RawSpan, to output: UnsafeMutableRawPointer) -> (byteCount: Int, unpaired: Int) {
        unsafe convert(UncheckedRawSpan(bytes), swapped: true, to: output)
    }

    /// Eight units at a time where they're alike: ASCII, or two or three bytes each; others one by one.
    ///
    /// Unsafe: loads and stores without checks. Safe: a load ends within the count of units, and what's written for a unit is at most its three bytes of room. Eight bytes are stored for eight units
    /// that may not all be ASCII: at least as many follow, so all of them are written again.
    @unsafe @inline(__always)
    private static func convert(_ bytes: UncheckedRawSpan, swapped: Bool, to output: UnsafeMutableRawPointer) -> (byteCount: Int, unpaired: Int) {
        let count = bytes.byteCount &>> 1
        var index = 0, place = unsafe output, unpaired = 0
        while index < count {
            // ASCII.
            while index &+ 8 <= count {
                let units = unsafe native(vector(bytes, at: index), swapped: swapped)
                unsafe place.storeBytes(of: bitCast(units, to: SIMD16<UInt8>.self).evenBytes, as: UInt64.self)
                let high = bitCast(units & SIMD8(repeating: 0xFF80), to: SIMD2<UInt64>.self)
                guard high.x | high.y == 0 else {
                    let ascii = high.x != 0 ? high.x.trailingZeroBitCount &>> 4 : 4 &+ high.y.trailingZeroBitCount &>> 4
                    index &+= ascii
                    unsafe place += ascii
                    break
                }
                index &+= 8
                unsafe place += 8
            }
            // Then others, up to the next that's ASCII. (Or, among the last seven units, one that is.)
            while index < count {
                var unit = unsafe native(unit(bytes, at: index), swapped: swapped)
                if unit < 0x80 {
                    unsafe place.storeBytes(of: UInt8(truncatingIfNeeded: unit), as: UInt8.self)
                    index &+= 1
                    unsafe place += 1
                    if index &+ 8 <= count { break }
                    continue
                }
                // Eight of them, probably, if the last one is.
                if index &+ 8 <= count, unsafe native(self.unit(bytes, at: index &+ 7), swapped: swapped) >= 0x80 {
                    let units = unsafe native(vector(bytes, at: index), swapped: swapped)
                    if unit < 0x800 {
                        if areAll(units &- SIMD8(repeating: 0x80) .< SIMD8(repeating: 0x780)) {
                            unsafe place.storeBytes(of: twoBytes(units), as: SIMD8<UInt16>.self)
                            index &+= 8
                            unsafe place += 16
                            continue
                        }
                    } else if areAll((units .>= SIMD8(repeating: 0x800)) .& ((units & SIMD8(repeating: 0xF800)) .!= SIMD8(repeating: 0xD800))) {
                        let (first, last) = threeBytes(units)
                        unsafe place.storeBytes(of: first, as: SIMD16<UInt8>.self)
                        unsafe place.storeBytes(of: last, toByteOffset: 16, as: UInt64.self)
                        index &+= 8
                        unsafe place += 24
                        continue
                    }
                }
                index &+= 1
                if unit < 0x800 {
                    unsafe place.storeBytes(of: UInt16(truncatingIfNeeded: 0x80C0 | unit &>> 6 | (unit & 0x3F) &<< 8).littleEndian, as: UInt16.self)
                    unsafe place += 2
                    continue
                }
                if unit & 0xF800 == 0xD800 {
                    let next = index < count ? unsafe native(self.unit(bytes, at: index), swapped: swapped) : 0
                    if unit < 0xDC00, next & 0xFC00 == 0xDC00 {
                        let scalar = 0x10000 &+ (unit &- 0xD800) &<< 10 &+ (next &- 0xDC00)
                        let encoded = 0x8080_80F0 | scalar &>> 18 | (scalar &>> 12 & 0x3F) &<< 8 | (scalar &>> 6 & 0x3F) &<< 16 | (scalar & 0x3F) &<< 24
                        unsafe place.storeBytes(of: encoded.littleEndian, as: UInt32.self)
                        index &+= 1
                        unsafe place += 4
                        continue
                    }
                    unit = 0xFFFD
                    unpaired &+= 1
                }
                unsafe place.storeBytes(of: UInt16(truncatingIfNeeded: 0x80E0 | unit &>> 12 | (unit &>> 6 & 0x3F) &<< 8).littleEndian, as: UInt16.self)
                unsafe place.storeBytes(of: UInt8(truncatingIfNeeded: 0x80 | unit & 0x3F), toByteOffset: 2, as: UInt8.self)
                unsafe place += 3
            }
        }
        return unsafe (place - output, unpaired)
    }

    /// Eight units below 0x800 and past ASCII, each as its two bytes.
    @inline(__always)
    private static func twoBytes(_ units: SIMD8<UInt16>) -> SIMD8<UInt16> {
        SIMD8(repeating: 0x80C0) | units &>> SIMD8(repeating: 6) | (units & SIMD8(repeating: 0x3F)) &<< SIMD8(repeating: 8)
    }

    /// Eight units of three bytes each: the 24 bytes.
    @inline(__always)
    private static func threeBytes(_ units: SIMD8<UInt16>) -> (SIMD16<UInt8>, UInt64) {
        let six = SIMD8<UInt16>(repeating: 0x3F)
        let firstTwo = SIMD8(repeating: 0x80E0) | units &>> SIMD8(repeating: 12) | (units &>> SIMD8(repeating: 6) & six) &<< SIMD8(repeating: 8)
        let third = SIMD8(repeating: 0x80) | units & six
        let table = (bitCast(firstTwo, to: SIMD16<UInt8>.self), bitCast(third, to: SIMD16<UInt8>.self), SIMD16<UInt8>())
        let first: Byte16 = 0x00_01_10_02_03_12_04_05_14_06_07_16_08_09_18_0A
        let last: Byte16 = 0x0B_1A_0C_0D_1C_0E_0F_1E_00_00_00_00_00_00_00_00
        return (ByteLanes(first.vector).lookup(in: table), bitCast(ByteLanes(last.vector).lookup(in: table), to: SIMD2<UInt64>.self).x)
    }

    // MARK: Units

    /// Eight units from `index` on, as they're stored.
    @unsafe @inline(__always)
    private static func vector(_ bytes: UncheckedRawSpan, at index: Int) -> SIMD8<UInt16> {
        // Unsafe: a load without a check. Safe: the caller's.
        unsafe bitCast(bytes.sixteenBytes(at: index &<< 1), to: SIMD8<UInt16>.self)
    }

    /// The unit at `index`, as it's stored.
    @unsafe @inline(__always)
    private static func unit(_ bytes: UncheckedRawSpan, at index: Int) -> UInt32 {
        // Unsafe: loads without checks. Safe: the caller's.
        unsafe UInt32(bytes.byte(at: index &<< 1)) | UInt32(bytes.byte(at: index &<< 1 &+ 1)) &<< 8
    }

    @inline(__always)
    private static func native(_ unit: UInt32, swapped: Bool) -> UInt32 {
        swapped ? unit &>> 8 | (unit & 0xFF) &<< 8 : unit
    }

    @inline(__always)
    private static func native(_ units: SIMD8<UInt16>, swapped: Bool) -> SIMD8<UInt16> {
        swapped ? units &>> SIMD8(repeating: 8) | units &<< SIMD8(repeating: 8) : units
    }

    @inline(__always)
    private static func areAll(_ mask: SIMDMask<SIMD8<Int16>>) -> Bool {
        let words = bitCast(mask._storage, to: SIMD2<UInt64>.self)
        return words.x & words.y == .max
    }
}

private extension SIMD16<UInt8> {
    /// The low byte of each pair, as one word.
    @inline(__always)
    var evenBytes: UInt64 { bitCast(bitCast(self, to: SIMD8<UInt16>.self)._lowBytes, to: UInt64.self) }
}
