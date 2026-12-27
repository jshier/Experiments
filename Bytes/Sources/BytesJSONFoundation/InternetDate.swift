internal import Bytes
internal import Foundation

/// A date as JSON texts have it (RFC 3339, ISO 8601's common part): `2026-12-25T18:30:00Z`, with a fraction of a second and an offset from UTC if there are any.
enum InternetDate {
    /// The years that can be written: up to 9999 in four digits, the others with a sign and in six, as JavaScript has them.
    private static let years: ClosedRange<Int64> = -999_999...999_999

    /// The date that a text is, all of it; `nil` if it's none.
    static func date(_ text: RawSpan) -> Date? {
        var reader = Reader(text)
        var yearDigits = 4, isNegative = false
        if let sign = reader.sign() { (yearDigits, isNegative) = (6, sign < 0) }
        guard let digits = reader.number(yearDigits), reader.skip("-"), let month = reader.number(2), reader.skip("-"), let day = reader.number(2),
              reader.skip("T") || reader.skip("t") || reader.skip(" "),
              let hour = reader.number(2), reader.skip(":"), let minute = reader.number(2), reader.skip(":"), let second = reader.number(2) else { return nil }
        // (A leap second is the next minute's first.)
        let year = isNegative ? -digits : digits
        guard 1...12 ~= month, day >= 1, day <= UTCDateTime.dayCount(inMonth: month, year: year), hour < 24, minute < 60, second <= 60 else { return nil }
        var fraction = 0.0
        if reader.skip(".") || reader.skip(",") {
            guard let value = reader.fraction() else { return nil }
            fraction = value
        }
        var offset = 0
        if !reader.skip("Z"), !reader.skip("z") {
            guard let sign = reader.sign(), let hours = reader.number(2), hours < 24 else { return nil }
            // `+01:00`, `+0100`, or `+01`.
            var minutes = 0
            if reader.skip(":") || !reader.isAtEnd {
                guard let value = reader.number(2), value < 60 else { return nil }
                minutes = value
            }
            offset = sign * (hours * 3600 + minutes * 60)
        }
        guard reader.isAtEnd else { return nil }
        let seconds = UTCDateTime.secondsSince1970(year: year, month: month, day: day, hour: hour, minute: minute, second: second - offset)
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    /// Gives `body` a date's text, to the second it's in; `nil` for one that isn't finite, or in none of `years`.
    static func withText<Result>(_ date: Date, _ body: (UTF8Span) -> Result) -> Result? {
        guard let seconds = Int64(exactly: date.timeIntervalSince1970.rounded(.down)) else { return nil }
        let (days, second) = UTCDateTime.daysAndSecond(secondsSince1970: seconds)
        // (Before the arithmetic, which wraps for days that are much too many.)
        guard days.magnitude < 400_000_000 else { return nil }
        let (year, month, day) = UTCDateTime.civilDate(daysSince1970: days)
        guard years.contains(year) else { return nil }
        // At most `+999999-12-31T23:59:59Z`.
        var text = InlineArray<24, UInt8>(repeating: 0), count = 0
        func append(_ byte: Unicode.Scalar) {
            text[count] = UInt8(ascii: byte)
            count += 1
        }
        func append(_ number: Int, digits: Int) {
            var rest = number
            for index in (0..<digits).reversed() {
                text[count + index] = UInt8(ascii: "0") + UInt8(rest % 10)
                rest /= 10
            }
            count += digits
        }
        if 0...9999 ~= year {
            append(Int(year), digits: 4)
        } else {
            append(year < 0 ? "-" : "+")
            append(Int(year.magnitude), digits: 6)
        }
        for (before, number) in [("-", month), ("-", day), ("T", second / 3600), (":", second / 60 % 60), (":", second % 60)] as InlineArray<5, (Unicode.Scalar, Int)> {
            append(before)
            append(number, digits: 2)
        }
        append("Z")
        guard let characters = UTF8Span(validating: text.span.bytes.extracting(..<count)) else { return nil }
        return body(characters)
    }

    private struct Reader: ~Escapable {
        private let text: RawSpan
        private var offset = 0

        @_lifetime(copy text)
        init(_ text: RawSpan) { self.text = text }

        var isAtEnd: Bool { offset == text.byteCount }

        mutating func skip(_ byte: Unicode.Scalar) -> Bool {
            guard offset < text.byteCount, text.byte(at: offset) == UInt8(ascii: byte) else { return false }
            offset += 1
            return true
        }

        /// 1 or -1.
        mutating func sign() -> Int? { skip("+") ? 1 : skip("-") ? -1 : nil }

        private mutating func digit() -> Int? {
            guard offset < text.byteCount, text.byte(at: offset).isASCIIDigit else { return nil }
            offset += 1
            return Int(text.byte(at: offset - 1) - UInt8(ascii: "0"))
        }

        /// A number of just so many digits.
        mutating func number(_ digits: Int) -> Int? {
            var number = 0
            for _ in 0..<digits {
                guard let digit = digit() else { return nil }
                number = number * 10 + digit
            }
            return number
        }

        /// The digits after a point, at least one. (Those after the 18th don't change a `Date`.)
        mutating func fraction() -> Double? {
            guard let first = digit() else { return nil }
            var number = first, scale = 10.0, count = 1
            while let digit = digit() {
                if count < 18 {
                    number = number * 10 + digit
                    scale *= 10
                    count += 1
                }
            }
            return Double(number) / scale
        }
    }
}
