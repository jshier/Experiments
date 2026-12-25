public import Bytes

/// Wall-clock times without a zone (ZIP's and RAR's MS-DOS dates, the classic Mac formats' seconds since 1904), read as local
/// time, for one parse of an archive's directory. No Foundation and no `mktime`: the zone is Bytes' ``TimeZoneRules``, from the
/// system's files, and its period around the last time is kept, so a directory's times (mostly close together) cost a
/// comparison and a subtraction each after the first.
///
/// A time a transition skips or repeats reads as Foundation's `Calendar` reads it, for every format: a skipped one with the
/// offset before the transition, a repeated one as its first occurrence (``TimeZoneRules``). No tool has another rule to follow:
/// `mktime` takes a repeated hour's first or second occurrence depending on the year, Apple's `macbinary` differs between zones,
/// and unar gives every date today's offset (`Disk/RESULTS.md`, 2026-12-25).
///
/// The time zone is ``TimeZoneRules/current``, taken at the first time that needs it.
public struct LocalTimeConverter {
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

    /// The UTC moment a wall-clock time names in the zone.
    ///
    /// - Parameter local: The wall-clock time as seconds since 1970 read as if it were UTC.
    /// - Returns: Seconds since 1970-01-01 00:00:00 UTC.
    @inline(__always)
    mutating func utc(_ local: Int64) -> Int64 {
        if !period.local.contains(local) {
            learn(local)
        }
        return local &- Int64(period.offset)
    }

    /// A classic Mac OS date: seconds since 1904-01-01 00:00 in the local time zone (MacBinary's, AppleSingle version 1's,
    /// StuffIt's), with the zone's offset at that date (daylight saving included).
    ///
    /// - Parameter seconds: The date as stored.
    /// - Returns: The moment, or `nil` for 0: no date.
    @inline(never)
    public mutating func timestamp(macLocal seconds: UInt32) -> Timestamp? {
        guard seconds != 0 else { return nil }
        return Timestamp(seconds: utc(Int64(seconds) &- Timestamp.macEpochOffset))
    }

    /// The zone's period around `local` (reading the zone the first time).
    @inline(never)
    private mutating func learn(_ local: Int64) {
        // In place: copying the zone's rules out retained its three arrays at every period's edge.
        if zone == nil { zone = .current }
        period = zone!.period(containingLocal: local)
    }
}
