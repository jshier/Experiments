import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Time zones read from the system's files, and MS-DOS times read in them (`DOSTimeConverter`), against Foundation's
/// `TimeZone` and `Calendar`, the reference they replaced.
@Suite(.diskLifetimes) struct DatesTests {
    static let zones = [
        "America/New_York", "Europe/London", "Europe/Dublin", "Australia/Lord_Howe", "Pacific/Apia", "Asia/Tokyo",
        "America/Sao_Paulo", "Europe/Moscow", "Asia/Kolkata", "America/St_Johns", "Africa/Casablanca",
        "America/Santiago", "America/Nuuk", "Asia/Gaza", "UTC",
    ]

    /// Whether Foundation reads the system's zone files, as Disk does. On Linux it carries a copy of the zone database
    /// (ICU's), of another version than the system's and with names the system may not install.
    static let foundationReadsSystemZones: Bool = {
        #if canImport(Darwin)
        true
        #else
        false
        #endif
    }()

    /// Whether Foundation can be the reference for the zone: it reads the same file, or its copy says the same.
    static func isComparable(_ name: String) -> Bool { foundationReadsSystemZones || identifierMismatch(name) == nil }

    static func dosDate(_ year: Int, _ month: Int, _ day: Int) -> UInt16 { UInt16(truncatingIfNeeded: (year - 1980) << 9 | month << 5 | day) }
    static func dosTime(_ hour: Int, _ minute: Int, _ second: Int) -> UInt16 { UInt16(truncatingIfNeeded: hour << 11 | minute << 5 | second / 2) }

    static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// The fields as a Gregorian `Calendar` in the zone reads them (normalizing those out of range).
    static func reference(_ date: UInt16, _ time: UInt16, _ calendar: Calendar) -> Int64? {
        var components = DateComponents()
        components.year = 1980 + Int(date >> 9)
        components.month = Int(date >> 5 & 0xF)
        components.day = Int(date & 0x1F)
        components.hour = Int(time >> 11)
        components.minute = Int(time >> 5 & 0x3F)
        components.second = Int(time & 0x1F) * 2
        return calendar.date(from: components).map { Int64($0.timeIntervalSince1970) }
    }

    /// Fields out of range, leap days, the format's first and last days.
    static let edgeDates: [UInt16] = [
        0x0000, dosDate(1980, 1, 1), dosDate(2107, 12, 31), dosDate(2000, 0, 1), dosDate(2000, 13, 1), dosDate(2000, 15, 1),
        dosDate(2000, 15, 31), dosDate(2001, 5, 0), dosDate(2024, 2, 29), dosDate(2023, 2, 29), dosDate(2100, 2, 29),
        dosDate(2000, 2, 29), dosDate(2023, 2, 31), dosDate(2023, 4, 31), dosDate(2023, 12, 31), dosDate(2107, 15, 31),
    ]
    static let edgeTimes: [UInt16] = [
        0, dosTime(23, 59, 58), dosTime(24, 0, 0), dosTime(31, 0, 0), dosTime(12, 60, 0), dosTime(12, 63, 0),
        dosTime(12, 0, 58), dosTime(12, 0, 60), dosTime(12, 0, 62), dosTime(2, 30, 0), dosTime(1, 30, 0), 0xFFFF,
    ]

    /// Wall times every `step` minutes over the local days before, of, and after each change of the zone's offset in
    /// `years` (found day by day, so changes of standard time count as well as daylight saving's).
    static func transitionTimes(_ zone: TimeZone, years: ClosedRange<Int>, step: Int) -> [(UInt16, UInt16)] {
        let utc = calendar(TimeZone(identifier: "UTC")!)
        let first = utc.date(from: DateComponents(year: years.lowerBound, month: 1, day: 1))!.timeIntervalSince1970
        let days = Int(utc.date(from: DateComponents(year: years.upperBound + 1, month: 1, day: 1))!.timeIntervalSince1970 - first) / 86_400
        var times: [(UInt16, UInt16)] = []
        var offset = zone.secondsFromGMT(for: Date(timeIntervalSince1970: first))
        for day in 1...days {
            let instant = first + Double(day) * 86_400
            let next = zone.secondsFromGMT(for: Date(timeIntervalSince1970: instant))
            guard next != offset else { continue }
            offset = next
            for local in (day - 2)...day {
                let civil = UTCDateTime.civilDate(daysSince1970: Int64(first / 86_400) + Int64(local))
                guard (1980...2107).contains(civil.year) else { continue }
                for minute in stride(from: 0, to: 1440, by: step) {
                    times.append((dosDate(Int(civil.year), civil.month, civil.day), dosTime(minute / 60, minute % 60, 0)))
                }
            }
        }
        return times
    }

    /// The converter's results for `times` in order (one converter: what it learns carries over) against `Calendar`.
    static func mismatches(_ times: [(UInt16, UInt16)], in zoneName: String) -> [String] {
        let calendar = calendar(TimeZone(identifier: zoneName)!)
        guard var converter = DOSTimeConverter(timeZoneIdentifier: zoneName) else { return ["\(zoneName): no converter"] }
        var failures: [String] = []
        for (date, time) in times {
            let expected = reference(date, time, calendar)
            let actual = converter.time(dosDate: date, dosTime: time)
            if expected != actual, failures.count < 20 {
                failures.append("\(zoneName) date \(String(date, radix: 16)) time \(String(time, radix: 16)): \(actual), expected \(String(describing: expected))")
            }
        }
        return failures
    }

    /// Edge fields, every 30 minutes around each offset change 2008–2025, 2030–2045, and 2100–2107 (after 2037: the
    /// zone's rule, not its table), the same times shuffled (a converter jumping around), and random fields.
    @Test(arguments: zones.filter(isComparable))
    func dosTimesMatchCalendar(zoneName: String) throws {
        let zone = try #require(TimeZone(identifier: zoneName))
        var times = Self.edgeDates.flatMap { date in Self.edgeTimes.map { (date, $0) } }
        let transitions = [2008...2025, 2030...2045, 2100...2107].flatMap { Self.transitionTimes(zone, years: $0, step: 30) }
        times += transitions
        var random = SplitMix64(seed: 0x1980)
        times += (0..<2000).map { _ in (UInt16(truncatingIfNeeded: random.next()), UInt16(truncatingIfNeeded: random.next())) }
        var shuffled = transitions
        for index in shuffled.indices.reversed() {
            shuffled.swapAt(index, Int(random.next() % UInt64(index + 1)))
        }
        times += shuffled
        #expect(Self.mismatches(times, in: zoneName) == [])
    }

    /// Every zone the system knows, every hour around each offset change 1980–2107.
    @Test(.bulk) func everyZoneDOSTimesMatchCalendar() {
        var compared = 0
        for name in TimeZone.knownTimeZoneIdentifiers where Self.isComparable(name) {
            guard let zone = TimeZone(identifier: name) else { continue }
            let times = Self.transitionTimes(zone, years: 1980...2107, step: 60)
            compared += times.count
            #expect(Self.mismatches(times, in: name) == [])
        }
        // Hundreds of zones, most with two changes a year for decades: a sweep that found none compared nothing.
        #expect(compared > 1_000_000, "\(compared) times compared")
    }

    // MARK: Classic Mac dates

    /// The wall times (seconds since 1904) a second either side of each edge of every hour the zone's transitions skip or
    /// repeat, every 10 minutes in it, and a day before and after it, from 1904 to a Mac date's end in 2040; with each,
    /// whether it's in such an hour.
    static func macTransitionTimes(_ rules: TimeZoneRules) -> [(seconds: UInt32, isAmbiguous: Bool)] {
        let last = Int64(UInt32.max) - Timestamp.macEpochOffset
        var times: [(UInt32, Bool)] = []
        var period = rules.period(containingLocal: -Timestamp.macEpochOffset + 1)
        while period.local.upperBound < last {
            let end = period.local.upperBound
            let next = rules.period(containingLocal: end)
            let start = end - Int64(abs(next.offset - period.offset))
            period = next
            var walls = Array(stride(from: start, to: end, by: 600))
            walls += [start - 86_400, start - 1, start, start + 1, end - 1, end, end + 1, end + 86_400]
            for wall in walls {
                let seconds = wall + Timestamp.macEpochOffset
                guard seconds > 0, seconds <= Int64(UInt32.max) else { continue }
                times.append((UInt32(seconds), wall >= start && wall < end))
            }
        }
        return times
    }

    /// `seconds` since 1904 on the zone's wall clock, as a Gregorian `Calendar` in the zone reads it.
    static func reference(mac seconds: UInt32, _ calendar: Calendar) throws -> Int64? {
        let wall = try UTCDateTime(secondsSince1970: Int64(seconds) - Timestamp.macEpochOffset)
        let components = DateComponents(year: wall.year, month: wall.month, day: wall.day, hour: wall.hour, minute: wall.minute, second: wall.second)
        return calendar.date(from: components).map { Int64($0.timeIntervalSince1970.rounded()) }
    }

    static func macMismatches(in zoneName: String) throws -> (failures: [String], compared: Int) {
        let zone = TimeZone(identifier: zoneName)!, calendar = calendar(zone)
        guard var converter = LocalTimeConverter(timeZoneIdentifier: zoneName), let rules = TimeZoneRules(identifier: zoneName) else {
            return (["\(zoneName): no converter"], 0)
        }
        var random = SplitMix64(seed: 0x1904)
        let times = macTransitionTimes(rules).map(\.seconds) + [1, .max] + (0..<200).map { _ in UInt32(truncatingIfNeeded: random.next() | 1) }
        /// Whether Foundation's own zone data has another offset then than the system's: `isComparable` looks from 1970 on, and before that they differ (Sao Paulo
        /// in March 1965, Dublin in September 1925, where `date` on Linux and macOS agree with ours).
        func differs(at instant: Int64?) -> Bool {
            guard !foundationReadsSystemZones, let instant else { return false }
            return rules.offset(atSecondsSince1970: instant) != zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(instant)))
        }
        var failures: [String] = []
        for seconds in times {
            let expected = try reference(mac: seconds, calendar), actual = converter.timestamp(macLocal: seconds)?.seconds
            if expected != actual, failures.count < 20, !differs(at: actual), !differs(at: expected) {
                failures.append("\(zoneName) \(seconds): \(String(describing: actual)), expected \(String(describing: expected))")
            }
        }
        return (failures, times.count)
    }

    /// A Mac date reads as `Calendar` reads it, times a transition skips or repeats included: ZIP's rule.
    @Test(arguments: zones.filter(isComparable)) func macDatesMatchCalendar(zoneName: String) throws {
        let failures = try Self.macMismatches(in: zoneName).failures
        #expect(failures == [])
    }

    @Test(.bulk) func everyZoneMacDatesMatchCalendar() throws {
        var compared = 0
        for name in TimeZone.knownTimeZoneIdentifiers where Self.isComparable(name) {
            let (failures, count) = try Self.macMismatches(in: name)
            compared += count
            #expect(failures == [])
        }
        #expect(compared > 100_000, "\(compared) dates compared")
    }

    /// Against `mktime`, which read them before 2026-12-25, in the process's zone: the same but in the hours a transition
    /// skips or repeats, where it takes the first or second of a repeated hour's times (this always the first). To the end of 2037: past
    /// the zones' tables, `mktime` gets Nuuk's rule wrong.
    @Test func macDatesMatchMktimeButInAmbiguousHours() {
        var converter = LocalTimeConverter()
        var times = Self.macTransitionTimes(.current).filter { !$0.isAmbiguous }.map(\.seconds)
        times += stride(from: 1, to: UInt32.max - 1_000_000, by: 1_000_003).map(\.self)
        let ambiguous = Set(Self.macTransitionTimes(.current).filter(\.isAmbiguous).map(\.seconds))
        var failures: [String] = []
        for seconds in times where !ambiguous.contains(seconds) && seconds < 4_228_761_600 {
            var wall = time_t(Int64(seconds) - Timestamp.macEpochOffset)
            var fields = tm()
            gmtime_r(&wall, &fields)
            fields.tm_isdst = -1
            let expected = Int64(mktime(&fields)), actual = converter.timestamp(macLocal: seconds)?.seconds
            if actual != expected { failures.append("\(seconds): \(String(describing: actual)), mktime's \(expected)") }
            #expect(Timestamp(macLocal: seconds)?.seconds == actual)
        }
        #expect(failures == [])
        #expect(converter.timestamp(macLocal: 0) == nil && Timestamp(macLocal: 0) == nil)
    }

    /// The hours that differ, by name: New York's repeated 01:30 is its first, daylight saving's; its skipped 02:30 reads with
    /// standard time.
    @Test func macDatesInAmbiguousHours() throws {
        var newYork = try #require(LocalTimeConverter(timeZoneIdentifier: "America/New_York"))
        for (year, month, day, hour, offset) in [(2022, 11, 6, 1, -4), (2023, 3, 12, 2, -5), (2022, 11, 6, 2, -5), (2023, 3, 12, 3, -4), (1995, 10, 29, 1, -4)] {
            let wall = try UTCDateTime(year: year, month: month, day: day, hour: hour, minute: 30, second: 0).secondsSince1970
            #expect(newYork.timestamp(macLocal: UInt32(wall + Timestamp.macEpochOffset))?.seconds == wall - Int64(offset) * 3600)
        }
    }

    /// Instants every ~4 months, 1970–2096: where two zones' offsets are compared.
    static let instants = stride(from: Int64(0), to: 4_000_000_000, by: 10_000_000).map(\.self)

    /// The mismatches between ours and Foundation's for a name: one knows it and the other doesn't, or their offsets
    /// differ.
    static func identifierMismatch(_ name: String, every step: Int = 1) -> String? {
        let ours = TimeZoneRules(identifier: name)
        let theirs = TimeZone(identifier: name)
        guard let ours, let theirs else { return (ours == nil) == (theirs == nil) ? nil : "\(name): ours \(ours != nil), Foundation's \(theirs != nil)" }
        for instant in stride(from: 0, to: instants.count, by: step).lazy.map({ instants[$0] }) where ours.offset(atSecondsSince1970: instant) != theirs.secondsFromGMT(for: Date(timeIntervalSince1970: Double(instant))) {
            return "\(name): offsets differ at \(instant)"
        }
        return nil
    }

    /// Names that `GMT`/`UTC` offsets are made of, generated: every body up to five characters of digits and
    /// punctuation. Leaves out the ones Foundation's parser traps on (a minute's first character below "0" after
    /// punctuation: its `UInt8` arithmetic).
    static var offsetNames: [String] {
        let alphabet = Array("0159:.")
        var bodies = [""]
        var level = [""]
        for _ in 0..<5 {
            level = level.flatMap { prefix in alphabet.map { prefix + String($0) } }
            bodies += level
        }
        var names = ["GMT", "UTC", "GMT+", "UTC-", "GMTX", "gmt+5", "GMT+5a", "UTC−5"]
        for prefix in ["GMT", "UTC"] {
            for sign in ["+", "-"] {
                for body in bodies {
                    let name = prefix + sign + body
                    let bytes = Array(name.utf8)
                    // Foundation traps on a minute's first character below "0" after punctuation.
                    if bytes.count == 9, bytes[6] == UInt8(ascii: ":") || bytes[6] == UInt8(ascii: "."), bytes[7] < 0x30 { continue }
                    names.append(name)
                }
            }
        }
        return names
    }

    /// Every zone file Foundation knows by name, the same names in other cases, offsets, and names that aren't zones
    /// (or reach outside the zone directory): known to us exactly when Foundation knows them, with its offsets. (The zone
    /// files only where Foundation reads them too; everywhere, ``zonesByIdentifierMatchTheSystem()``.)
    ///
    /// Of the names made of offsets, and of the instants, some: all of them in ``everyIdentifierMatchesFoundation()``.
    @Test func zonesByIdentifierMatchFoundation() {
        let offsets = Self.offsetNames
        Self.compareIdentifiers(offsets.indices.filter { offsets[$0].utf8.count < 7 || $0 % 23 == 0 }.map { offsets[$0] }, everyInstant: 9)
        #expect(DOSTimeConverter(timeZoneIdentifier: "Nowhere/Invalid") == nil)
    }

    @Test(.bulk) func everyIdentifierMatchesFoundation() {
        #expect(Self.offsetNames.count > 10_000)
        Self.compareIdentifiers(Self.offsetNames, everyInstant: 1)
    }

    static func compareIdentifiers(_ offsets: [String], everyInstant step: Int) {
        var names = foundationReadsSystemZones ? TimeZone.knownTimeZoneIdentifiers + ["localtime"] : []
        names += ["posixrules", "+VERSION", "zone.tab"]
        names += ["america/new_york", "AMERICA/New_York", "America/new_york", "us/Eastern", "utc", "Gmt", "est"]
        names += ["", "Nowhere/Invalid", "../zoneinfo/UTC", "America/../UTC", "./UTC", "America//New_York", "/etc/localtime", "America/", "/usr/share/zoneinfo/Asia/Tokyo"]
        let mismatches = (names + offsets).compactMap { identifierMismatch($0, every: step) }
        #expect(mismatches == [])
    }

    /// Where Foundation has zones of its own: every one it knows by name, against the C library's `localtime_r`, which
    /// reads the system's files as we do: known to us when it has a file, with its offsets. In a process of its own: `TZ`
    /// is the process's. (Not on Darwin, whose C library is an hour off after 2037 in Greenland, where Foundation and
    /// we agree: those zones' rules change at a negative hour.)
    @Test(.enabled(if: !foundationReadsSystemZones, "Foundation reads the system's zones here: zonesByIdentifierMatchFoundation compares them"))
    func zonesByIdentifierMatchTheSystem() async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            var compared = 0
            for name in TimeZone.knownTimeZoneIdentifiers {
                let isInstalled = FileManager.default.fileExists(atPath: "/usr/share/zoneinfo/\(name)")
                guard let rules = TimeZoneRules(identifier: name) else {
                    if isInstalled { print("mismatch: \(name) isn't known") }
                    continue
                }
                if !isInstalled { print("mismatch: \(name) has no file") }
                compared += 1
                setenv("TZ", ":\(name)", 1)
                tzset()
                for instant in DatesTests.instants {
                    var seconds = time_t(instant), fields = tm()
                    localtime_r(&seconds, &fields)
                    guard fields.tm_gmtoff != rules.offset(atSecondsSince1970: instant) else { continue }
                    print("mismatch: \(name) at \(instant): \(rules.offset(atSecondsSince1970: instant)), the system's \(fields.tm_gmtoff)")
                    break
                }
            }
            if compared < 300 { print("mismatch: only \(compared) zones compared") }
            fflush(nil)
        }
        #expect(Self.mismatchLines(result.standardOutputContent) == [])
    }

    /// The `mismatch: …` lines an exit test printed (the testing library's own output may be among them).
    static func mismatchLines(_ output: [UInt8]) -> [String] {
        String(decoding: output, as: UTF8.self).split(separator: "\n").filter { $0.contains("mismatch: ") }.map(String.init)
    }

    @Test func abbreviationsMatchFoundation() {
        #expect(TimeZoneNames.abbreviations == TimeZone.abbreviationDictionary)
    }

    /// The process's zone as Foundation chooses it (`TZ` unset in tests: `/etc/localtime`).
    @Test func currentMatchesFoundation() throws {
        let rules = TimeZoneRules.current
        let zone = TimeZone.current
        for year in stride(from: 1980, through: 2100, by: 3) {
            for month in [1, 4, 7, 10] {
                let seconds = try UTCDateTime(year: year, month: month, day: 1, hour: 0, minute: 0, second: 0).secondsSince1970
                #expect(rules.offset(atSecondsSince1970: seconds) == zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(seconds))))
            }
        }
    }

    /// `TZFILE` and `TZ` set (in a process of their own: the environment is the process's), against Foundation's
    /// `TimeZone.current` under the same values: zones, abbreviations (`EST` is New York), offsets, case, values
    /// Foundation ignores (an unknown name, a POSIX rule, a path), `TZFILE` before `TZ`, and the cache replaced as they
    /// change.
    @Test func currentFollowsTZLikeFoundation() async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            func compare(_ label: String) {
                NSTimeZone.resetSystemTimeZone()
                let ours = TimeZoneRules.current
                let theirs = TimeZone.current
                if let instant = DatesTests.instants.first(where: {
                    ours.offset(atSecondsSince1970: $0) != theirs.secondsFromGMT(for: Date(timeIntervalSince1970: Double($0)))
                }) {
                    print("mismatch: \(label): Foundation's \(theirs.identifier) differs at \(instant)")
                }
            }
            compare("unset")
            let values = [
                "Australia/Lord_Howe", "Asia/Kolkata", "EST", "CET", "WET", "HST", "MST", "PST", "CST", "JST", "IST", "BST",
                "GMT+5", "UTC+3", "GMT-3", "GMT+0530", "GMT", "UTC", "Etc/GMT+5", "US/Eastern", "america/new_york",
                "posixrules", "Nowhere/Invalid", "EST5EDT4,M3.2.0,M11.1.0", "/usr/share/zoneinfo/Asia/Tokyo", "../UTC", "",
            ]
            // Names Foundation's own copy knows and Linux distributions no longer install by themselves
            // (`tzdata-legacy`): left out there.
            let isComparable = { (value: String) in DatesTests.foundationReadsSystemZones || value != "US/Eastern" }
            for value in values where isComparable(value) {
                setenv("TZ", value, 1)
                compare("TZ=\(value)")
            }
            setenv("TZ", "Asia/Tokyo", 1)
            // `EST`: the file here, not the abbreviation, and one of those.
            for value in ["America/St_Johns", "EST", "GMT+2", "Nowhere/Invalid"] where DatesTests.foundationReadsSystemZones || value != "EST" {
                setenv("TZFILE", value, 1)
                compare("TZFILE=\(value) TZ=Asia/Tokyo")
            }
            unsetenv("TZFILE")
            unsetenv("TZ")
            compare("unset again")
            // Forgotten and read again: the same zone. (The system's change notification isn't posted here: posting
            // it resets every process's zone on the machine.)
            TimeZoneRules.resetCurrent()
            compare("after a reset")
            fflush(nil)
        }
        #expect(Self.mismatchLines(result.standardOutputContent) == [])
    }
}

/// Disk's helpers for formats' errors and scheduling.
@Suite struct FormatHelpersTests {
    enum Failure: DiskFailing {
        case cancelled
        case disk(DiskError)
        case damaged(Int)
    }

    @Test func diskFailing() {
        #expect(Failure(DiskError.cancelled) == .cancelled)
        #expect(Failure(DiskError.stopped) == .disk(.stopped))
        #expect(Failure.cancelled.isCancellation)
        #expect(Failure.disk(.cancelled).isCancellation)
        #expect(!Failure.disk(.stopped).isCancellation)
        #expect(!Failure.damaged(1).isCancellation)
    }

    /// What ends an extraction that records failures: a cancellation, whoever says it, and Disk having stopped.
    @Test func whatStopsAnExtraction() {
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        for error in [.cancelled, .disk(.cancelled), .disk(.stopped)] as [Failure] {
            #expect(settings.stops(for: error), "\(error)")
        }
        for error in [.damaged(1), .disk(.exists("a"))] as [Failure] {
            #expect(!settings.stops(for: error), "\(error)")
        }
        settings.stopsOnFirstFailure = true
        #expect(settings.stops(for: Failure.damaged(1)) && settings.stops(for: Failure.disk(.exists("a"))))
    }

    @Test func sentences() {
        #expect(DiskError.exists("a/b").sentence == "Already exists: a/b.")
        #expect(DiskError.unsafePath("").sentence == "Unsafe path: .")
    }

    @Test func scheduling() {
        var settings = ExtractionSettings()
        settings.writers = 8
        settings.fileSystemWidth = 6
        var small = ExpectedWork()
        small.addEntry(fileBytes: 10)
        small.addEntry(fileBytes: 10)
        let two = settings.scheduled(for: small)
        #expect(two.writers == 2 && two.fileSystemWidth == 2 && two.expectedWork?.entries == 2)
        var large = ExpectedWork()
        large.addEntry(fileBytes: .max)
        large.addEntry(fileBytes: .max)
        let saturated = settings.scheduled(for: large)
        #expect(saturated.writers == 8 && saturated.fileSystemWidth == 6)
        #expect(settings.scheduled(for: nil).writers == 8)
        // A format's cap comes before Disk's rule, and the width follows it; a cap below one counts as one.
        let capped = settings.scheduled(for: large, maximumWriters: 3)
        #expect(capped.writers == 3 && capped.fileSystemWidth == 3)
        let cappedSmall = settings.scheduled(for: small, maximumWriters: 4)
        #expect(cappedSmall.writers == 2 && cappedSmall.fileSystemWidth == 2)
        let none = settings.scheduled(for: nil, maximumWriters: 0)
        #expect(none.writers == 1 && none.fileSystemWidth == 1)
        settings.writers = 0
        settings.fileSystemWidth = 0
        let one = settings.scheduled(for: ExpectedWork())
        #expect(one.writers == 1 && one.fileSystemWidth == 1)
    }

    @Test func entryFailures() {
        var report = ExtractionReport<Failure>()
        report.failures = [
            EntryFailure(path: "a", tag: 0, error: .disk(.cancelled)),
            EntryFailure(path: "b", tag: -1, error: .disk(.stopped)),
            EntryFailure(path: "c", tag: 2, error: .source(.damaged(2))),
            EntryFailure(path: "d", tag: 3, error: .source(.damaged(3))),
            EntryFailure(path: "e", tag: 1, error: .disk(.exists("e"))),
        ]
        let mapped = report.entryFailures(count: 3) { index, path, error in
            index == 1 ? nil : "\(index) \(path.string) \(error)"
        }
        #expect(mapped == ["0 a cancelled", "2 c damaged(2)"])
    }

    @Test func unixModes() {
        let link: UInt32 = 0o120755
        #expect(UnixMode.type(link) == UnixMode.symbolicLink)
        #expect(UnixMode.type(0o040700) == UnixMode.directory)
        #expect(UnixMode.type(0o104755) == UnixMode.regular)
        #expect(UnixMode.permissionBits(0o104755) == 0o4755)
        #expect(UnixMode.permissionBits(0o104755) & UnixMode.permissions == 0o755)
    }
}
