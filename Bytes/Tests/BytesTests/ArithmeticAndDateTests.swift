import Bytes
import BytesTestSupport
import Foundation
import Testing

/// Rotates, the saturating sum, positioned bytes, civil-date arithmetic, and `Timestamp`.
@Suite struct ArithmeticAndDateTests {
    static func reference<T: FixedWidthInteger & UnsignedInteger>(_ value: T, left count: Int) -> T {
        let shift = count % T.bitWidth
        return shift == 0 ? value : value << shift | value >> (T.bitWidth - shift)
    }

    /// Every count, past the width included (taken modulo it), both directions, every width.
    @Test func rotatesMatchTheDefinition() {
        var random = SplitMix64(seed: 0x707)
        for _ in 0..<64 {
            let bits = random.next()
            for count in 0..<130 {
                #expect(UInt8(truncatingIfNeeded: bits).rotatedLeft(by: count) == Self.reference(UInt8(truncatingIfNeeded: bits), left: count))
                #expect(UInt16(truncatingIfNeeded: bits).rotatedLeft(by: count) == Self.reference(UInt16(truncatingIfNeeded: bits), left: count))
                #expect(UInt32(truncatingIfNeeded: bits).rotatedLeft(by: count) == Self.reference(UInt32(truncatingIfNeeded: bits), left: count))
                #expect(bits.rotatedLeft(by: count) == Self.reference(bits, left: count))
                #expect(bits.rotatedRight(by: count).rotatedLeft(by: count) == bits)
                #expect(UInt32(truncatingIfNeeded: bits).rotatedRight(by: count) == Self.reference(UInt32(truncatingIfNeeded: bits), left: 32 - count % 32))
            }
        }
        #expect(UInt32(0x8000_0001).rotatedLeft(by: 1) == 3)
    }

    /// Every pair of `Int8`s and `UInt8`s against the clamped wide sum.
    @Test func saturatingSums() {
        for a in Int8.min...Int8.max {
            for b in Int8.min...Int8.max {
                #expect(Int(a.addingSaturating(b)) == min(max(Int(a) + Int(b), Int(Int8.min)), Int(Int8.max)))
            }
        }
        for a in UInt8.min...UInt8.max {
            for b in UInt8.min...UInt8.max {
                #expect(Int(a.addingSaturating(b)) == min(Int(a) + Int(b), 255))
            }
        }
        #expect(Int.max.addingSaturating(1) == .max)
        #expect(Int.min.addingSaturating(-1) == .min)
    }

    @Test func positionedBytes() {
        let bytes: [UInt8] = [3, 1, 4, 1, 5]
        let span = bytes.span.bytes
        #expect((0..<5).map { span.byte(at: $0) } == bytes)
    }

    @Test func positionedByteOutsideTraps() async {
        await #expect(processExitsWith: .failure) {
            let bytes: [UInt8] = [3, 1, 4]
            _ = bytes.span.bytes.byte(at: 3)
        }
        await #expect(processExitsWith: .failure) {
            let bytes: [UInt8] = [3, 1, 4]
            _ = bytes.span.bytes.byte(at: -1)
        }
    }

    /// Days to dates and back for ±2,200 years around 1970, against Foundation's Gregorian calendar every 97 days (from
    /// 1583), and the weekday against Foundation's.
    @Test func civilDatesRoundTrip() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var previous = UTCDateTime.civilDate(daysSince1970: -800_001)
        for days in Int64(-800_000)...800_000 {
            let date = UTCDateTime.civilDate(daysSince1970: days)
            #expect(UTCDateTime.daysSince1970(year: date.year, month: date.month, day: date.day) == days)
            // The day after the previous one.
            let lastOfMonth = previous.day == UTCDateTime.dayCount(inMonth: previous.month, year: Int(previous.year))
            if lastOfMonth {
                #expect(date.day == 1)
            } else {
                #expect(date.day == previous.day + 1 && date.month == previous.month)
            }
            previous = date
            if days % 97 == 0 {
                let foundation = calendar.dateComponents(
                    [.year, .month, .day, .weekday], from: Date(timeIntervalSince1970: Double(days) * 86_400)
                )
                // Foundation's Gregorian calendar is Julian before October 1582: compare from 1583 on.
                if date.year >= 1583 {
                    #expect(foundation.year == Int(date.year) && foundation.month == date.month && foundation.day == date.day)
                }
                #expect(foundation.weekday == UTCDateTime.weekday(daysSince1970: days) + 1)
            }
        }
        #expect(UTCDateTime.weekday(daysSince1970: 0) == 4) // 1970-01-01, a Thursday.
    }

    /// Days and the second of the day, floor division at every sign and at both ends of `Int64`.
    @Test func daysAndSecondFloor() {
        #expect(UTCDateTime.daysAndSecond(secondsSince1970: 0) == (0, 0))
        #expect(UTCDateTime.daysAndSecond(secondsSince1970: 86_399) == (0, 86_399))
        #expect(UTCDateTime.daysAndSecond(secondsSince1970: -1) == (-1, 86_399))
        #expect(UTCDateTime.daysAndSecond(secondsSince1970: -86_400) == (-1, 0))
        let low = UTCDateTime.daysAndSecond(secondsSince1970: .min)
        #expect(low.secondOfDay >= 0 && low.secondOfDay < 86_400)
        let high = UTCDateTime.daysAndSecond(secondsSince1970: .max)
        #expect(high.secondOfDay >= 0 && high.secondOfDay < 86_400)
        #expect(throws: BytesError.invalidValue) { _ = try UTCDateTime(secondsSince1970: .min) }
        #expect(throws: BytesError.invalidValue) { _ = try UTCDateTime(secondsSince1970: .max) }
    }

    @Test func timestamps() throws {
        let date = try UTCDateTime(year: 2026, month: 12, day: 15, hour: 8, minute: 5, second: 9)
        let stamp = Timestamp(date)
        #expect(stamp.seconds == date.secondsSince1970)
        #expect(try UTCDateTime(stamp) == date)
        #expect(Timestamp(seconds: 1, nanoseconds: 5) < Timestamp(seconds: 2))
        #expect(Timestamp(seconds: -1, nanoseconds: 999_999_999) < Timestamp(seconds: 0))
        let now = Timestamp.now
        #expect(abs(Double(now.seconds) - Date().timeIntervalSince1970) < 60)
        #expect(now.nanoseconds < 1_000_000_000)
    }

    /// Any nanoseconds carry into the seconds, the same instant as exact arithmetic in nanoseconds; the ends saturate.
    @Test func normalizedTimestamps() {
        #expect(Timestamp(seconds: 10, plusNanoseconds: 1_500_000_000) == Timestamp(seconds: 11, nanoseconds: 500_000_000))
        #expect(Timestamp(seconds: -10, plusNanoseconds: -250_000_000) == Timestamp(seconds: -11, nanoseconds: 750_000_000))
        #expect(Timestamp(seconds: 0, plusNanoseconds: -1_000_000_000) == Timestamp(seconds: -1))
        #expect(Timestamp(seconds: 3, plusNanoseconds: 999_999_999) == Timestamp(seconds: 3, nanoseconds: 999_999_999))
        var random = SplitMix64(seed: 0x7157)
        for _ in 0..<10_000 {
            let seconds = Int64(truncatingIfNeeded: random.next()) >> 20
            let nanoseconds = Int64(truncatingIfNeeded: random.next()) >> 20
            let stamp = Timestamp(seconds: seconds, plusNanoseconds: nanoseconds)
            #expect(stamp.nanoseconds < 1_000_000_000)
            // Both sides in nanoseconds: within Int128 for any of these.
            #expect(Int128(stamp.seconds) * 1_000_000_000 + Int128(stamp.nanoseconds) == Int128(seconds) * 1_000_000_000 + Int128(nanoseconds))
        }
        #expect(Timestamp(seconds: .max, plusNanoseconds: .max).seconds == .max)
        #expect(Timestamp(seconds: .min, plusNanoseconds: .min).seconds == .min)
    }
}
