public import Bytes

/// Numbers from their digits, always the `Double` nearest to what's written.
@usableFromInline enum JSONNumber {
    /// 10 to the power of an index.
    static let powers: InlineArray<20, UInt64> = [
        1, 10, 100, 1000, 10000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000, 10_000_000_000, 100_000_000_000, 1_000_000_000_000,
        10_000_000_000_000, 100_000_000_000_000, 1_000_000_000_000_000, 10_000_000_000_000_000, 100_000_000_000_000_000, 1_000_000_000_000_000_000,
        10_000_000_000_000_000_000,
    ]

    /// The leading 128 bits of five to the power of an exponent, as ``powersOfFive128`` has them, which has to have this one.
    @unsafe @inline(__always)
    static func powerOfFive(_ exponent: Int) -> (high: UInt64, low: UInt64) {
        // Unsafe: an index without a check. Safe: the caller's exponent is one of the table's.
        let power = unsafe powersOfFive128[unchecked: exponent &- tableExponents.lowerBound]
        return (UInt64(truncatingIfNeeded: power &>> 64), UInt64(truncatingIfNeeded: power))
    }

    /// The powers of ten a `Double` holds exactly.
    private static let exactPowers: InlineArray<23, Double> = [
        1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    /// The powers of five 64 bits hold.
    private static let powersOfFive: InlineArray<28, UInt64> = [
        1, 5, 25, 125, 625, 3125, 15625, 78125, 390_625, 1_953_125, 9_765_625, 48_828_125, 244_140_625, 1_220_703_125, 6_103_515_625, 30_517_578_125,
        152_587_890_625, 762_939_453_125, 3_814_697_265_625, 19_073_486_328_125, 95_367_431_640_625, 476_837_158_203_125, 2_384_185_791_015_625,
        11_920_928_955_078_125, 59_604_644_775_390_625, 298_023_223_876_953_125, 1_490_116_119_384_765_625, 7_450_580_596_923_828_125,
    ]

    /// `digits` × 10^`exponent`, correctly rounded, for any exponent.
    @inline(__always)
    static func double(_ digits: UInt64, exponent: Int) -> Double {
        // Both exact as `Double`s, so one operation rounds once (Clinger, "How to Read Floating Point Numbers Accurately", 1990).
        if digits <= 1 << 53, exponent.magnitude <= 22 {
            let power = exactPowers[Int(exponent.magnitude)]
            return exponent < 0 ? Double(digits) / power : Double(digits) * power
        }
        return scaledApart(digits, exponent: exponent)
    }

    /// The same as a call, for where numbers are read in place.
    @usableFromInline @inline(never)
    static func magnitude(of digits: UInt64, exponent: Int) -> Double { double(digits, exponent: exponent) }

    @inline(never)
    private static func scaledApart(_ digits: UInt64, exponent: Int) -> Double { scaled(digits, exponent: exponent) }

    /// The same for all digits and exponents: by the leading 128 bits of the power of five, of which the product with 64 bits is always near enough to tell (Lemire, "Number
    /// Parsing at a Gigabyte per Second", 2021; that it needs no fallback, Mushtak and Lemire, 2023).
    @inline(__always)
    static func scaled(_ digits: UInt64, exponent: Int) -> Double {
        // Halves of 10^-324 and less are nearer to 0 than to the least `Double` (2^-1074, 4.94e-324), and nothing from 10^309 on is finite.
        guard digits != 0, exponent >= tableExponents.lowerBound else { return 0 }
        guard exponent <= 308 else { return .infinity }
        let shift = digits.leadingZeroBitCount, number = digits &<< UInt64(shift)
        // Unsafe and safe: the exponent was looked at.
        let power = unsafe powerOfFive(exponent)
        var (high, low) = number.multipliedFullWidth(by: power.high)
        if high & 0x1FF == 0x1FF {
            // The bits past those that are kept are all ones: what's left out could carry into them.
            let (sum, isOver) = low.addingReportingOverflow(number.multipliedFullWidth(by: power.low).high)
            low = sum
            if isOver { high &+= 1 }
        }
        // 54 bits, one more than a `Double` has. 217706 / 2^16 is log2(10), near enough for all of the exponents.
        let upper = Int(high &>> 63)
        var significand = high &>> UInt64(upper &+ 9), binaryExponent = (217_706 &* exponent) &>> 16 &+ 1086 &+ upper &- shift
        if binaryExponent <= 0 {
            // Below 2^-1022: fewer bits, without the first one that others leave out. (No ties: they'd need more digits than 64 bits have.)
            guard binaryExponent > -63 else { return 0 }
            significand &>>= UInt64(1 &- binaryExponent)
            significand = (significand &+ significand & 1) &>> 1
            // (Rounded up to 2^-1022, the bit is the exponent's 1.)
            return Double(bitPattern: significand)
        }
        // A tie, which only powers of five in 64 bits can make, goes to the even one.
        if low <= 1, exponent >= -4, exponent <= 23, significand & 3 == 1, significand &<< UInt64(upper &+ 9) == high { significand &-= 1 }
        significand = (significand &+ significand & 1) &>> 1
        // The first bit adds 1 to the exponent's field, and rounding up to a power of 2, infinity too, one more.
        let bits = UInt64(binaryExponent &- 1) &<< 52 &+ significand
        return bits >= Double.infinity.bitPattern ? .infinity : Double(bitPattern: bits)
    }

    /// How many zeros there are from `offset` on, before `end`.
    @inline(never)
    static func zeroCount(in text: RawSpan, from offset: Int, to end: Int) -> Int {
        var index = offset
        while index < end, text.byte(at: index) == UInt8(ascii: "0") { index &+= 1 }
        return index &- offset
    }

    // MARK: In a text

    /// The number from `start` to `end`, whose grammar has been checked.
    @inline(__always)
    static func value(in text: RawSpan, from start: Int, to end: Int) -> JSONValue {
        guard let number = Parts(in: text, from: start, to: end) else { return any(in: text, from: start, to: end) }
        if number.isInteger { return .integer(number.integer) }
        return .double(number.double)
    }

    /// The same if it's an integer of up to 18 digits, away from the text's ends; `nil` for any other.
    @usableFromInline
    static func shortInteger(in text: RawSpan, from start: Int, to end: Int) -> Int64? {
        guard let number = Parts(in: text, from: start, to: end), number.isInteger else { return nil }
        return number.integer
    }

    /// The same as a `Double`.
    @usableFromInline
    static func double(in text: RawSpan, from start: Int, to end: Int) -> Double {
        guard let number = Parts(in: text, from: start, to: end) else {
            return switch any(in: text, from: start, to: end) {
            case let .double(value): value
            // (`-0` is a double of its own.)
            case let .integer(value): value == 0 && text.byte(at: start) == UInt8(ascii: "-") ? -0.0 : Double(value)
            default: 0
            }
        }
        guard number.isInteger else { return number.double }
        return number.isNegative ? -Double(number.digits) : Double(number.digits)
    }

    /// The nearest `Float`, which the nearest `Double`'s isn't always: that can be halfway between two floats where the number itself isn't.
    @usableFromInline
    static func float(in text: RawSpan, from start: Int, to end: Int) -> Float {
        let double = double(in: text, from: start, to: end), magnitude = double.magnitude, nearest = Float(double)
        var lower = Float(magnitude)
        if Double(lower) > magnitude { lower = lower.nextDown }
        guard magnitude != 0, magnitude.isFinite, Double(lower) + Double(lower.ulp) / 2 == magnitude else { return nearest }
        let number = text.extracting(start..<end), (significand, exponent) = binary(magnitude)
        let order = order(of: significantDigits(of: number).digits, in: number, to: significand, exponent: exponent)
        guard order != 0 else { return nearest }
        let float = order < 0 ? lower : lower.nextUp
        return double.sign == .minus ? -float : float
    }

    /// A finite magnitude as a whole number and a power of two.
    private static func binary(_ magnitude: Double) -> (significand: UInt64, exponent: Int) {
        let field = Int(magnitude.bitPattern &>> 52)
        return (magnitude.bitPattern & (1 << 52 - 1) | (field == 0 ? 0 : 1 << 52), max(field, 1) &- 1075)
    }

    /// A number as its digits, where the point was, and its sign: any without an exponent of up to 18 digits, or 19 with a fraction of up to 16 (or 19 after `0.`).
    ///
    /// The last 16 digits at once: the bytes before the end, and those one byte before them for the digits that have the point behind them. How many there are changes masks and
    /// no branches.
    private struct Parts {
        var digits: UInt64
        var fractionCount: Int
        var isNegative: Bool
        var isInteger: Bool

        var integer: Int64 {
            @inline(__always) get { isNegative ? 0 &- Int64(bitPattern: digits) : Int64(bitPattern: digits) }
        }

        var double: Double {
            @inline(__always) get {
                // (Not `double(_:exponent:)`: which of its two ways a number of 16 digits goes can't be foreseen, and that costs more than the longer one.)
                let value = scaled(digits, exponent: 0 &- fractionCount)
                return isNegative ? -value : value
            }
        }

        @inline(__always)
        init?(in text: RawSpan, from start: Int, to end: Int) {
            // Unsafe, here: unchecked loads. Safe: the 17 bytes before `end` and the 9 from `start` are within the text.
            guard start >= 16, start &+ 9 <= text.byteCount, end <= text.byteCount else { return nil }
            isNegative = unsafe text.unsafeLoad(fromUncheckedByteOffset: start, as: UInt8.self) == UInt8(ascii: "-")
            let first = start &+ (isNegative ? 1 : 0), count = end &- first
            // Where the point is: the first zero byte's high bit.
            let bytes = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: first, as: UInt64.self).littleEndian
            let points = bytes ^ 0x2E2E_2E2E_2E2E_2E2E, marks = (points &- 0x0101_0101_0101_0101) & ~points & 0x8080_8080_8080_8080
            let wholeCount = marks.trailingZeroBitCount &>> 3
            // (No point in the first eight: an integer, unless there's one later or an exponent, which aren't digits.)
            isInteger = wholeCount >= min(count, 8)
            if isInteger {
                fractionCount = 0
                guard count <= 18, let digits = text.asciiDigits(before: end, count: min(count, 16)) else { return nil }
                self.digits = digits
                if count > 16 {
                    // The one or two before the last 16.
                    let leading = (bytes ^ 0x3030) &<< UInt64(8 &* (18 &- count)) & 0xFFFF, first = leading & 0xFF, second = leading &>> 8
                    guard first <= 9, second <= 9 else { return nil }
                    self.digits = digits &+ (first &* 10 &+ second) &* 10_000_000_000_000_000
                }
                return
            }
            fractionCount = count &- wholeCount &- 1
            // Which are the digits before the last 16: the whole part's, or if it's 0 and they are after the point, those.
            let isLong = fractionCount > 16, leadCount = count &- 17 &- (isLong ? 1 : 0)
            guard wholeCount < 8, leadCount <= 3, !isLong || bytes & 0xFFFF == 0x2E30 else { return nil }
            let last = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: end &- 16, as: SIMD16<UInt8>.self)
            let before = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: end &- 17, as: SIMD16<UInt8>.self)
            // How far each lane is from the end.
            // (Not a vector's array literal, which is made lane by lane at run time.)
            let places = (0x0F_0E_0D_0C_0B_0A_09_08_07_06_05_04_03_02_01_00 as Byte16).vector
            // (Comparisons' lanes are all ones or zeros. Not `replacing(with:where:)`, which goes lane by lane: Swift 6.4.)
            let isFraction = ByteMatches(places .< SIMD16(repeating: UInt8(truncatingIfNeeded: fractionCount))).highBits
            let isDigit = ByteMatches(places .< SIMD16(repeating: UInt8(truncatingIfNeeded: count &- 1))).highBits
            let values = ((last & isFraction | before & ~isFraction) ^ SIMD16(repeating: 0x30)) & isDigit
            let lead = UInt64(truncatingIfNeeded: leadCount < 0 ? 0 : leadCount)
            let leading = ((bytes &>> (isLong ? 16 : 0)) ^ 0x3030_3030) &<< (32 &- 8 &* lead) & 0xFFFF_FFFF
            // An exponent, in either part.
            guard !ByteMatches(values .> SIMD16(repeating: 9)).any, (leading &+ 0x7676_7676) & 0x8080_8080 == 0 else { return nil }
            digits = Self.number(leading) &* 10_000_000_000_000_000 &+ Self.number(values)
        }

        /// Four digits, the first one lowest: 0 to 9999.
        @inline(__always)
        private static func number(_ digits: UInt64) -> UInt64 {
            let pairs = (digits &* 0xA01) &>> 8 & 0xFF00FF
            return (pairs &* 0x64_0001) &>> 16 & 0xFFFF
        }

        /// Sixteen digits: neighbours together, three times over. A lane's first is its low half, so a multiplication by `10 << 8 | 1` leaves ten times it and the second in the high
        /// half: what's above that is beyond the lane.
        @inline(__always)
        private static func number(_ digits: SIMD16<UInt8>) -> UInt64 {
            // Unsafe, all three: the same bits as other lanes. Safe: they're integers.
            let ones = unsafe unsafeBitCast(digits, to: SIMD8<UInt16>.self)
            let pairs = unsafe unsafeBitCast((ones &* SIMD8(repeating: 10 << 8 | 1)) &>> SIMD8(repeating: 8), to: SIMD4<UInt32>.self)
            let fours = unsafe unsafeBitCast((pairs &* SIMD4(repeating: 100 << 16 | 1)) &>> SIMD4(repeating: 16), to: SIMD2<UInt64>.self)
            let (first, second) = (fours[0], fours[1])
            let high = (first & 0xFFFF_FFFF) &* 10000 &+ first &>> 32, low = (second & 0xFFFF_FFFF) &* 10000 &+ second &>> 32
            return high &* 100_000_000 &+ low
        }
    }

    /// The same for any number: digits as they come.
    @inline(never)
    private static func any(in text: RawSpan, from start: Int, to end: Int) -> JSONValue {
        let number = text.extracting(start..<end), isNegative = number.byte(at: 0) == UInt8(ascii: "-")
        let first = isNegative ? 1 : 0, whole = number.asciiDigitRun(at: first)
        var digits = whole.value, digitCount = whole.end &- first, exponent = 0, index = whole.end, isInteger = true
        if index < number.byteCount, number.byte(at: index) == UInt8(ascii: ".") {
            let fraction = number.asciiDigitRun(at: index &+ 1), count = fraction.end &- index &- 1
            digitCount &+= count
            if digitCount <= 19 {
                digits = digits &* powers[count] &+ fraction.value
            } else if number.byte(at: first) == UInt8(ascii: "0") {
                // (Not `digits == 0`: 2^64 divides 10^64, so a value with that many zeros at its end has wrapped to 0.)
                // `0.00123…`: the zeros aren't significant, and don't count for the fraction's value either.
                (digits, digitCount) = (fraction.value, count &- zeroCount(in: number, from: index &+ 1, to: fraction.end))
            }
            (exponent, index, isInteger) = (0 &- count, fraction.end, false)
        }
        if index < number.byteCount {
            let sign = number.byte(at: index &+ 1), isBelow = sign == UInt8(ascii: "-")
            let power = number.asciiDigitRun(at: index &+ (isBelow || sign == UInt8(ascii: "+") ? 2 : 1))
            // (More digits than that are read one by one, whatever they are.)
            if number.byteCount &- index > 9 { digitCount = .max }
            exponent &+= isBelow ? 0 &- Int(truncatingIfNeeded: power.value) : Int(truncatingIfNeeded: power.value)
            isInteger = false
        }
        // 19 digits are below 2^64.
        guard digitCount <= 19, !isInteger || digits <= UInt64(Int64.max) else { return value(of: number) }
        if isInteger { return .integer(isNegative ? 0 &- Int64(digits) : Int64(digits)) }
        let magnitude = double(digits, exponent: exponent)
        return .double(isNegative ? -magnitude : magnitude)
    }

    /// Any number whose grammar has been checked: an integer if it's written as one that `Int64` holds. One too large is infinite.
    ///
    /// Not by the standard library, nor by C's `strtod`: `Double(_:)` stops the process at some numbers of 400 digits and more next to a tie, halves those that round up
    /// to 2^-1021, and rounds ties wrong that zeros follow past about 768 digits; macOS' `strtod` stops too (Swift 6.4.4, Xcode 27.3).
    @inline(never)
    static func value(of text: RawSpan) -> JSONValue {
        let isNegative = text.byte(at: 0) == UInt8(ascii: "-"), (digits, isInteger) = significantDigits(of: text)
        if isInteger, digits.count <= 19 {
            if digits.leading <= UInt64(Int64.max) { return .integer(isNegative ? 0 &- Int64(digits.leading) : Int64(digits.leading)) }
            if isNegative, digits.leading == 1 << 63 { return .integer(.min) }
        }
        let magnitude = digits.hasRest ? nearest(to: digits, in: text) : double(digits.leading, exponent: digits.exponent)
        return .double(isNegative ? -magnitude : magnitude)
    }

    /// A number's digits, and whether it's written without a fraction and an exponent.
    private static func significantDigits(of text: RawSpan) -> (digits: SignificantDigits, isInteger: Bool) {
        var digits = SignificantDigits(), index = text.byte(at: 0) == UInt8(ascii: "-") ? 1 : 0, isFraction = false
        while index < text.byteCount {
            let byte = text.byte(at: index)
            if byte.isASCIIDigit {
                guard digits.count < 19 else {
                    index = digits.skipRest(in: text, from: index, isFraction: isFraction)
                    continue
                }
                digits.append(byte, at: index, isFraction: isFraction)
            } else if byte == UInt8(ascii: ".") {
                isFraction = true
            } else {
                break
            }
            index &+= 1
        }
        let isInteger = index == text.byteCount && !isFraction
        if index < text.byteCount {
            // `e`, a sign, and digits. They may take back what a million zeros say, so they're only cut where no text is long enough for that.
            index &+= 1
            let sign = text.byte(at: index), isBelow = sign == UInt8(ascii: "-")
            if isBelow || sign == UInt8(ascii: "+") { index &+= 1 }
            var exponent = 0
            while index < text.byteCount {
                if exponent < 1 << 56 { exponent = exponent &* 10 &+ Int(text.byte(at: index) &- 0x30) }
                index &+= 1
            }
            digits.exponent &+= isBelow ? 0 &- exponent : exponent
        }
        return (digits, isInteger)
    }

    /// A number's digits from the first that isn't 0 on.
    private struct SignificantDigits {
        /// The first 19 of them, below 2^64, and what they have to be multiplied by, as a power of ten.
        var leading: UInt64 = 0, exponent = 0

        /// How many there are, zeros at the end too, and where the first is.
        var count = 0, start = 0

        /// Whether one after the first 19 isn't 0.
        var hasRest = false

        /// One of the first 19, or a zero before them.
        @inline(__always)
        mutating func append(_ byte: UInt8, at index: Int, isFraction: Bool) {
            leading = leading &* 10 &+ UInt64(byte &- 0x30)
            exponent &-= isFraction ? 1 : 0
            guard leading != 0 else { return }
            if count == 0 { start = index }
            count &+= 1
        }

        /// The digits after the first 19, from `offset` on, up to what isn't one; returns where that is.
        @inline(__always)
        mutating func skipRest(in text: RawSpan, from offset: Int, isFraction: Bool) -> Int {
            var index = offset, all: UInt8 = 0
            while index < text.byteCount, text.byte(at: index).isASCIIDigit {
                all |= text.byte(at: index)
                index &+= 1
            }
            // (`0` is 0x30: the low bits are the digit's.)
            hasRest = hasRest || all & 0xF != 0
            exponent &+= isFraction ? 0 : index &- offset
            count &+= index &- offset
            return index
        }
    }

    // MARK: More digits

    /// The nearest `Double` to a number that isn't 0, by all of its digits if its first 19 don't tell.
    private static func nearest(to digits: SignificantDigits, in text: RawSpan) -> Double {
        // Below 19 digits and above them: what's between two numbers that round to the same does too, since rounding never changes numbers' order.
        let lower = scaledApart(digits.leading, exponent: digits.exponent), upper = scaledApart(digits.leading &+ 1, exponent: digits.exponent)
        guard lower != upper else { return lower }
        // One is next to the other: the 19 digits' last is less than 2^-59 of them, and a `Double`'s 2^-53.
        let (significand, exponent) = binary(lower)
        return switch order(of: digits, in: text, to: 2 &* significand &+ 1, exponent: exponent &- 1) {
        case ..<0: lower
        case 1...: upper
        default: lower.bitPattern & 1 == 0 ? lower : upper
        }
    }

    // MARK: Every digit

    /// The digits that are looked at one by one. What's halfway between two doubles is a number of at most 54 bits × 2^-1075 at the least, so it has at most 768 digits: if
    /// a number's first 770 are below its, the number is.
    private static let keptDigitCount = 770

    /// A whole number of up to 41 × 64 = 2,624 bits, the lowest first.
    ///
    /// That's enough for ``order(of:in:to:exponent:)``. 770 digits have 2,558 bits. A number that has to be compared is next to a tie, so it's above 2^-1076, 1.2e-324: with
    /// 770 digits before its power of ten, that's 10^-1094 or more, and 54 bits × 5^1094 have 2,595. A number with a positive power is below 10^309, 1,027 bits. And the
    /// two sides are nearly equal once one is shifted, so that takes one bit more than the other has at the most.
    private struct Whole {
        private var words = InlineArray<41, UInt64>(repeating: 0)
        private var count = 0

        /// (A bounds check at the 42nd word, were there one.)
        mutating func multiply(by factor: UInt64, adding addend: UInt64 = 0) {
            var carry = addend
            for index in 0..<count {
                let (high, low) = words[index].multipliedFullWidth(by: factor)
                let (sum, isOver) = low.addingReportingOverflow(carry)
                words[index] = sum
                carry = high &+ (isOver ? 1 : 0)
            }
            if carry != 0 {
                words[count] = carry
                count &+= 1
            }
        }

        mutating func multiply(byFiveToThe power: Int) {
            var power = power
            while power > 0 {
                let step = min(power, 27)
                multiply(by: powersOfFive[step])
                power &-= step
            }
        }

        mutating func shiftLeft(by bitCount: Int) {
            let whole = bitCount / 64
            multiply(by: 1 &<< UInt64(bitCount % 64))
            guard whole > 0, count > 0 else { return }
            for index in (0..<count).reversed() { words[index &+ whole] = words[index] }
            for index in 0..<whole { words[index] = 0 }
            count &+= whole
        }

        /// Below 0, 0, or above it, as this is to `other`.
        func order(to other: borrowing Whole) -> Int {
            guard count == other.count else { return count < other.count ? -1 : 1 }
            // (By spans: an array's subscript copied all of it.)
            let words = words.span, others = other.words.span
            for index in (0..<count).reversed() where words[index] != others[index] { return words[index] < others[index] ? -1 : 1 }
            return 0
        }
    }

    /// Whether the number in `text` is below (-1) or above (1) `significand` × 2^`exponent`, or that (0). Both sides are whole numbers once multiplied by the same powers of 2
    /// and 5.
    ///
    /// The two have to be near each other: a `Double`, or what's halfway between two, and a number that rounds to it or to one of them.
    @inline(never)
    private static func order(of digits: SignificantDigits, in text: RawSpan, to significand: UInt64, exponent binaryExponent: Int) -> Int {
        var number = Whole(), hasRest = false, count = 0, index = digits.start, part: UInt64 = 0, partCount = 0
        while count < digits.count {
            let byte = text.byte(at: index)
            index &+= 1
            guard byte != UInt8(ascii: ".") else { continue }
            count &+= 1
            guard count <= keptDigitCount else {
                hasRest = byte != UInt8(ascii: "0")
                if hasRest { break }
                continue
            }
            part = part &* 10 &+ UInt64(byte &- 0x30)
            partCount &+= 1
            if partCount == 19 {
                number.multiply(by: powers[19], adding: part)
                (part, partCount) = (0, 0)
            }
        }
        number.multiply(by: powers[partCount], adding: part)
        // number × 10^exponent against other × 2^binaryExponent.
        let exponent = digits.exponent &- (min(digits.count, keptDigitCount) &- min(digits.count, 19))
        var other = Whole()
        other.multiply(by: 1, adding: significand)
        if exponent < 0 { other.multiply(byFiveToThe: 0 &- exponent) } else { number.multiply(byFiveToThe: exponent) }
        if exponent > binaryExponent { number.shiftLeft(by: exponent &- binaryExponent) } else { other.shiftLeft(by: binaryExponent &- exponent) }
        let order = number.order(to: other)
        return order == 0 && hasRest ? 1 : order
    }
}

extension JSONNumber {
    /// The number from `start` to `end`, whose grammar has been checked, by all of its digits: by way of a `Double`, those past 2^53 would change. `nil` if it has a fraction or
    /// does not fit.
    @export(implementation) @inline(never)
    static func integer<T: FixedWidthInteger>(_: T.Type, in text: RawSpan, from start: Int, to end: Int) -> T? {
        let number = text.extracting(start..<end), isNegative = number.byte(at: 0) == UInt8(ascii: "-")
        // Zeros count once a digit follows them, or an exponent says that they do.
        var value: T = 0, zeroCount = 0, fractionCount = 0, exponent = 0, isFraction = false, index = isNegative ? 1 : 0

        func multiply(_ power: Int) -> Bool {
            for _ in 0..<power {
                let (product, isOver) = value.multipliedReportingOverflow(by: 10)
                guard !isOver else { return false }
                value = product
            }
            return true
        }

        while index < number.byteCount {
            let byte = number.byte(at: index)
            index &+= 1
            if byte == UInt8(ascii: ".") {
                isFraction = true
                continue
            }
            guard byte.isASCIIDigit else { break }
            fractionCount &+= isFraction ? 1 : 0
            guard byte != UInt8(ascii: "0") else {
                zeroCount &+= 1
                continue
            }
            if value != 0 {
                guard multiply(zeroCount &+ 1) else { return nil }
            }
            zeroCount = 0
            let digit = T(truncatingIfNeeded: byte &- 0x30), (sum, isOver) = isNegative ? value.subtractingReportingOverflow(digit) : value.addingReportingOverflow(digit)
            guard !isOver else { return nil }
            value = sum
        }
        guard value != 0 else { return 0 }
        if index < number.byteCount {
            let sign = number.byte(at: index), isBelow = sign == UInt8(ascii: "-")
            if isBelow || sign == UInt8(ascii: "+") { index &+= 1 }
            while index < number.byteCount {
                // (Cut where no text is long enough to take it back.)
                if exponent < 1 << 56 { exponent = exponent &* 10 &+ Int(number.byte(at: index) &- 0x30) }
                index &+= 1
            }
            if isBelow { exponent = 0 &- exponent }
        }
        let power = exponent &- fractionCount &+ zeroCount
        return power >= 0 && multiply(power) ? value : nil
    }
}
