internal import Bytes

/// A time since 1970 as UTC's calendar has it, for the formats without separators.
///
/// (Not a `UTCDateTime`, which stops at the year 9999: a server may ask to be remembered past it.)
struct UTCTime {
    private let year: Int, month: Int, day: Int, second: Int

    init(_ time: Int) {
        let (days, second) = UTCDateTime.daysAndSecond(secondsSince1970: Int64(time)), date = UTCDateTime.civilDate(daysSince1970: days)
        (year, month, day, self.second) = (Int(date.year), date.month, date.day, second)
    }

    private func text(dateEnd: StaticString, separator: StaticString, end: StaticString) -> [UInt8] {
        var text: [UInt8] = []
        text.append(asciiDecimal: year, minimumWidth: 4)
        text.append(asciiDecimal: month, minimumWidth: 2)
        text.append(asciiDecimal: day, minimumWidth: 2)
        text.append(ascii: dateEnd)
        text.append(asciiDecimal: second / 3600, minimumWidth: 2)
        text.append(ascii: separator)
        text.append(asciiDecimal: second / 60 % 60, minimumWidth: 2)
        text.append(ascii: separator)
        text.append(asciiDecimal: second % 60, minimumWidth: 2)
        text.append(ascii: end)
        return text
    }

    /// `20260101T000000Z`.
    var compact: [UInt8] { text(dateEnd: "T", separator: "", end: "Z") }
    /// `20260101 00:00:00`.
    var spaced: String { String(decoding: text(dateEnd: " ", separator: ":", end: ""), as: UTF8.self) }
}
