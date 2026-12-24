/// A time since 1970 as UTC's calendar has it, for the formats without separators.
struct UTCTime {
    /// `20260101` and `000000`'s parts.
    private let date: String, hour: String, minute: String, second: String

    init(_ time: Int) {
        // The day in the calendar, by years that start in March (Howard Hinnant's `civil_from_days`).
        let day = time / 86400 + 719_468, rest = time % 86400
        let era = day / 146_097, dayOfEra = day % 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100), shifted = (5 * dayOfYear + 2) / 153
        let month = shifted < 10 ? shifted + 3 : shifted - 9, year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        date = Self.digits(year, 4) + Self.digits(month) + Self.digits(dayOfYear - (153 * shifted + 2) / 5 + 1)
        (hour, minute, second) = (Self.digits(rest / 3600), Self.digits(rest / 60 % 60), Self.digits(rest % 60))
    }

    private static func digits(_ number: Int, _ count: Int = 2) -> String {
        let text = String(number)
        return String(repeating: "0", count: Swift.max(count - text.utf8.count, 0)) + text
    }

    /// `20260101T000000Z`.
    var compact: [UInt8] { Array("\(date)T\(hour)\(minute)\(second)Z".utf8) }
    /// `20260101 00:00:00`.
    var spaced: String { "\(date) \(hour):\(minute):\(second)" }
}
