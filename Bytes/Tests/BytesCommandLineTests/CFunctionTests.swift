import BytesCommandLine
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

struct CNumberTests {
    private static let numbers: [(String, UInt, String)] = [
        ("5", 5, ""), (" \t+5 ", 5, " "), ("0x10", 16, ""), ("010", 8, ""), ("08", 0, "8"), ("-1", .max, ""), ("99999999999999999999999", .max, ""), ("12kB", 12, "kB"), ("7é", 7, "é"),
    ]

    @Test func `whole numbers`() throws {
        for (text, value, rest) in Self.numbers {
            let read = try #require(CNumber.unsigned(text, base: 0), "\(text)")
            #expect(read.value == value && read.rest == rest, "\(text)")
        }
        #expect(CNumber.unsigned("0x10", base: 10).map { $0.value == 0 && $0.rest == "x10" } == true)
        #expect(CNumber.signed("-12-", base: 0).map { $0.value == -12 && $0.rest == "-" } == true)
        #expect(CNumber.signed("-99999999999999999999999", base: 10)?.value == .min && CNumber.signed("ff", base: 16)?.value == 255)
        for text in ["", " ", "-", "x1", "é", "+ 1"] { #expect(CNumber.unsigned(text, base: 0) == nil && CNumber.signed(text, base: 0) == nil && CNumber.double(text) == nil, "\(text)") }
    }

    @Test func `numbers with a point`() throws {
        for (text, value, rest) in [("1.5M", 1.5, "M"), (".5", 0.5, ""), ("1e3e", 1000, "e"), ("0x1p4", 16, ""), ("-inf", -.infinity, ""), ("1e999", .infinity, ""), ("1,5", 1, ",5")] {
            let read = try #require(CNumber.double(text), "\(text)")
            #expect(read.value == value && read.rest == rest, "\(text)")
        }
        #expect(CNumber.double("nan")?.value.isNaN == true)
    }
}

struct CTimeTests {
    private static func text(_ seconds: Int, _ format: String, isUTC: Bool = true, capacity: Int = 256) -> String {
        String(decoding: CTime.text(seconds, Array(format.utf8), isUTC: isUTC, capacity: capacity), as: UTF8.self)
    }

    @Test func `UTC`() {
        #expect(Self.text(0, "%Y-%m-%d %H:%M:%S") == "1970-01-01 00:00:00" && Self.text(1_798_156_800, "%a %e %b %Y, 100%%") == "Fri 25 Dec 2026, 100%")
        #expect(Self.text(0, "") == "" && Self.text(-1, "%T é") == "23:59:59 é")
    }

    @Test func `this machine's time zone`() {
        var time = time_t(1_798_156_800), parts = tm()
        localtime_r(&time, &parts)
        let minutes = parts.tm_hour * 60 + parts.tm_min, expected = [parts.tm_hour, minutes % 60].map { $0 < 10 ? "0\($0)" : "\($0)" }.joined(separator: ":")
        #expect(Self.text(time, "%H:%M", isUTC: false) == expected)
    }

    @Test func `what doesn't fit isn't there`() {
        #expect(Self.text(0, "%Y", capacity: 5) == "1970" && Self.text(0, "%Y", capacity: 4) == "" && Self.text(0, "%Y", capacity: 0) == "")
        #expect(Self.text(0, String(repeating: "a", count: 255)).utf8.count == 255 && Self.text(0, String(repeating: "a", count: 256)) == "")
    }
}
