import Bytes
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// `TimeZoneRules` against Foundation (the reference): UTC offsets against `TimeZone.secondsFromGMT(for:)`, wall-clock
/// times against `Calendar.date(from:)` around every transition, from the system's TZif files.
@Suite struct TimeZoneRulesTests {
    /// DST in both hemispheres, Lord Howe's 30 minutes, Dublin's negative DST, offset changes that aren't DST (Samoa
    /// skipped 2011-12-30; Moscow 2011 and 2014), Casablanca's Ramadan changes, offsets off the hour, none at all.
    static let zones = [
        "America/New_York", "America/Detroit", "Europe/London", "Europe/Dublin", "Australia/Lord_Howe", "Pacific/Apia",
        "Europe/Moscow", "Africa/Casablanca", "America/Santiago", "America/St_Johns", "Asia/Kolkata", "Asia/Tokyo", "UTC",
        // Footer times below zero (`M3.5.0/-1`) and past a day (`M3.4.4/50`): libc's `localtime` gets Nuuk wrong
        // after 2037; Foundation doesn't.
        "America/Nuuk", "Asia/Gaza",
    ]

    static let zoneDirectory = "/usr/share/zoneinfo"

    /// Where to stop comparing `name`: Foundation reads its own copy of the time zone database (ICU\x27s on Linux), so a
    /// zone whose rules a newer system release changed can only be compared before the change.
    static func comparisonEnd(_ name: String) -> Int64 {
        #if os(Linux)
        // Morocco stopped its Ramadan changes in 2026 (tzdata 2026f).
        if name == "Africa/Casablanca",
           let data = FileManager.default.contents(atPath: "\(zoneDirectory)/tzdata.zi"),
           !data.starts(with: "# version \(TimeZone.timeZoneDataVersion)\n".utf8) {
            return 1_767_225_600 // 2026-01-01
        }
        #endif
        return 4_354_819_200 // 2108-01-01
    }

    static func rules(_ name: String) throws -> TimeZoneRules {
        let bytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: "\(zoneDirectory)/\(name)")))
        return try TimeZoneRules(tzif: bytes.span.bytes)
    }

    static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Foundation's transitions from `from` through `to` (UTC seconds).
    static func transitions(_ zone: TimeZone, from: Int64, to: Int64) -> [Int64] {
        var times: [Int64] = []
        var date = Date(timeIntervalSince1970: Double(from))
        while let next = zone.nextDaylightSavingTimeTransition(after: date), next.timeIntervalSince1970 < Double(to) {
            times.append(Int64(next.timeIntervalSince1970.rounded(.down)))
            date = next
        }
        return times
    }

    /// Every mismatch over `instants` (UTC offsets) and over the wall times every `step` seconds through the days
    /// around each of `transitions`.
    static func mismatches(_ name: String, instants: [Int64], transitions: [Int64], step: Int64) throws -> [String] {
        let zone = try #require(TimeZone(identifier: name))
        let rules = try Self.rules(name)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let utc = utcCalendar()
        var failures: [String] = []
        for instant in instants + transitions.flatMap({ [$0 - 1, $0, $0 + 1] }) {
            let expected = zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(instant)))
            let actual = rules.offset(atSecondsSince1970: instant)
            if expected != actual { failures.append("\(name) offset at \(instant): \(actual), expected \(expected)") }
        }
        for transition in transitions {
            let base = (transition / 86_400 - 1) * 86_400
            for local in stride(from: base, to: base + 3 * 86_400, by: Int(step)) {
                let fields = utc.dateComponents(
                    [.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: Double(local))
                )
                guard let date = calendar.date(from: fields) else { continue }
                let expected = Int64(date.timeIntervalSince1970)
                let actual = rules.secondsSince1970(local: local)
                let period = rules.period(containingLocal: local)
                if expected != actual {
                    failures.append("\(name) local \(local) (\(fields)): \(actual), expected \(expected)")
                } else if !period.local.contains(local) || local - Int64(period.offset) != actual {
                    failures.append("\(name) local \(local): period \(period) doesn't hold it")
                }
            }
        }
        return failures
    }

    /// Transitions 1970–2107 (the table's and, after 2037, the footer rule's), instants every 30 days and at random.
    @Test(arguments: zones)
    func matchesFoundation(name: String) throws {
        let zone = try #require(TimeZone(identifier: name))
        let end = Self.comparisonEnd(name)
        var random = SplitMix64(seed: 0x7A1F)
        let instants = Array(stride(from: Int64(-2_208_988_800), to: end, by: 30 * 86_400))
            + (0..<500).map { _ in Int64(random.next() % UInt64(end + 2_208_988_800)) - 2_208_988_800 }
        let transitions = Self.transitions(zone, from: 0, to: end)
        #expect(try Self.mismatches(name, instants: instants, transitions: transitions, step: 900) == [])
    }

    /// Each period answers for every local time in it: a time drawn from one reads with the period's offset.
    @Test func periodsAreConsistent() throws {
        let rules = try Self.rules("America/New_York")
        var random = SplitMix64(seed: 0x9E21)
        for _ in 0..<2_000 {
            let local = Int64(random.next() % 4_354_819_200)
            let period = rules.period(containingLocal: local)
            #expect(period.local.contains(local))
            for probe in [period.local.lowerBound, period.local.upperBound - 1, local] where probe > .min && probe < .max {
                #expect(rules.period(containingLocal: probe).offset == period.offset, "\(probe) in \(period)")
            }
        }
    }

    /// Calendar's reading of a local time, by brute force over `offset(atSecondsSince1970:)`: of the offsets in effect
    /// within a day and a bit, those that read the local time back; the earliest such moment (an overlap's first
    /// occurrence), or in a gap the smaller offset (the one before clocks went forward).
    static func bruteForceOffset(_ rules: TimeZoneRules, local: Int64) -> Int {
        let offsets = Set(stride(from: Int64(-93_600), through: 93_600, by: 900).map { rules.offset(atSecondsSince1970: local &- $0) })
        let readings = offsets.filter { rules.offset(atSecondsSince1970: local &- Int64($0)) == $0 }
        return readings.max() ?? offsets.min()!
    }

    /// Periods agree with offsets, for rules whose start and end swap order between years (two changes in a row to
    /// one offset), extended transition times, both hemispheres, and real files.
    @Test(arguments: [
        "<A>6<B>5,M12.5.3,353/137", "<A>6<B>5,J60/100,J59", "EST5EDT,M3.2.0,M11.1.0", "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0",
        "<-02>2<-01>,M3.5.0/-1,M10.5.0/0", "EET-2EEST,M3.4.4/50,M10.4.4/50", "<X>3<Y>,M2.5.0/-167,M2.5.6/167",
    ])
    func periodsAgreeWithOffsets(rule: String) throws {
        let rules = try TimeZoneRules(posixRule: Array(rule.utf8).span.bytes)
        var random = SplitMix64(seed: 0xA9EE)
        for _ in 0..<1_000 {
            let local = Int64(random.next() % 4_354_819_200)
            let period = rules.period(containingLocal: local)
            #expect(period.local.contains(local), "\(rule) \(local)")
            #expect(period.offset == Self.bruteForceOffset(rules, local: local), "\(rule) at local \(local) in \(period)")
        }
    }

    @Test(arguments: ["America/New_York", "Africa/Casablanca", "America/Nuuk", "Australia/Lord_Howe"])
    func filePeriodsAgreeWithOffsets(name: String) throws {
        let rules = try Self.rules(name)
        var random = SplitMix64(seed: 0xF11E)
        for _ in 0..<1_000 {
            let local = Int64(random.next() % 6_000_000_000) - 1_000_000_000
            #expect(rules.period(containingLocal: local).offset == Self.bruteForceOffset(rules, local: local), "\(name) at local \(local)")
        }
    }

    /// Times at the ends of `Int64` and around the ±2⁶⁰ the rules are computed within: no trap, and a period holds its
    /// own local time (`Int64.max` aside: no range holds it).
    @Test func extremeTimes() throws {
        let zones = try [
            Self.rules("America/New_York"), Self.rules("Australia/Lord_Howe"),
            TimeZoneRules(posixRule: Array("EST5EDT,M3.2.0,M11.1.0".utf8).span.bytes),
            TimeZoneRules(posixRule: Array("JST-9".utf8).span.bytes), .utc, TimeZoneRules(fixedOffset: -3_600),
        ]
        let limit = Int64(1) << 60
        for zone in zones {
            for time in [Int64.min, .min + 1, -limit - 1, -limit, -1, 0, limit, limit + 1, .max - 1, .max] {
                let offset = zone.offset(atSecondsSince1970: time)
                #expect(abs(offset) < 93_600)
                let period = zone.period(containingLocal: time)
                #expect(time == .max || period.local.contains(time), "\(time) in \(period)")
                _ = zone.secondsSince1970(local: time)
            }
        }
    }

    @Test func fixedOffsets() {
        let zone = TimeZoneRules(fixedOffset: 19_800)
        #expect(zone.offset(atSecondsSince1970: 1_700_000_000) == 19_800)
        #expect(zone.secondsSince1970(local: 1_700_019_800) == 1_700_000_000)
        #expect(zone.period(containingLocal: 0) == TimeZoneRules.LocalPeriod(local: Int64.min..<Int64.max, offset: 19_800))
    }

    @Test func utcIsZero() {
        #expect(TimeZoneRules.utc.offset(atSecondsSince1970: 1_700_000_000) == 0)
        #expect(TimeZoneRules.utc.secondsSince1970(local: 1_700_000_000) == 1_700_000_000)
    }

    /// POSIX rules alone, against the same zones' files after 2037 (where the files' own footers decide).
    @Test(arguments: [
        ("America/New_York", "EST5EDT,M3.2.0,M11.1.0"), ("Europe/Dublin", "IST-1GMT0,M10.5.0,M3.5.0/1"),
        ("Australia/Lord_Howe", "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0"), ("America/Santiago", "<-04>4<-03>,M9.1.6/24,M4.1.6/24"),
        ("Asia/Tokyo", "JST-9"), ("America/St_Johns", "NST3:30NDT,M3.2.0,M11.1.0"),
    ])
    func posixRulesMatchFiles(name: String, rule: String) throws {
        let alone = try TimeZoneRules(posixRule: Array(rule.utf8).span.bytes)
        let file = try Self.rules(name)
        var random = SplitMix64(seed: 0x2038)
        for _ in 0..<2_000 {
            let instant = Int64(2_208_988_800) + Int64(random.next() % 2_000_000_000) // 2040 onwards.
            #expect(alone.offset(atSecondsSince1970: instant) == file.offset(atSecondsSince1970: instant), "\(rule) at \(instant)")
            #expect(alone.secondsSince1970(local: instant) == file.secondsSince1970(local: instant), "\(rule) local \(instant)")
        }
    }

    /// Daylight saving time all year (RFC 8536's example, `0/0,J365/25`): each year's end meets the next year's start at
    /// the same instant, a change of no width.
    @Test func daylightSavingAllYear() throws {
        let text = Array("EST5EDT,0/0,J365/25".utf8)
        let rules = try TimeZoneRules(posixRule: text.span.bytes)
        var random = SplitMix64(seed: 0x365)
        for _ in 0..<2_000 {
            let instant = Int64(random.next() % 4_000_000_000)
            #expect(rules.offset(atSecondsSince1970: instant) == -4 * 3600, "at \(instant)")
            #expect(rules.secondsSince1970(local: instant) == instant + 4 * 3600, "local \(instant)")
        }
    }

    /// Strings that aren't rules.
    @Test(arguments: ["", "5", "EST", "EST5EDT,M3.2.0", "EST5EDT,M13.2.0,M11.1.0", "EST5EDT,M3.6.0,M11.1.0",
                      "EST5EDT,M3.2.7,M11.1.0", "EST25", "<EST5", "<>5", "EST5EDT,J0,J365", "EST5EDT,366,0", "EST5EDT,M3.2.0/168,M11.1.0",
                      "EST5EDT,M3.2.0,M11.1.0x"])
    func rejectsMalformedRules(rule: String) {
        let text = Array(rule.utf8)
        #expect(throws: BytesError.self) { _ = try TimeZoneRules(posixRule: text.span.bytes) }
    }

    /// A file cut anywhere before its footer's end fails cleanly; damaged counts, types, and order are refused.
    @Test func rejectsDamagedFiles() throws {
        let bytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: "\(Self.zoneDirectory)/America/New_York")))
        for cut in 0..<bytes.count - 1 {
            let prefix = Array(bytes[..<cut])
            #expect(throws: BytesError.self, "cut \(cut)") { _ = try TimeZoneRules(tzif: prefix.span.bytes) }
        }
        _ = try TimeZoneRules(tzif: bytes.span.bytes)
        var wrongMagic = bytes
        wrongMagic[0] = UInt8(ascii: "X")
        #expect(throws: BytesError.mismatch) { _ = try TimeZoneRules(tzif: wrongMagic.span.bytes) }
        // The 64-bit header starts after the version 1 data; its type count is at 36 bytes into it.
        let v1 = Self.dataSize(bytes, at: 0, timeSize: 4)
        var noTypes = bytes
        for index in 0..<4 { noTypes[v1 + 36 + index] = 0 }
        #expect(throws: BytesError.self) { _ = try TimeZoneRules(tzif: noTypes.span.bytes) }
        // The first transition's type index, past the types.
        let times = Int(Self.count(bytes, at: v1 + 32))
        var badType = bytes
        badType[v1 + 44 + times * 8] = 0xFF
        #expect(throws: BytesError.invalidValue) { _ = try TimeZoneRules(tzif: badType.span.bytes) }
        // Two transitions swapped.
        var unsorted = bytes
        for index in 0..<8 { unsorted.swapAt(v1 + 44 + index, v1 + 52 + index) }
        #expect(throws: BytesError.invalidValue) { _ = try TimeZoneRules(tzif: unsorted.span.bytes) }
        // A count far past the data.
        var huge = bytes
        for index in 0..<4 { huge[v1 + 32 + index] = 0x7F }
        #expect(throws: BytesError.self) { _ = try TimeZoneRules(tzif: huge.span.bytes) }
    }

    /// Mutated zone files and rules: none traps, and what parses answers (`fuzz`).
    @Test func mutatedInputs() throws {
        let result = try Self.fuzz(rounds: 20_000, seed: 0x7A1F)
        #expect(result.failures == [])
        // About 9% parse: enough for the answers to be exercised, and the rest exercise the checks.
        #expect(result.parsed > 1_000 && result.parsed < 18_000, "\(result.parsed) parsed")
    }

    /// Zone files and POSIX rules with one to four random mutations each (a bit flipped, a byte replaced by one that
    /// matters to the grammar, inserted, deleted, or the input cut), parsed; whatever parses is asked offsets and
    /// periods at the ends of `Int64`, around 1970, and at random times. A trap fails the run (the test process
    /// stops); a period that doesn't hold the time it was asked about is a failure listed.
    static func fuzz(rounds: Int, seed: UInt64) throws -> (parsed: Int, failures: [String]) {
        let files = try ["America/New_York", "Australia/Lord_Howe", "Africa/Casablanca", "Europe/Dublin", "America/Nuuk", "Asia/Tokyo"].map {
            try [UInt8](Data(contentsOf: URL(fileURLWithPath: "\(zoneDirectory)/\($0)")))
        }
        let rules = [
            "EST5EDT,M3.2.0,M11.1.0", "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0", "IST-1GMT0,M10.5.0,M3.5.0/1",
            "<-02>2<-01>,M3.5.0/-1,M10.5.0/0", "<A>6<B>5,J60/100,J59", "EST5EDT,0/0,J365/25", "<X>3<Y>,M2.5.0/-167,M2.5.6/167",
        ].map { Array($0.utf8) }
        let grammar = Array("0123456789+-:,./<>MJEST".utf8) + [0, 0x7F, 0x80, 0xFF]
        var random = SplitMix64(seed: seed)
        func below(_ bound: Int) -> Int { Int(random.next() % UInt64(bound)) }
        var parsed = 0
        var failures: [String] = []
        for round in 0..<rounds {
            let isFile = round.isMultiple(of: 2)
            var bytes = isFile ? files[below(files.count)] : rules[below(rules.count)]
            for _ in 0...below(4) where !bytes.isEmpty {
                let at = below(bytes.count)
                switch below(5) {
                case 0: bytes[at] ^= UInt8(1) << UInt8(below(8))
                case 1: bytes[at] = isFile && below(2) == 0 ? [0, 0xFF, 0x7F, 0x80][below(4)] : grammar[below(grammar.count)]
                case 2: bytes.insert(grammar[below(grammar.count)], at: at)
                case 3: bytes.remove(at: at)
                default: bytes.removeLast(below(bytes.count) / 4 + 1)
                }
            }
            let result = isFile ? try? TimeZoneRules(tzif: bytes.span.bytes) : try? TimeZoneRules(posixRule: bytes.span.bytes)
            guard let zone = result else { continue }
            parsed += 1
            var times: [Int64] = [.min, .max, .min + 1, .max - 1, 0, -1, 1 << 40, -(1 << 40)]
            for _ in 0..<8 {
                times.append(Int64(truncatingIfNeeded: random.next()) >> Int64(below(40)))
            }
            for time in times {
                _ = zone.offset(atSecondsSince1970: time)
                _ = zone.secondsSince1970(local: time)
                let period = zone.period(containingLocal: time)
                // Periods hold every time but `Int64.max` (a range's end is excluded).
                if time != .max, !period.local.contains(time) {
                    failures.append("round \(round): \(time) outside its period \(period.local)")
                }
            }
        }
        return (parsed, failures)
    }

    static func count(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// The header and data of the block at `offset`.
    static func dataSize(_ bytes: [UInt8], at offset: Int, timeSize: Int) -> Int {
        let counts = (0..<6).map { Int(count(bytes, at: offset + 20 + $0 * 4)) }
        return 44 + counts[3] * (timeSize + 1) + counts[4] * 6 + counts[5] + counts[2] * (timeSize + 4) + counts[1] + counts[0]
    }
}

/// Every zone the system knows.
@Suite(.bulk) struct TimeZoneRulesBulkTests {
    @Test func everyZoneMatchesFoundation() throws {
        let end = Int64(4_354_819_200)
        var failures: [String] = []
        for name in TimeZone.knownTimeZoneIdentifiers
            where FileManager.default.fileExists(atPath: "\(TimeZoneRulesTests.zoneDirectory)/\(name)") {
            guard let zone = TimeZone(identifier: name) else { continue }
            let instants = Array(stride(from: Int64(-2_208_988_800), to: end, by: 7 * 86_400))
            let transitions = TimeZoneRulesTests.transitions(zone, from: -2_208_988_800, to: end)
            failures += try TimeZoneRulesTests.mismatches(name, instants: instants, transitions: transitions, step: 1800)
        }
        #expect(failures.prefix(50) == [], "\(failures.count) mismatches")
    }

    /// The fast test's fuzz, 50 times longer, with another seed.
    @Test func mutatedInputs() throws {
        let result = try TimeZoneRulesTests.fuzz(rounds: 1_000_000, seed: 0x5EED)
        #expect(result.failures.prefix(20) == [], "\(result.failures.count) failures")
        #expect(result.parsed > 50_000)
    }
}
