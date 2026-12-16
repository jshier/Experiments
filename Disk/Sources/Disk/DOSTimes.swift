public import Bytes

/// MS-DOS dates and times as seconds since 1970, read as local time the way a Gregorian `Calendar` in the time zone
/// reads them, for one parse of an archive's directory (ZIP's central directory, RAR 1.5–4.x's file headers). No
/// Foundation: the zone is Bytes' ``TimeZoneRules``, from the system's files.
///
/// The fields are normalized as `Calendar` normalizes them (month 13 is the next January, day 0 the previous month's
/// last, hour 24 the next day, second 60 the next minute: months carried into years, then a linear sum), then read in
/// the zone: a time a transition skips or repeats resolves as `Calendar.date(from:)` resolves it. The zone's period
/// around the last time is kept, so a directory's times (mostly close together) cost about 40 instructions each after
/// the first; tested against `Calendar` across gaps, overlaps, and offset changes, after 2037 included.
///
/// Before 2026-12-15 this asked `Calendar` itself for times it hadn't learned (4,500–6,500 instructions a call), and
/// before 2026-12-06 `Calendar.current`, which read the DOS year as a non-Gregorian calendar's when one was chosen in the
/// system's settings (Buddhist 2024 is 1481 CE). The Gregorian calendar is the format's.
///
/// The time zone is ``TimeZoneRules/current`` (read once per process), taken at the first time that needs it
/// (archives whose entries all have extended timestamps never do).
public struct DOSTimeConverter {
    private var zone: TimeZoneRules?
    /// The local times around the last one, and their offset.
    private var period = TimeZoneRules.LocalPeriod(local: 0..<0, offset: 0)

    /// A converter for the time zone with `identifier` (tests' fixed zones); `nil` if there's no such zone.
    ///
    /// - Parameter identifier: The zone's name (`America/New_York`).
    public init?(timeZoneIdentifier identifier: String) {
        guard let zone = TimeZoneRules(identifier: identifier) else { return nil }
        self.zone = zone
    }

    /// A converter for the current time zone, read when first needed.
    public init() {}

    /// The date and time of the raw MS-DOS fields (the date: years since 1980 in bits 9–15, month 5–8, day 0–4; the
    /// time: hour 11–15, minute 5–10, seconds / 2 0–4) as seconds since 1970, read in local time.
    ///
    /// - Parameters:
    ///   - date: The DOS date.
    ///   - time: The DOS time.
    /// - Returns: Seconds since 1970-01-01 00:00:00 UTC.
    @inline(never)
    public mutating func time(dosDate date: UInt16, dosTime time: UInt16) -> Int64 {
        // Out of range, the fields carry as `Calendar`'s do: month 0 is the previous December, 13–15 next year's.
        let monthIndex = Int(date &>> 5 & 0xF) &- 1
        let carry = monthIndex < 0 ? -1 : monthIndex / 12
        let days = UTCDateTime.daysSince1970(
            year: Int64(1980 &+ Int(date &>> 9) &+ carry), month: monthIndex &- carry &* 12 &+ 1, day: 1
        ) &+ Int64(date & 0x1F) &- 1
        let local = days &* 86_400 &+ Int64(time &>> 11) &* 3_600 &+ Int64(time &>> 5 & 0x3F) &* 60
            &+ Int64(time & 0x1F) &* 2
        if !period.local.contains(local) {
            learn(local)
        }
        return local &- Int64(period.offset)
    }

    /// The zone's period around `local` (reading the zone the first time).
    @inline(never)
    private mutating func learn(_ local: Int64) {
        let zone = zone ?? .current
        self.zone = zone
        period = zone.period(containingLocal: local)
    }
}
