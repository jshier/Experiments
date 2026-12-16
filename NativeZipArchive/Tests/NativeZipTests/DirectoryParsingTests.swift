import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeZip
import Testing

/// MS-DOS times (`DOSTimeConverter`) against `Calendar`, which read them before 2026-12-06, and the directory's other
/// fields against the code they replaced.
@Suite(.diskLifetimes) struct DirectoryParsingTests {
    /// Time zones with DST (both hemispheres; Lord Howe's is 30 minutes), without, with offsets off the hour, and with
    /// offset changes that aren't DST (Samoa skipped 2011-12-30, a change of 24 hours; Moscow, 2011 and 2014).
    static let zones = [
        "America/New_York", "Europe/London", "Australia/Lord_Howe", "Pacific/Apia", "Asia/Tokyo", "America/Sao_Paulo",
        "Europe/Moscow", "Asia/Kolkata", "America/St_Johns", "UTC",
    ]

    static func dosDate(_ year: Int, _ month: Int, _ day: Int) -> UInt16 { UInt16(truncatingIfNeeded: (year - 1980) << 9 | month << 5 | day) }
    static func dosTime(_ hour: Int, _ minute: Int, _ second: Int) -> UInt16 { UInt16(truncatingIfNeeded: hour << 11 | minute << 5 | second / 2) }

    /// The conversion before 2026-12-06 (`ZipArchive.date(_:_:)`), its `Calendar.current` a Gregorian calendar in a given
    /// time zone; `nil` where it gave no date (none expected: `Calendar` normalizes fields out of range).
    static func reference(_ date: UInt16, _ time: UInt16, _ calendar: Calendar) -> Int64? {
        var components = DateComponents()
        components.year = 1980 + Int(date >> 9)
        components.month = Int(date >> 5 & 0xF)
        components.day = Int(date & 0x1F)
        components.hour = Int(time >> 11)
        components.minute = Int(time >> 5 & 0x3F)
        components.second = Int(time & 0x1F) * 2
        // Whole seconds: exact in a `Double`.
        return calendar.date(from: components).map { Int64($0.timeIntervalSince1970) }
    }

    static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// Fields out of range (which `Calendar` normalizes), leap days, the format's first and last days.
    static let edgeDates: [UInt16] = [
        0x0000, dosDate(1980, 1, 1), dosDate(2107, 12, 31), dosDate(2000, 0, 1), dosDate(2000, 13, 1), dosDate(2000, 15, 1),
        dosDate(2000, 15, 31), dosDate(2001, 5, 0), dosDate(2024, 2, 29), dosDate(2023, 2, 29), dosDate(2100, 2, 29),
        dosDate(2000, 2, 29), dosDate(2023, 2, 31), dosDate(2023, 4, 31), dosDate(2023, 12, 31),
    ]
    static let edgeTimes: [UInt16] = [
        0, dosTime(23, 59, 58), dosTime(24, 0, 0), dosTime(31, 0, 0), dosTime(12, 60, 0), dosTime(12, 63, 0),
        dosTime(12, 0, 58), dosTime(12, 0, 60), dosTime(12, 0, 62), dosTime(2, 30, 0), dosTime(1, 30, 0), 0xFFFF,
    ]

    /// Wall times every `step` minutes over the local days before, of, and after each of the zone's transitions in
    /// `years`: DST gaps and overlaps, and the stretches' margins around them.
    static func transitionTimes(_ zone: TimeZone, years: ClosedRange<Int>, step: Int) -> [(UInt16, UInt16)] {
        let local = calendar(zone)
        let utc = calendar(TimeZone(identifier: "UTC")!)
        var times: [(UInt16, UInt16)] = []
        var from = utc.date(from: DateComponents(year: years.lowerBound, month: 1, day: 1))!
        let end = utc.date(from: DateComponents(year: years.upperBound + 1, month: 1, day: 1))!
        while let transition = zone.nextDaylightSavingTimeTransition(after: from), transition < end {
            from = transition
            let day = local.dateComponents([.year, .month, .day], from: transition)
            let midnight = utc.date(from: day)!
            for dayOffset in -1...1 {
                let civil = utc.dateComponents([.year, .month, .day], from: midnight.addingTimeInterval(Double(dayOffset) * 86400))
                for minute in stride(from: 0, to: 1440, by: step) {
                    times.append((dosDate(civil.year!, civil.month!, civil.day!), dosTime(minute / 60, minute % 60, 0)))
                }
            }
        }
        return times
    }

    /// The converter's results for `times` in order (one converter: what it learns carries over) against the reference;
    /// the mismatches.
    static func mismatches(_ times: [(UInt16, UInt16)], in zone: TimeZone) -> [String] {
        let calendar = calendar(zone)
        guard var converter = DOSTimeConverter(timeZoneIdentifier: zone.identifier) else { return ["\(zone.identifier): no converter"] }
        var failures: [String] = []
        for (date, time) in times {
            let expected = reference(date, time, calendar)
            let actual = converter.time(dosDate: date, dosTime: time)
            if expected != actual {
                failures.append(
                    "\(zone.identifier) date \(String(date, radix: 16)) time \(String(time, radix: 16)): \(actual), expected \(String(describing: expected))"
                )
            }
        }
        return failures
    }

    /// Edge cases, transitions from 2008 through 2025 every 30 minutes (and again in another order), and random fields,
    /// in every zone.
    @Test(arguments: zones)
    func dosTimesMatchCalendar(zoneName: String) throws {
        let zone = try #require(TimeZone(identifier: zoneName))
        var times = Self.edgeDates.flatMap { date in Self.edgeTimes.map { (date, $0) } }
        let transitions = Self.transitionTimes(zone, years: 2008...2025, step: 30)
        times += transitions
        var random = SplitMix64(seed: 0x1980)
        times += (0..<2000).map { _ in
            let bits = random.next()
            return (UInt16(truncatingIfNeeded: bits), UInt16(truncatingIfNeeded: bits >> 16))
        }
        #expect(Self.mismatches(times, in: zone) == [])
        // Transitions in reverse: stretches learned from their ends first.
        #expect(Self.mismatches(transitions.reversed(), in: zone) == [])
    }

    /// The parser's times for entries without extended timestamps: the reference in the current time zone.
    @Test func entriesWithOnlyDOSTimes() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipDOSTimes")
        defer { temporary.remove() }
        let fields = Self.edgeDates.flatMap { date in Self.edgeTimes.map { (date, $0) } }
            + Self.transitionTimes(.current, years: 2020...2021, step: 120)
        let entries = fields.enumerated().map { index, field in
            HostileSizeTests.Entry(name: "f\(index)", data: [UInt8(truncatingIfNeeded: index)], dosTime: Int(field.1), dosDate: Int(field.0))
        }
        let archive = try ZipArchive(url: HostileSizeTests.archive(entries, in: temporary.url))
        let calendar = Self.calendar(.current)
        let expected = fields.map { Self.reference($0.0, $0.1, calendar) }
        let actual = archive.entries.map { Optional($0.modificationTime.seconds) }
        #expect(expected == actual)
        #expect(archive.entries.allSatisfy { $0.modificationTime.nanoseconds == 0 })
    }

    /// Names are kept as their bytes in the mapping: each entry's is its own, after extra fields of other lengths, with
    /// data before the archive or none.
    @Test func namesAreTheirOwnBytes() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipNames")
        defer { temporary.remove() }
        let names = (0..<40).map { index in "dir\(index % 3)/" + String(repeating: "é", count: index) + "-\(index).txt" }
        let entries = names.enumerated().map { index, name in
            HostileSizeTests.Entry(
                name: name, data: [UInt8(truncatingIfNeeded: index)],
                extra: HostileSizeTests.extraField(0x5455, [UInt8](repeating: 0, count: index % 5))
            )
        }
        for leading in [0, 777] {
            let archive = try ZipArchive(url: HostileSizeTests.archive(entries, leading: leading, in: temporary.url))
            #expect(archive.entries.map(\.path) == names)
            #expect(archive.entries.allSatisfy { $0.kind == .file })
        }
    }

    // MARK: Info-ZIP's Unix IDs

    /// A size byte, then that many little-endian bytes: `readSizedID` before 2026-12-06, over bytes. `.none` if the bytes
    /// run out (the parser then fails); the ID, or `nil` for one past `UInt32`, otherwise.
    static func oldSizedID(_ bytes: [UInt8], _ offset: inout Int) -> UInt32?? {
        guard offset < bytes.count else { return .none }
        let size = Int(bytes[offset])
        offset += 1
        guard bytes.count - offset >= size else { return .none }
        var value: UInt64 = 0
        for index in 0..<size {
            if index < 8 { value |= UInt64(bytes[offset + index]) << (8 * index) }
        }
        offset += size
        return .some(value <= UInt32.max ? UInt32(value) : nil)
    }

    /// The new Unix field's payload as the old parser read it: `nil` if it fails, else the two IDs.
    static func oldUnixField(_ payload: [UInt8]) -> (owner: UInt32?, group: UInt32?)? {
        guard let version = payload.first else { return nil }
        guard version == 1 else { return (nil, nil) }
        var offset = 1
        guard let owner = oldSizedID(payload, &offset), let group = oldSizedID(payload, &offset) else { return nil }
        return (owner, group)
    }

    /// IDs of every size from 0 to 10 bytes (values past `UInt32` from 5 bytes; nonzero bytes past the eighth, which the
    /// old parser ignored), each payload cut at every length: the parser's IDs, or its failure, are the old parser's.
    @Test func unixIDsMatchTheOldParser() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipUnixIDs")
        defer { temporary.remove() }
        var payloads: [[UInt8]] = [[2, 4, 0xE8, 0x03, 0, 0, 4, 0x14, 0, 0, 0]]
        for size in 0...10 {
            let small = (0..<size).map { $0 == 0 ? UInt8(0x2A) : 0 }
            let large = (0..<size).map { UInt8(0x11 &* ($0 + 1)) }
            payloads.append([1, UInt8(size)] + small + [4, 0xF5, 0x01, 0, 0])
            payloads.append([1, 4, 0xF5, 0x01, 0, 0, UInt8(size)] + large)
        }
        var entries: [HostileSizeTests.Entry] = []
        var expected: [(owner: UInt32?, group: UInt32?)?] = []
        for payload in payloads {
            for cut in 0...payload.count {
                let field = Array(payload[..<cut])
                entries.append(HostileSizeTests.Entry(name: "n", data: [0], extra: HostileSizeTests.extraField(0x7875, field)))
                expected.append(Self.oldUnixField(field))
            }
        }
        for (entry, expected) in zip(entries, expected) {
            let url = try HostileSizeTests.archive([entry], in: temporary.url)
            if let expected {
                let read = try #require(try ZipArchive(url: url).entries.first)
                #expect(read.ownerID == expected.owner && read.groupID == expected.group, "\(entry.extra)")
            } else {
                try #expect(throws: ZipError.truncated(HostileSizeTests.entryName(0, in: url)), "\(entry.extra)") { _ = try ZipArchive(url: url) }
            }
        }
    }

    /// Extra fields cut at every length: a field that isn't all there ends the list quietly (as Info-ZIP's does), the
    /// fields before it applied.
    @Test func incompleteExtraFieldsEndTheList() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipExtraFields")
        defer { temporary.remove() }
        // An extended timestamp (its flags: a modification time; 2023-11-14 22:13:20 UTC), then Info-ZIP's Unix IDs
        // (1000 and 20).
        var timestamp: [UInt8] = [1]
        timestamp.append(1_700_000_000, as: Byte4.self, .littleEndian)
        let unix: [UInt8] = [1, 4, 0xE8, 0x03, 0, 0, 4, 0x14, 0, 0, 0]
        let list = HostileSizeTests.extraField(0x5455, timestamp) + HostileSizeTests.extraField(0x7875, unix)
        for cut in 0...list.count {
            let entry = HostileSizeTests.Entry(name: "n", data: [0], extra: Array(list[..<cut]))
            let read = try #require(try ZipArchive(url: HostileSizeTests.archive([entry], in: temporary.url)).entries.first)
            // The timestamp field's 4-byte header and 5-byte payload are there; the Unix field's whole 15.
            let hasTime = cut >= 9
            let hasIDs = cut == list.count
            #expect((read.modificationTime == Timestamp(seconds: 1_700_000_000)) == hasTime, "cut \(cut)")
            #expect(read.ownerID == (hasIDs ? 1000 : nil) && read.groupID == (hasIDs ? 20 : nil), "cut \(cut)")
        }
    }

    /// An NTFS field's FILETIME (100 ns since 1601) converted exactly: 2023-11-14 22:13:20.1234568 UTC, whose count of
    /// ticks a `Double` can't hold (the conversion through one was 0.8 µs off). Its attribute cut at every length ends
    /// the attribute list quietly (the DOS time is used); a field too short for its 4 reserved bytes is damage.
    @Test func ntfsTimes() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipNTFS")
        defer { temporary.remove() }
        // Attribute 1, 24 bytes: modification, access, and creation times.
        var attribute: [UInt8] = []
        attribute.append(1, as: Byte2.self, .littleEndian)
        attribute.append(24, as: Byte2.self, .littleEndian)
        let ticks: UInt64 = (1_700_000_000 + 11_644_473_600) * 10_000_000 + 1_234_568
        for _ in 0..<3 {
            attribute.append(ticks, as: Byte8.self, .littleEndian)
        }
        let payload: [UInt8] = [0, 0, 0, 0] + attribute
        for cut in 0...payload.count {
            let entry = HostileSizeTests.Entry(name: "n", data: [0], extra: HostileSizeTests.extraField(0x000A, Array(payload[..<cut])))
            let url = try HostileSizeTests.archive([entry], in: temporary.url)
            if cut < 4 {
                try #expect(throws: ZipError.truncated(HostileSizeTests.entryName(0, in: url)), "cut \(cut)") { _ = try ZipArchive(url: url) }
                continue
            }
            let time = try #require(try ZipArchive(url: url).entries.first?.modificationTime)
            if cut == payload.count {
                #expect(time == Timestamp(seconds: 1_700_000_000, nanoseconds: 123_456_800), "\(time)")
            } else {
                #expect(time.seconds < 1_000_000_000, "cut \(cut): \(time)") // The DOS time: 1980.
            }
        }
    }

    /// An archive cut at every length: an error, never a trap; an archive whose central directory is cut at every length
    /// with its end record kept (claiming the whole directory, which then reaches into the end record): a damaged-record
    /// error, or entries read from what's there, never a trap.
    @Test func truncatedArchivesFail() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTruncated")
        defer { temporary.remove() }
        let whole = try HostileSizeTests.archive([
            HostileSizeTests.Entry(name: "a", data: Array("first".utf8), extra: [0x75, 0x78, 11, 0, 1, 4, 0xE8, 0x03, 0, 0, 4, 0x14, 0, 0, 0]),
            HostileSizeTests.Entry(name: "b/", data: [], dosTime: 0x6000, dosDate: 0x5A8E),
        ], in: temporary.url)
        let bytes = try [UInt8](Data(contentsOf: whole))
        let url = temporary.url.appending(path: "cut.zip")
        for cut in 0..<bytes.count {
            try Data(bytes[..<cut]).write(to: url)
            #expect(throws: ZipError.self) { _ = try ZipArchive(url: url) }
        }
        let directoryStart = (0..<(bytes.count - 3)).first { bytes[$0..<$0 + 4].elementsEqual([0x50, 0x4B, 0x01, 0x02]) }!
        let endRecord = bytes.count - 22
        for cut in directoryStart..<endRecord {
            try Data(bytes[..<cut] + bytes[endRecord...]).write(to: url)
            do {
                _ = try ZipArchive(url: url)
            } catch {
                switch error {
                case .truncated, .badSignature, .invalidRecord, .notAZipArchive: break
                default: Issue.record("cut \(cut): \(error)")
                }
            }
        }
    }
}

/// Every MS-DOS date with times at and around transitions, and transitions from 1980 through 2107 every 10 minutes.
@Suite(.bulk) struct DirectoryParsingBulkTests {
    @Test(arguments: ["America/New_York", "Australia/Lord_Howe", "Pacific/Apia", "Europe/Moscow"])
    func dosTimesMatchCalendar(zoneName: String) throws {
        let zone = try #require(TimeZone(identifier: zoneName))
        let times = [0, DirectoryParsingTests.dosTime(1, 30, 0), DirectoryParsingTests.dosTime(2, 30, 0), DirectoryParsingTests.dosTime(23, 59, 58)]
        let everyDate = (0...UInt16.max).flatMap { date in times.map { (date, $0) } }
        #expect(DirectoryParsingTests.mismatches(everyDate, in: zone) == [])
        #expect(DirectoryParsingTests.mismatches(DirectoryParsingTests.transitionTimes(zone, years: 1980...2107, step: 10), in: zone) == [])
    }
}
