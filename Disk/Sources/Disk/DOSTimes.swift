internal import Foundation

/// MS-DOS dates and times as seconds since 1970, read as local time the way a Gregorian `Calendar` in the time zone
/// reads them, for one parse of an archive's directory (ZIP's central directory, RAR 1.5–4.x's file headers).
///
/// `Calendar.date(from:)` costs 4,500–6,500 instructions a call, and one `TimeZone.secondsFromGMT(for:)` about 2,300
/// (2026-12-06 probe), against about 2,200 for the rest of an entry's parsing: an archive without extended timestamps
/// (Windows', `zip -X`) spent most of its parse in `Calendar`. So a time whose fields are in range is computed here
/// (days from the civil date, minus the time zone's offset) when the result lands in a stretch of time over which the
/// offset is known to be constant, at least 26 hours from either end of it: offsets differ by at most 26 hours, so no
/// other moment has the same local reading, and the result is the one `Calendar` gives. Anything else (fields out of
/// range, which `Calendar` normalizes, or times near a transition: DST gaps and overlaps) goes to `Calendar`, and the
/// stretch around its result, between the time zone's transitions, is remembered for the times after it (about 40 K
/// instructions the first time, then about 115 a time in a remembered stretch; at most 64 stretches). Tested against
/// `Calendar` across gaps, overlaps, and offset changes.
///
/// `Calendar.current` was used before 2026-12-06: with a non-Gregorian calendar chosen in the system's settings it read
/// the DOS year as that calendar's (Buddhist 2024 is 1481 CE). The Gregorian calendar is the format's.
///
/// The time zone is read once, at the first time that needs it (archives whose entries all have extended timestamps
/// never do).
public struct DOSTimeConverter {
    /// UTC seconds `start..<end` over which a wall time `w` reads as `w - offset` and as nothing else.
    private struct Stretch {
        var start: Int
        var end: Int
        var offset: Int

        func utc(_ wall: Int) -> Int? {
            let utc = wall &- offset
            return utc >= start && utc < end ? utc : nil
        }
    }

    /// The largest difference between two UTC offsets (−12 to +14 hours), and so how far into its stretch a result
    /// must be to be the only reading of its wall time.
    private static var margin: Int { 26 * 3600 }

    /// The Gregorian calendar in the time zone. A class, so that the converter's layout is fixed: Foundation's types are
    /// resilient, and with a `Calendar?` stored here every call sized its frame and found its fields at run time
    /// (several hundred instructions a call, more than the conversion's own 115).
    private final class Zone {
        let calendar: Calendar

        init(_ timeZone: TimeZone) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            self.calendar = calendar
        }
    }

    private var zone: Zone?
    private var stretches: [Stretch] = []
    /// The stretch the last time fell in.
    private var last = 0

    /// A converter for the time zone with `identifier` (tests' fixed zones); `nil` if there's no such zone.
    public init?(timeZoneIdentifier identifier: String) {
        guard let timeZone = TimeZone(identifier: identifier) else { return nil }
        zone = Zone(timeZone)
    }

    /// A converter for the current time zone, read when first needed.
    public init() {}

    /// The date and time of the raw MS-DOS fields (the date: years since 1980 in bits 9–15, month 5–8, day 0–4; the
    /// time: hour 11–15, minute 5–10, seconds / 2 0–4) as seconds since 1970 in local time, NaN if `Calendar` makes
    /// no date of them. Out of line: ZIP entries with an extended timestamp (most) never call it.
    @inline(never)
    public mutating func time(dosDate date: UInt16, dosTime time: UInt16) -> Double {
        let year = 1980 + Int(date &>> 9)
        let month = Int(date &>> 5 & 0xF)
        let day = Int(date & 0x1F)
        let hour = Int(time &>> 11)
        let minute = Int(time &>> 5 & 0x3F)
        let second = Int(time & 0x1F) * 2
        // Out of range: `Calendar` normalizes (month 13 is the next January, day 0 the month before's last, hour 24 the
        // next day, second 60 the next minute).
        guard month >= 1, month <= 12, day >= 1, day <= Self.dayCount(month: month, year: year), hour < 24, minute < 60,
              second < 60
        else {
            return calendarTime(year, month, day, hour, minute, second)
        }
        let wall = Self.daysSince1970(year: year, month: month, day: day) * 86400 + hour * 3600 + minute * 60 + second
        if last < stretches.count, let utc = stretches[last].utc(wall) {
            return Double(utc)
        }
        for index in stretches.indices {
            if let utc = stretches[index].utc(wall) {
                last = index
                return Double(utc)
            }
        }
        let utc = calendarTime(year, month, day, hour, minute, second)
        learn(wall: wall, utc: utc)
        return utc
    }

    /// `Calendar`'s reading of the fields, which it normalizes when they're out of range. Out of line, as `learn` is:
    /// Foundation's resilient types would size the caller's frame at run time.
    @inline(never)
    private mutating func calendarTime(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Double {
        let zone = zone ?? Zone(.current)
        self.zone = zone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return zone.calendar.date(from: components)?.timeIntervalSince1970 ?? .nan
    }

    /// Remembers the stretch around `utc`, `Calendar`'s reading of `wall`: from the time zone's last transition at or
    /// before it (looking back 400 days) to its first after, less the margin at each end.
    @inline(never)
    private mutating func learn(wall: Int, utc: Double) {
        guard stretches.count < 64, let zone = zone?.calendar.timeZone, let seconds = Int(exactly: utc) else { return }
        let offset = wall - seconds
        guard zone.secondsFromGMT(for: Date(timeIntervalSince1970: utc)) == offset else { return }
        var start = seconds - 400 * 86400
        var end: Int?
        var from = Date(timeIntervalSince1970: Double(start))
        for _ in 0..<16 {
            guard let next = zone.nextDaylightSavingTimeTransition(after: from) else {
                end = .max
                break
            }
            let transition = Int(next.timeIntervalSince1970.rounded(.down))
            if transition > seconds {
                end = transition
                break
            }
            start = transition
            from = next
        }
        guard let end else { return } // More transitions than any time zone has in 400 days.
        let stretch = Stretch(start: start + Self.margin, end: end == .max ? .max : end - Self.margin, offset: offset)
        guard stretch.start < stretch.end else { return }
        stretches.append(stretch)
        last = stretches.count - 1
    }

    /// The days in `month` (1–12) of `year`.
    private static func dayCount(month: Int, year: Int) -> Int {
        if month == 2 { return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28 }
        return 30 + ((month + (month >> 3)) & 1) // 31 in January, March, May, July, August, October, December.
    }

    /// Days from 1970-01-01 to a Gregorian date from 1980 on (Howard Hinnant's `days_from_civil`).
    private static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        let year = month <= 2 ? year - 1 : year
        let era = year / 400
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
