internal import Bytes

/// Numbers from their digits, always the `Double` nearest to what's written.
enum JSONNumber {
    /// 10 to the power of an index.
    static let powers: InlineArray<20, UInt64> = [
        1, 10, 100, 1000, 10000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000, 10_000_000_000, 100_000_000_000, 1_000_000_000_000,
        10_000_000_000_000, 100_000_000_000_000, 1_000_000_000_000_000, 10_000_000_000_000_000, 100_000_000_000_000_000, 1_000_000_000_000_000_000,
        10_000_000_000_000_000_000,
    ]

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

    /// `digits` × 10^`exponent`, correctly rounded, or `nil` if the exponent isn't within ±27: then it's for the standard library.
    @inline(__always)
    static func double(_ digits: UInt64, exponent: Int) -> Double? {
        // Both exact as `Double`s, so one operation rounds once (Clinger, "How to Read Floating Point Numbers Accurately", 1990).
        if digits <= 1 << 53, exponent.magnitude <= 22 {
            let power = exactPowers[Int(exponent.magnitude)]
            return exponent < 0 ? Double(digits) / power : Double(digits) * power
        }
        guard digits != 0 else { return 0 }
        guard exponent.magnitude <= 27 else { return nil }
        return scaled(digits, exponent: exponent)
    }

    /// The same with more digits, in integers: 5^27 is the largest power of five in 64 bits, so 64 bits of the product or the quotient, and whether anything is
    /// left below them, are exact, and rounding those is rounding the number. (The rest is powers of two. Nothing here is near a `Double`'s limits.)
    ///
    /// - Precondition: `digits` isn't 0, and `exponent` is within ±27.
    @inline(never)
    private static func scaled(_ digits: UInt64, exponent: Int) -> Double {
        let power = powersOfFive[Int(exponent.magnitude)]
        let digitsShift = digits.leadingZeroBitCount, powerShift = power.leadingZeroBitCount
        let number = digits &<< UInt64(digitsShift), divisor = power &<< UInt64(powerShift)
        let leading: UInt64, hasRest: Bool
        var binaryExponent = exponent &- digitsShift
        if exponent < 0 {
            // The number is below twice the divisor: halved if need be, it's below it, and the quotient has 64 bits, its first one set.
            let isHalved = number >= divisor
            let (quotient, remainder) = divisor.dividingFullWidth(isHalved ? (number &>> 1, number &<< 63) : (number, 0))
            (leading, hasRest) = (quotient, remainder != 0)
            binaryExponent &+= powerShift &- (isHalved ? 63 : 64)
        } else {
            let (high, low) = number.multipliedFullWidth(by: divisor)
            // The product of two numbers of 64 bits has 127 or 128.
            let shift = high.leadingZeroBitCount
            leading = shift == 0 ? high : high &<< 1 | low &>> 63
            hasRest = (shift == 0 ? low : low &<< 1) != 0
            binaryExponent &+= 64 &- powerShift &- shift
        }
        // The conversion rounds 64 bits to 53, to even: what's left over goes in the last bit, which can only break a tie.
        let rounded = Double(leading | (hasRest ? 1 : 0))
        return Double(bitPattern: rounded.bitPattern &+ UInt64(bitPattern: Int64(binaryExponent)) &<< 52)
    }

    /// Any number whose grammar has been checked, by the standard library: an integer if it's written as one that `Int64` holds. One too large is infinite.
    @inline(never)
    static func value(of text: RawSpan, isInteger: Bool) -> JSONValue? {
        let digits = String(decoding: Array(copying: text), as: UTF8.self)
        if isInteger, let value = Int64(digits) { return .integer(value) }
        return Double(digits).map { .double($0) }
    }
}
