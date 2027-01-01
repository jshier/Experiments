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
    @export(implementation) @inline(always)
    public func write(to writer: inout JSONTextWriter) {
        writer.reserve(48)
        // Unsafe and safe as a `Double`'s.
        unsafe writer.place = storeFloat(bitPattern, at: writer.place)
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
    /// - Parameter bits: The number's `bitPattern`. (A number that comes from memory is loaded as that, and doesn't go through another register first.)
    @unsafe @inlinable @inline(always)
    static func store(_ value: Double, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer { unsafe storeDouble(value.bitPattern, at: place) }

    /// ``storeDouble(_:at:)`` in place.
    @unsafe @inline(__always)
    static func store(bits: UInt64, at place: UnsafeMutableRawPointer, _ constants: Constants) -> UnsafeMutableRawPointer {
        let fraction = bits & 0xF_FFFF_FFFF_FFFF, field = Int(bits &>> 52 & 0x7FF), exponent = field &- 1075
        // Powers of two, whose neighbours aren't at the same distance, and what has other rules: 0, subnormal numbers, those that aren't finite, and whole ones from 2^53 up to 2^63.
        guard fraction != 0, UInt(bitPattern: field &- 1) < 0x7FE, UInt(bitPattern: exponent) >= 11 else { return unsafe storeSeldom(Double(bitPattern: bits), at: place) }
        // Unsafe, all of the stores here and below. Safe: the caller has made room.
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        let place = unsafe place + Int(bits &>> 63), significand = fraction | 1 &<< 52, power = (exponent &* 1_262_611) &>> 22, shortest = shortest(significand, power, field)
        guard shortest.isClear else { return unsafe storeExactly(significand, exponent, isLowerCloser: false, at: place) }
        return unsafe store(shortest.whole, shortest.last, power, at: place, constants)
    }

    /// ``storeFloat(_:at:)`` in place.
    @unsafe @inline(__always)
    static func store(bits: UInt32, at place: UnsafeMutableRawPointer, _ constants: Constants) -> UnsafeMutableRawPointer {
        let fraction = UInt64(bits & 0x7F_FFFF), field = Int(bits &>> 23 & 0xFF), exponent = field &- 150
        // As above: whole numbers from 2^24 up to 2^63.
        guard fraction != 0, UInt(bitPattern: field &- 1) < 0xFE, UInt(bitPattern: exponent) >= 40 else { return unsafe storeSeldom(Float(bitPattern: bits), at: place) }
        // Unsafe and safe as above.
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        let place = unsafe place + Int(bits &>> 31), significand = fraction | 1 &<< 23, power = (exponent &* 1_262_611) &>> 22
        let shortest = shortest(significand, power, exponent &+ 1075)
        guard shortest.isClear else { return unsafe storeExactly(significand, exponent, isLowerCloser: false, at: place) }
        // From 6 to 8 digits and a last one: 7 or 8 with it or without, and zeros up to 15 or 16.
        let isShort = shortest.whole < 1_000_000, all = shortest.whole &* 10 &+ shortest.last
        return unsafe store(all &* (isShort ? 100_000_000 : 10_000_000), 0, power &- (isShort ? 9 : 8), at: place, constants)
    }

    /// The shortest digits by one multiplication. The number, a `Double` or `Float`, is scaled so that the distance to the next one is from 0.1 to 1. If a whole number is nearer than half that
    /// distance, that's the answer, and otherwise the nearest one with a digit more is. (The idea is in Verhoeff's reading of Schubfach, "żmij", 2025.)
    ///
    /// How long one number takes counts as much as how many instructions it is: each step waits for the one before, so a core has at most two or three numbers in hand.
    ///
    /// - Parameters:
    ///   - power: floor(log10(2^exponent)), with the exponent of the significand's last bit.
    ///   - field: That exponent as a `Double` has it stored.
    /// - Returns: The number as `whole` and a digit after the point, × 10^(`power` + 1). Of a `Double`'s 53 bits `whole` has 15 or 16 digits. If it isn't clear which digits they are, all of the product
    ///   has to be looked at.
    @inline(__always)
    private static func shortest(_ significand: UInt64, _ power: Int, _ field: Int) -> (whole: UInt64, last: UInt64, isClear: Bool) {
        // Unsafe: indices without checks. Safe: both have an entry for each exponent a `Double` can have.
        let shift = unsafe UInt64(shifts[unchecked: field]), (high, low) = unsafe JSONNumber.powerOfFive(~power), number = significand &<< shift
        let product = high.multipliedFullWidth(by: number), carried = low.multipliedFullWidth(by: number).high
        let (rest, isOver) = product.low.addingReportingOverflow(carried), upper = product.high &+ (isOver ? 1 : 0)
        // 64 bits of what's after the point, and half the distance to the next number. What's left out of both is less than a unit of those bits.
        let after = upper &<< 58 | rest &>> 6, half = high &>> (7 ^ shift), (next, tenth) = after.multipliedFullWidth(by: 10)
        // Not if it's too near to a limit, or to the middle between two digits. (Three conditions for one branch.)
        let isClear = (after &- half &+ 2 > 4 ? 1 : 0) & (after &+ half &+ 2 > 4 ? 1 : 0) & (tenth &- (1 &<< 63) &+ 16 > 32 ? 1 : 0)
        // Computed, not branched to: which one it is can't be foreseen. (The barriers keep LLVM from making branches of it.)
        let isUp = UInt64(truncatingIfNeeded: optimizerBarrier(after.addingReportingOverflow(half).overflow ? 1 : 0))
        let isWhole = UInt64(truncatingIfNeeded: optimizerBarrier(after < half ? 1 : 0)) | isUp
        // (The digit is never ten: the whole number would have been nearer.)
        return (upper &>> 6 &+ isUp, (next &+ tenth &>> 63) & (isWhole &- 1), isClear != 0)
    }

    /// What isn't as other numbers are: 0, powers of two, subnormal numbers, those that aren't finite, and large whole ones.
    @unsafe @inline(never)
    private static func storeSeldom(_ value: Double, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let field = Int(value.bitPattern &>> 52 & 0x7FF), fraction = value.bitPattern & 0xF_FFFF_FFFF_FFFF
        if let end = unsafe storeWhole(value.isFinite, Int64(exactly: value), at: place) { return unsafe end }
        return unsafe storeExactly(
            field == 0 ? fraction : fraction | 1 &<< 52, max(field, 1) &- 1075, isLowerCloser: fraction == 0 && field > 1, at: place + (value < 0 ? 1 : 0)
        )
    }

    @unsafe @inline(never)
    private static func storeSeldom(_ value: Float, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let field = Int(value.bitPattern &>> 23 & 0xFF), fraction = UInt64(value.bitPattern & 0x7F_FFFF)
        if let end = unsafe storeWhole(value.isFinite, Int64(exactly: value), at: place) { return unsafe end }
        return unsafe storeExactly(
            field == 0 ? fraction : fraction | 1 &<< 23, max(field, 1) &- 150, isLowerCloser: fraction == 0 && field > 1, at: place + (value < 0 ? 1 : 0)
        )
    }

    /// Stores `null` for what isn't finite, and a whole number.
    ///
    /// - Returns: The place after it; `nil` if it's neither, with a minus in its place for a number that has one.
    @unsafe @inline(__always)
    private static func storeWhole(_ isFinite: Bool, _ whole: Int64?, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
        // Unsafe, all of the stores. Safe: the caller has made room.
        guard isFinite else {
            unsafe place.storeBytes(of: UInt32(0x6C6C_756E).littleEndian, as: UInt32.self)
            return unsafe place + 4
        }
        unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
        // (0 as well, and -0, which is written as 0.)
        guard let whole else { return nil }
        return unsafe store(whole.magnitude, at: place + (whole < 0 ? 1 : 0))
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
        // Unsafe and safe: every `Double`'s exponent has its power in the table.
        var (high, low) = unsafe JSONNumber.powerOfFive(0 &- power)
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
        return unsafe store(digits / 10, digits % 10, digitsPower, at: place, Constants())
    }

    /// Stores (16 or 15 digits and one) × 10^power, with a point between or before the digits, or an exponent if it's below 10^-4 or 10^16 and more.
    @unsafe @inline(__always)
    private static func store(_ digits: UInt64, _ last: UInt64, _ power: Int, at place: UnsafeMutableRawPointer, _ constants: Constants) -> UnsafeMutableRawPointer {
        // 16 digits, of which the first is 0 if there are 15: it's skipped.
        let skipped = digits < constants.tenTo15 ? 1 : 0, lanes = sixteenReversed(digits, constants)
        // Which is the last digit that isn't 0: 0 for the one after these 16, and below 0 for these. (Lane 0 has the last of the 16. Four bits for each in one word.)
        let isDigit = bitCast((lanes .!= SIMD16(repeating: 0))._storage, to: SIMD8<UInt16>.self) &>> SIMD8(repeating: 4)
        let nibbles = bitCast(SIMD8<UInt8>(truncatingIfNeeded: isDigit), to: UInt64.self)
        let lastUsed = unpredictableSelect(last != 0, 0, ~(nibbles.trailingZeroBitCount &>> 2))
        // The first digit's power of ten is `power + 16 - skipped`.
        let text = lanes | SIMD16(repeating: UInt8(ascii: "0")), row = power &+ 20 &- skipped
        if likely(UInt(bitPattern: row) < 20) { return unsafe store(text, last, lastUsed, layout: constants.layout(row, skipped), power, at: place) }
        // With an exponent everything is where it would be if the first digit's power were 0.
        let end = unsafe store(text, last, lastUsed, layout: constants.layout(4, skipped), skipped &- 16, at: place)
        // `e`, a sign, and two digits or three.
        let magnitude = row &- 4, size = UInt64(magnitude.magnitude), hundreds = (size &* 41) &>> 12, rest = size &- hundreds &* 100, tens = (rest &* 103) &>> 10
        let three = hundreds | tens &<< 8 | (rest &- tens &* 10) &<< 16 | 0x303030, isShorter: UInt64 = size < 100 ? 1 : 0
        let sign = magnitude < 0 ? UInt64(UInt8(ascii: "-")) : UInt64(UInt8(ascii: "+"))
        // Unsafe: a store without a check. Safe: the caller has made room.
        unsafe end.storeBytes(of: (UInt64(UInt8(ascii: "e")) | sign &<< 8 | (three &>> (isShorter &* 8)) &<< 16).littleEndian, as: UInt64.self)
        return unsafe end + (5 &- Int(truncatingIfNeeded: isShorter))
    }

    /// Stores 16 digits, a last one, and the point where a layout has them.
    ///
    /// - Parameters:
    ///   - lastUsed: The last digit that isn't 0, as the other `store` counts them.
    ///   - whole: The last digit before the point, counted so.
    /// - Returns: The place after the last digit that isn't 0, or after the last one before the point.
    @unsafe @inline(__always)
    private static func store(
        _ text: SIMD16<UInt8>, _ last: UInt64, _ lastUsed: Int, layout: (order: SIMD16<UInt8>, digits: Int, point: Int, end: Int), _ whole: Int, at place: UnsafeMutableRawPointer
    ) -> UnsafeMutableRawPointer {
        // Unsafe, all of the stores. Safe: the caller has made room for more than they are.
        let point = unsafe place + layout.point, end = unsafe place + layout.end
        // (Below 1, the zeros before the digits.)
        unsafe place.storeBytes(of: UInt64(0x3030_3030_3030_3030), as: UInt64.self)
        unsafe (place + layout.digits).storeBytes(of: ByteLanes(layout.order).lookup(in: text), as: SIMD16<UInt8>.self)
        // The 16th digit and the last, which don't fit in 16 bytes, or are stored again.
        unsafe (end - 2).storeBytes(of: text[0], as: UInt8.self)
        unsafe (end - 1).storeBytes(of: UInt8(truncatingIfNeeded: last) | UInt8(ascii: "0"), as: UInt8.self)
        unsafe point.storeBytes(of: UInt8(ascii: "."), as: UInt8.self)
        // A whole number ends before the point. (Those of 2^53 and more, which have digits that aren't the shortest, don't come here.)
        return unsafe lastUsed > whole ? end + lastUsed : point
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

    /// The 16 digits of a number below 10^16, the last one in lane 0.
    @inline(__always)
    private static func sixteenReversed(_ value: UInt64, _ constants: Constants) -> SIMD16<UInt8> {
        // Two numbers of eight digits, four of four, eight of two, and sixteen digits: each a division by multiplication in all lanes at once, with the quotients put above the remainders.
        let upper = value.multipliedFullWidth(by: constants.byTenTo8).high &>> 26, lower = value &- upper &* constants.tenTo8
        let eights = bitCast(optimizerBarrier(SIMD2(repeating: lower | upper &<< 32)), to: SIMD4<UInt32>.self)
        let fours = eights &+ (ByteLanes.doubledProductsHigh(eights, constants.byTenTo4) &>> SIMD4(repeating: 9)) &* constants.aboveTenTo4
        // (The barrier keeps LLVM from adding the narrow numbers to the product instead, which takes longer.)
        let wide = bitCast(optimizerBarrier(bitCast(SIMD4<UInt32>(truncatingIfNeeded: bitCast(fours, to: SIMD8<UInt16>.self).lowHalf), to: SIMD2<UInt64>.self)), to: SIMD4<UInt32>.self)
        let twos = bitCast(wide &+ ByteLanes.doubledProductsHigh(wide, constants.by100) &* constants.above100, to: SIMD8<UInt16>.self)
        return bitCast(twos &+ ByteLanes.doubledProductsHigh(twos, constants.by10) &* constants.above10, to: SIMD16<UInt8>.self)
    }

    /// The numbers that writing a `Double` needs, loaded from ``constants``: as immediate values in the code they take more instructions than the arithmetic does.
    struct Constants {
        /// 0, which LLVM doesn't know: it would put the values back into the code.
        private let base = optimizerBarrier(0)

        @inline(__always)
        init() {}

        @inline(__always)
        private subscript(_ index: Int) -> UInt128 {
            // Unsafe: an index without a check. Safe: they're the ones below, all in the table.
            unsafe JSONDigits.constants[unchecked: base &+ index]
        }

        var byTenTo4: SIMD4<UInt32> { @inline(__always) get { bitCast(self[0], to: SIMD4<UInt32>.self) } }
        var aboveTenTo4: SIMD4<UInt32> { @inline(__always) get { bitCast(self[1], to: SIMD4<UInt32>.self) } }
        var by100: SIMD4<UInt32> { @inline(__always) get { bitCast(self[2], to: SIMD4<UInt32>.self) } }
        var above100: SIMD4<UInt32> { @inline(__always) get { bitCast(self[3], to: SIMD4<UInt32>.self) } }
        var by10: SIMD8<UInt16> { @inline(__always) get { bitCast(self[4], to: SIMD8<UInt16>.self) } }
        var above10: SIMD8<UInt16> { @inline(__always) get { bitCast(self[5], to: SIMD8<UInt16>.self) } }
        var byTenTo8: UInt64 { @inline(__always) get { UInt64(truncatingIfNeeded: self[6]) } }
        var tenTo8: UInt64 { @inline(__always) get { UInt64(truncatingIfNeeded: self[6] &>> 64) } }
        var tenTo15: UInt64 { @inline(__always) get { UInt64(truncatingIfNeeded: self[7]) } }

        /// Where the characters go of a number whose first digit has the power of ten `row - 4`, from -4 to 15, and whose 16 digits have none or one to skip: which digit to which of 16 bytes,
        /// and where those are, the point, and the end of all 17.
        @inline(__always)
        func layout(_ row: Int, _ skipped: Int) -> (order: SIMD16<UInt8>, digits: Int, point: Int, end: Int) {
            let index = 8 &+ 4 &* row &+ 2 &* skipped, places = self[index &+ 1]
            return (bitCast(self[index], to: SIMD16<UInt8>.self), Int(truncatingIfNeeded: places & 0xFF), Int(truncatingIfNeeded: places &>> 8 & 0xFF), Int(truncatingIfNeeded: places &>> 16 & 0xFF))
        }
    }

    private static let constants: InlineArray<88, UInt128> = [
        // A division by 10,000, and what puts the quotient above the remainder; the same by 100 and by 10.
        0x068DB8BB068DB8BB_068DB8BB068DB8BB, 0x0000D8F00000D8F0_0000D8F00000D8F0, 0x0147B0000147B000_0147B0000147B000, 0x0000FF9C0000FF9C_0000FF9C0000FF9C,
        0x0CE00CE00CE00CE0_0CE00CE00CE00CE0, 0x00F600F600F600F6_00F600F600F600F6,
        // By 10^8 (to be shifted by 26), 10^8, and 10^15.
        0x0000000005F5E100_ABCC77118461CEFD, 0x0000000000000000_00038D7EA4C68000,
        // From 10^-4 to 10^15, without a digit to skip and with one: the lanes of the digits for 16 characters (none for the point), and, a byte each, the places that `Constants.layout(_:_:)` gives.
        0x0001020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000160105, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000150105,
        0x0001020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000150104, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000140104,
        0x0001020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000140103, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000130103,
        0x0001020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000130102, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000120102,
        0x0102030405060708_090A0B0C0D0EFF0F, 0x0000000000000000_0000000000120100, 0x0001020304050607_08090A0B0C0DFF0E, 0x0000000000000000_0000000000110100,
        0x0102030405060708_090A0B0C0DFF0E0F, 0x0000000000000000_0000000000120200, 0x0001020304050607_08090A0B0CFF0D0E, 0x0000000000000000_0000000000110200,
        0x0102030405060708_090A0B0CFF0D0E0F, 0x0000000000000000_0000000000120300, 0x0001020304050607_08090A0BFF0C0D0E, 0x0000000000000000_0000000000110300,
        0x0102030405060708_090A0BFF0C0D0E0F, 0x0000000000000000_0000000000120400, 0x0001020304050607_08090AFF0B0C0D0E, 0x0000000000000000_0000000000110400,
        0x0102030405060708_090AFF0B0C0D0E0F, 0x0000000000000000_0000000000120500, 0x0001020304050607_0809FF0A0B0C0D0E, 0x0000000000000000_0000000000110500,
        0x0102030405060708_09FF0A0B0C0D0E0F, 0x0000000000000000_0000000000120600, 0x0001020304050607_08FF090A0B0C0D0E, 0x0000000000000000_0000000000110600,
        0x0102030405060708_FF090A0B0C0D0E0F, 0x0000000000000000_0000000000120700, 0x0001020304050607_FF08090A0B0C0D0E, 0x0000000000000000_0000000000110700,
        0x01020304050607FF_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120800, 0x00010203040506FF_0708090A0B0C0D0E, 0x0000000000000000_0000000000110800,
        0x010203040506FF07_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120900, 0x000102030405FF06_0708090A0B0C0D0E, 0x0000000000000000_0000000000110900,
        0x0102030405FF0607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120A00, 0x0001020304FF0506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110A00,
        0x01020304FF050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120B00, 0x00010203FF040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110B00,
        0x010203FF04050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120C00, 0x000102FF03040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110C00,
        0x0102FF0304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120D00, 0x0001FF0203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110D00,
        0x01FF020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120E00, 0x00FF010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110E00,
        0xFF01020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000120F00, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000110F00,
        0x0001020304050607_08090A0B0C0D0E0F, 0x0000000000000000_0000000000121000, 0xFF00010203040506_0708090A0B0C0D0E, 0x0000000000000000_0000000000101000,
    ]
}

/// Stores the `Double` with these bits as `JSONDigits.store(_:at:)` says. Needs room for 48 bytes.
///
/// What most numbers need is in it, without a call that would have to come back: that costs saving the registers. (Not a method: with a type that isn't used as a parameter, the compiler
/// puts a second function behind it, and a jump.)
@unsafe @usableFromInline @inline(never)
func storeDouble(_ bits: UInt64, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer { unsafe JSONDigits.store(bits: bits, at: place, JSONDigits.Constants()) }

/// Stores the `Float` with these bits as `storeDouble(_:at:)` does a `Double`, with the digits that a `Float` needs.
@unsafe @usableFromInline @inline(never)
func storeFloat(_ bits: UInt32, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer { unsafe JSONDigits.store(bits: bits, at: place, JSONDigits.Constants()) }
