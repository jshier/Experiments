internal import Bytes

// MARK: - Integers

extension JSONTextWriter {
    /// An integer's digits, after a minus if it's negative.
    @export(implementation) @inline(always)
    mutating func write(_ value: Int64) {
        reserve(32)
        // The minus is always stored, and only counts if there is one.
        // Unsafe: a store without a check. Safe: there's room.
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        unsafe place = JSONDigits.store(value.magnitude, at: place + (value < 0 ? 1 : 0))
    }

    @export(implementation) @inline(always)
    mutating func write(_ value: UInt64) {
        reserve(32)
        // Unsafe and safe as above.
        unsafe place = JSONDigits.store(value, at: place)
    }
}

extension JSONTextWriter {
    /// A number's text as it is.
    mutating func write(digits text: String) {
        let bytes = text.utf8.span.bytes, count = bytes.byteCount
        reserve(count)
        // Unsafe: a copy without a check. Safe: there's room.
        bytes.withUnsafeBytes { bytes in
            if let start = bytes.baseAddress { unsafe place.copyMemory(from: start, byteCount: count) }
        }
        unsafe place += count
    }
}

/// Decimal digits, eight at a time in one word.
@usableFromInline enum JSONDigits {
    /// The eight digits of a number below 10^8, the first one in the lowest byte.
    @inlinable @inline(always)
    static func eight(_ value: UInt64) -> UInt64 {
        // Halves of four digits, quarters of two, and digits: each a division by multiplication in all parts at once.
        let four = (value &* 109_951_163) &>> 40, halves = four | (value &- four &* 10000) &<< 32
        let two = (halves &* 10486) &>> 20 & 0x0000_007F_0000_007F, quarters = two | (halves &- two &* 100) &<< 16
        let one = (quarters &* 103) &>> 10 & 0x000F_000F_000F_000F
        return one | (quarters &- one &* 10) &<< 8
    }

    /// Stores a number's digits, without zeros before them. Needs room for 24 bytes.
    ///
    /// - Returns: The place after them.
    @unsafe @inlinable @inline(always)
    static func store(_ value: UInt64, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        if value < 100_000_000 { return unsafe storeFirst(value, at: place) }
        return unsafe storeLong(value, at: place)
    }

    /// The same for one of up to eight digits.
    @unsafe @inlinable @inline(always)
    static func storeFirst(_ value: UInt64, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        // (The highest bit, so that the last of eight zeros stays.)
        let digits = eight(value), zeros = (digits | 1 &<< 56).trailingZeroBitCount & 0x38
        // Unsafe: a store without a check. Safe: the caller has made room.
        unsafe place.storeBytes(of: ((digits | 0x3030_3030_3030_3030) &>> UInt64(zeros)).littleEndian, as: UInt64.self)
        return unsafe place + (8 &- zeros &>> 3)
    }

    @unsafe @usableFromInline @inline(never)
    static func storeLong(_ value: UInt64, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let (upper, last) = value.quotientAndRemainder(dividingBy: 100_000_000)
        // Unsafe and safe as above.
        if likely(upper < 100_000_000) {
            // From 9 to 16: all of them at once, and the first eight without the zeros before them.
            let text = bitCast(sixteen(upper, last) | SIMD16(repeating: UInt8(ascii: "0")), to: SIMD2<UInt64>.self), zeros = (text.x & 0x0F0F_0F0F_0F0F_0F0F).trailingZeroBitCount & 0x38
            unsafe place.storeBytes(of: (text.x &>> UInt64(zeros)).littleEndian, as: UInt64.self)
            let place = unsafe place + (8 &- zeros &>> 3)
            unsafe place.storeBytes(of: text.y.littleEndian, as: UInt64.self)
            return unsafe place + 8
        }
        let (first, middle) = upper.quotientAndRemainder(dividingBy: 100_000_000), place = unsafe storeFirst(first, at: place)
        unsafe place.storeBytes(of: sixteen(middle, last) | SIMD16(repeating: UInt8(ascii: "0")), as: SIMD16<UInt8>.self)
        return unsafe place + 16
    }
}

public extension JSONWritable where Self: FixedWidthInteger {
    @export(implementation) @inline(always)
    func write(to writer: inout JSONTextWriter) {
        if Self.bitWidth <= 64 {
            if Self.isSigned { writer.write(Int64(truncatingIfNeeded: self)) } else { writer.write(UInt64(truncatingIfNeeded: self)) }
        } else {
            writer.writeDescription(String(self))
        }
    }
}

extension Int: JSONWritable {}
extension Int64: JSONWritable {}
extension Int32: JSONWritable {}
extension Int16: JSONWritable {}
extension Int8: JSONWritable {}
extension UInt: JSONWritable {}
extension UInt64: JSONWritable {}
extension UInt32: JSONWritable {}
extension UInt16: JSONWritable {}
extension UInt8: JSONWritable {}
extension Int128: JSONWritable {}
extension UInt128: JSONWritable {}

// MARK: - Numbers with fractions

extension Double: JSONWritable {
    /// The shortest digits that read back as the same number; a whole number without a point; `null` for infinities and what isn't a number, which JSON doesn't have.
    @export(implementation) @inline(always)
    public func write(to writer: inout JSONTextWriter) {
        writer.reserve(48)
        // Unsafe: stores without checks. Safe: there's room for all it ever stores.
        unsafe writer.place = JSONDigits.store(self, at: writer.place)
    }
}

extension Float: JSONWritable {
    /// As a `Double` is, with the digits that a `Float` needs.
    @export(implementation)
    public func write(to writer: inout JSONTextWriter) {
        guard isFinite else { return writer.writeNull() }
        if let whole = Int64(exactly: self) { return writer.write(whole) }
        writer.writeDescription(description)
    }
}

extension JSONTextWriter {
    /// A number's own text.
    @usableFromInline @inline(never)
    mutating func writeDescription(_ text: String) {
        let count = text.utf8.count
        reserve(count)
        for byte in text.utf8 { store(byte) }
    }
}

extension JSONDigits {
    /// Stores a `Double` as `Double.description` spells it, except for whole numbers that `Int64` holds, which are written as those. Needs room for 48 bytes.
    ///
    /// What most numbers need is here, without a call that would have to come back: that costs saving the registers.
    @unsafe @usableFromInline @inline(never)
    static func store(_ value: Double, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let bits = value.bitPattern, fraction = bits & 0xF_FFFF_FFFF_FFFF, field = Int(bits &>> 52 & 0x7FF), significand = fraction | 1 &<< 52, exponent = field &- 1075
        // Powers of two, whose neighbours aren't at the same distance, and what has other rules: 0, subnormal numbers, those that aren't finite, and whole ones from 2^53 up to 2^63.
        guard fraction != 0, UInt(bitPattern: field &- 1) < 0x7FE, UInt(bitPattern: exponent) >= 11 else { return unsafe storeSeldom(value, at: place) }
        // Unsafe, all of the stores here and below. Safe: the caller has made room.
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        let place = unsafe place + Int(bits &>> 63)
        // The shortest digits by one multiplication. The number is scaled so that the distance to the next `Double` is from 1 to 10: it's then a whole number of 16 or 17 digits, and 64 bits of
        // what's after its point. If a multiple of ten is nearer than half that distance, that's the answer, and otherwise the nearest whole number is. What's left out of the product is less than
        // a unit of those bits, so that only numbers a few units from one of the limits need all of it. (The idea is in Verhoeff's reading of Schubfach, "żmij", 2025.)
        let power = (exponent &* 1_262_611) &>> 22, shift = UInt64(truncatingIfNeeded: exponent &+ ((0 &- power) &* 1_741_647) &>> 19 &+ 1)
        let index = 2 &* (0 &- power &- JSONNumber.tableExponents.lowerBound), high = JSONNumber.powersOfFive128[index], low = JSONNumber.powersOfFive128[index &+ 1]
        let number = significand &<< shift, product = high.multipliedFullWidth(by: number), carried = low.multipliedFullWidth(by: number).high
        let (rest, isOver) = product.low.addingReportingOverflow(carried)
        let whole = product.high &+ (isOver ? 1 : 0), ten = whole.multipliedFullWidth(by: 0xCCCC_CCCC_CCCC_CCCD).high &>> 3
        // Both with four bits before the point: how far it is from the multiple of ten below, and half the distance to the next `Double`.
        let distance = (whole &- ten &* 10) &<< 60 | rest &>> 4, half = high &>> (5 &- shift), next: UInt64 = 0xA000_0000_0000_0000
        // Too near to a limit, or to the middle between two whole numbers? (Each within 8 units.)
        guard distance &- half &+ 8 > 16, distance &+ half &- next &+ 8 > 16, rest &- (1 &<< 63) &+ 8 > 16 else { return unsafe storeExactly(significand, exponent, isLowerCloser: false, at: place) }
        // Computed, not branched to: which one it is can't be foreseen. (The barriers keep LLVM from making branches of it.)
        let isUp = UInt64(truncatingIfNeeded: optimizerBarrier(distance &+ half > next ? 1 : 0)), isTen = UInt64(truncatingIfNeeded: optimizerBarrier(distance < half ? 1 : 0)) | isUp
        // (The last digit is never ten: the multiple would have been nearer.)
        let last = whole &- ten &* 10 &+ rest &>> 63
        return unsafe store(ten &+ isUp, last & (isTen &- 1), power, at: place)
    }

    /// What isn't as other numbers are: 0, powers of two, subnormal numbers, those that aren't finite, and large whole ones.
    @unsafe @inline(never)
    private static func storeSeldom(_ value: Double, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        guard value.isFinite else {
            unsafe place.storeBytes(of: UInt32(0x6C6C_756E).littleEndian, as: UInt32.self)
            return unsafe place + 4
        }
        // (0 as well, and -0, which is written as 0.)
        if let whole = Int64(exactly: value) {
            unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
            return unsafe store(whole.magnitude, at: place + (whole < 0 ? 1 : 0))
        }
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        let field = Int(value.bitPattern &>> 52 & 0x7FF), fraction = value.bitPattern & 0xF_FFFF_FFFF_FFFF
        return unsafe storeExactly(
            field == 0 ? fraction : fraction | 1 &<< 52, max(field, 1) &- 1075, isLowerCloser: fraction == 0 && field > 1, at: place + (value < 0 ? 1 : 0)
        )
    }

    /// The shortest decimal number between the two halfway to the next `Double`s, or the nearest to it of those.
    ///
    /// Giulietti's Schubfach ("The Schubfach way to render doubles", 2020): the interval and the number itself scaled by one power of ten, so that the answer is one of four integers.
    @unsafe @inline(never)
    private static func storeExactly(_ significand: UInt64, _ exponent: Int, isLowerCloser: Bool, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let isOdd = significand & 1, center = significand &<< 2, lower = center &- (isLowerCloser ? 1 : 2), upper = center &+ 2
        // floor(log10(2^exponent)), or of three quarters of it.
        let power = (exponent &* 1_262_611 &- (isLowerCloser ? 524_031 : 0)) &>> 22
        // floor(log2(10^-power)), and the shift that leaves two bits below the point.
        let shift = UInt64(truncatingIfNeeded: exponent &+ ((0 &- power) &* 1_741_647) &>> 19 &+ 1)
        let index = 2 &* (0 &- power &- JSONNumber.tableExponents.lowerBound)
        var high = JSONNumber.powersOfFive128[index], low = JSONNumber.powersOfFive128[index &+ 1]
        // It has to be the next greater one where the power isn't exact. (The table has those from -27 to -1, and exact ones from 0 to 55.)
        if power > 27 || power < -55 {
            low &+= 1
            if low == 0 { high &+= 1 }
        }
        func scaled(_ number: UInt64) -> UInt64 {
            let number = number &<< shift, carried = low.multipliedFullWidth(by: number).high, product = high.multipliedFullWidth(by: number)
            let (rest, isOver) = product.low.addingReportingOverflow(carried)
            return product.high &+ (isOver ? 1 : 0) | (rest > 1 ? 1 : 0)
        }
        let number = scaled(center), first = scaled(lower) &+ isOdd, last = scaled(upper) &- isOdd, quarter = number &>> 2, ten = quarter / 10
        var digits = quarter, digitsPower = power
        // One digit less, if one of the two is in the interval.
        let isBelow = first <= 40 &* ten, isAbove = 40 &* ten &+ 40 <= last, isDown = first <= 4 &* quarter, isUp = 4 &* quarter &+ 4 <= last
        if quarter >= 10, isBelow != isAbove {
            digits = ten &+ (isAbove ? 1 : 0)
            digitsPower &+= 1
        } else if isDown != isUp {
            digits &+= isUp ? 1 : 0
        } else {
            let middle = 4 &* quarter &+ 2
            digits &+= number > middle || number == middle && quarter & 1 != 0 ? 1 : 0
        }
        // At least 16 digits.
        while digits < 1_000_000_000_000_000 {
            digits &*= 10
            digitsPower &-= 1
        }
        return unsafe store(digits / 10, digits % 10, digitsPower, at: place)
    }

    /// Stores (16 or 15 digits and one) × 10^power, with a point between or before the digits, or an exponent if it's below 10^-4 or 10^16 and more.
    @unsafe @inline(__always)
    private static func store(_ digits: UInt64, _ last: UInt64, _ power: Int, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        // 16 digits, of which the first is 0 if there are 15: it's skipped.
        let skipped = digits < 1_000_000_000_000_000 ? 1 : 0, upper = digits / 100_000_000
        let lanes = sixteen(upper, digits &- upper &* 100_000_000), text = lanes | SIMD16(repeating: UInt8(ascii: "0")), end = UInt8(truncatingIfNeeded: last) | UInt8(ascii: "0")
        /// The first digit's power of ten, and how many digits count: those before the zeros at the end.
        // (Computed, not branched to, as whether there's a last digit can't be foreseen: `max` of that and the others would become a branch without the barrier.)
        let magnitude = power &+ 16 &- skipped, count = max(optimizerBarrier(last != 0 ? 17 : 0), (lanes .!= SIMD16(repeating: 0)).lanesToLast) &- skipped
        // Unsafe, all of the stores. Safe: the caller has made room for more than they are.
        if likely(UInt(bitPattern: magnitude) < 16) {
            // The digits before the point, one that's the point's place, and those after it. The 16th and the last don't fit in 16 bytes, or are stored again.
            let places = bitCast(SIMD2<UInt64>(0x0706_0504_0302_0100, 0x0F0E_0D0C_0B0A_0908), to: SIMD16<UInt8>.self)
            // (Not the point too by a mask: LLVM takes a selection of `.` or a digit apart into 16.)
            let isAfter = bitCast((places .> SIMD16(repeating: UInt8(truncatingIfNeeded: magnitude)))._storage, to: SIMD16<UInt8>.self)
            let order = places &+ isAfter &+ SIMD16(repeating: UInt8(truncatingIfNeeded: skipped))
            unsafe place.storeBytes(of: ByteLanes(order).lookup(in: text), as: SIMD16<UInt8>.self)
            unsafe (place + 16 - skipped).storeBytes(of: text[15], as: UInt8.self)
            unsafe (place + 17 - skipped).storeBytes(of: end, as: UInt8.self)
            unsafe (place + 1 + magnitude).storeBytes(of: UInt8(ascii: "."), as: UInt8.self)
            // A whole number ends before the point. (Those of 2^53 and more, which have digits that aren't the shortest, don't come here.)
            return unsafe place + (count > magnitude &+ 1 ? count &+ 1 : magnitude &+ 1)
        }
        if magnitude < 0, magnitude >= -4 {
            // `0.000` and the digits, with a skipped one in the last zero's or the point's place.
            let start = unsafe place + (1 &- magnitude &- skipped)
            unsafe place.storeBytes(of: UInt64(0x3030_3030_3030_3030), as: UInt64.self)
            unsafe start.storeBytes(of: text, as: SIMD16<UInt8>.self)
            unsafe (start + 16).storeBytes(of: end, as: UInt8.self)
            unsafe (place + 1).storeBytes(of: UInt8(ascii: "."), as: UInt8.self)
            return unsafe start + (skipped &+ count)
        }
        // The digits from the second place on, of which the first belongs before the point.
        unsafe (place + 1 - skipped).storeBytes(of: text, as: SIMD16<UInt8>.self)
        unsafe (place + 17 - skipped).storeBytes(of: end, as: UInt8.self)
        unsafe place.storeBytes(of: text[skipped], as: UInt8.self)
        unsafe (place + 1).storeBytes(of: UInt8(ascii: "."), as: UInt8.self)
        let place = unsafe place + (count > 1 ? count &+ 1 : 1)
        // `e`, a sign, and two digits or three.
        let size = UInt64(magnitude.magnitude), exponent = eight(size) | 0x3030_3030_3030_3030, zeros = size >= 100 ? 5 : 6
        unsafe place.storeBytes(of: UInt8(ascii: "e"), as: UInt8.self)
        unsafe (place + 1).storeBytes(of: magnitude < 0 ? UInt8(ascii: "-") : UInt8(ascii: "+"), as: UInt8.self)
        unsafe (place + 2).storeBytes(of: (exponent &>> UInt64(8 &* zeros)).littleEndian, as: UInt64.self)
        return unsafe place + (10 &- zeros)
    }

    /// The digits of two numbers below 10^8, as `eight(_:)` has one's.
    @inline(__always)
    private static func sixteen(_ first: UInt64, _ last: UInt64) -> SIMD16<UInt8> {
        // Four numbers of four digits, eight of two, and sixteen digits: each a division by multiplication in all lanes at once.
        let firstFour = (first &* 109_951_163) &>> 40, lastFour = (last &* 109_951_163) &>> 40
        let fours = bitCast(SIMD2(firstFour | (first &- firstFour &* 10000) &<< 32, lastFour | (last &- lastFour &* 10000) &<< 32), to: SIMD4<UInt32>.self)
        let hundreds = (fours &* SIMD4(repeating: 5243)) &>> SIMD4(repeating: 19)
        let twos = bitCast((fours &<< SIMD4(repeating: 16)) &- hundreds &* SIMD4(repeating: 100 &<< 16 &- 1), to: SIMD8<UInt16>.self)
        let tens = (twos &* SIMD8(repeating: 103)) &>> SIMD8(repeating: 10)
        return bitCast((twos &<< SIMD8(repeating: 8)) &- tens &* SIMD8(repeating: 10 &<< 8 &- 1), to: SIMD16<UInt8>.self)
    }
}
