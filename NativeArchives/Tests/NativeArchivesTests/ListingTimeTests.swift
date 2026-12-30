import ArchiveCommandLine
import Bytes
import BytesTestSupport
import Disk
import Foundation
import Testing

/// nunzip's listing times (`ListingTime`, from `TimeZoneRules` and `UTCDateTime`) against the `Date.VerbatimFormatStyle`
/// in a Gregorian calendar they replaced: zones with DST in both hemispheres, a 30-minute DST, a negative DST, an offset
/// off the hour.
struct ListingTimeTests {
    @Test(arguments: ["America/New_York", "Australia/Lord_Howe", "Europe/Dublin", "Asia/Kolkata", "America/Sao_Paulo", "UTC"])
    func matchesFoundation(zoneName: String) throws {
        let zone = try #require(TimeZoneRules(identifier: zoneName))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: zoneName))
        let style = Date.VerbatimFormatStyle(
            format: "\(month: .twoDigits)-\(day: .twoDigits)-\(year: .padded(4)) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
            timeZone: calendar.timeZone,
            calendar: calendar
        )
        // 1900 through 2107 (a DOS time's last year), the extended timestamp field's ends, and random times between.
        var first: Int64 = -2_208_988_800
        let last: Int64 = 4_354_819_199
        #if !canImport(Darwin)
        // Foundation's formatting reads ICU's own time zone data on Linux, which differs from the system's (and ours)
        // for Dublin before 1970 (`zdump` agrees with ours).
        if zoneName == "Europe/Dublin" { first = 0 }
        #endif
        var times: [Int64] = [first, last, Int64(Int32.min), Int64(Int32.max), 0, -1, 1_700_000_000]
        var random = SplitMix64(seed: 0x7157)
        times.removeAll { $0 < first }
        times += (0..<3_000).map { _ in first + Int64(random.next() % UInt64(last - first + 1)) }
        var mismatches: [String] = []
        for seconds in times {
            // Nanoseconds don't round a minute up.
            let actual = ListingTime.text(Timestamp(seconds: seconds, nanoseconds: 999_999_999), in: zone)
            let expected = Date(timeIntervalSince1970: Double(seconds)).formatted(style)
            if actual != expected { mismatches.append("\(seconds): \(actual), expected \(expected)") }
        }
        #expect(mismatches == [])
    }

    /// `unwrap list -j`'s dates against Foundation's, which they were until 2026-12-29: before 1970, to the end of a second, past the year 9999.
    @Test func datesInUTCMatchFoundation() {
        func text(_ time: Timestamp) -> String {
            var text = ""
            ListingTime.withUTCText(of: time) { text = String(copying: $0) }
            return text
        }
        // From 1582-10-15 (before it Foundation has the Julian calendar) to the year 60056, a FILETIME's last.
        let first: Int64 = -12_219_292_800, last: Int64 = 1_833_029_933_770
        let edges: [UInt32] = [0, 1, 100, 500_000_000, 999_999_000, 999_999_800, 999_999_880, 999_999_881, 999_999_900, 999_999_999]
        var random = SplitMix64(seed: 0x1508)
        var times = [first, last, -1, 0, 1, 978_307_199, 978_307_200, 253_402_300_799, 253_402_300_800, 1_700_000_000, Int64(Int32.min)]
        times += (0..<300).map { _ in first + Int64(random.next() % UInt64(last - first + 1)) }
        times += (0..<300).map { _ in Int64(random.next() % 8_000_000_000) - 4_000_000_000 }
        var mismatches: [String] = []
        for seconds in times {
            for nanoseconds in edges {
                let actual = text(Timestamp(seconds: seconds, nanoseconds: nanoseconds))
                let expected = Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9).formatted(.iso8601)
                if actual != expected { mismatches.append("\(seconds).\(nanoseconds): \(actual), expected \(expected)") }
            }
        }
        #expect(mismatches == [])
        // No time traps.
        #expect(text(Timestamp(seconds: .max)).hasSuffix("Z") && text(Timestamp(seconds: .min)).hasPrefix("-"))
        #expect(text(Timestamp(seconds: -12_219_292_801)) == "1582-10-14T23:59:59Z")
    }
}
