import BytesJSON
import BytesJSONFoundation
import Foundation
import Testing

@Suite struct FoundationReadableTests {
    private static func text(_ value: some JSONWritable) -> String { String(decoding: value.json(), as: UTF8.self) }
    private static func read<Value: JSONReadable>(_ text: String) throws -> Value { try Value(json: Array(text.utf8)) }
    private static func read<Value: JSONReadable>(_: Value.Type, _ text: String) throws -> Value { try read(text) }

    @Test func dates() throws {
        let date = Date(timeIntervalSince1970: 1_766_687_400)
        #expect(Self.text(date) == #""2025-12-25T18:30:00Z""#)
        for text in ["2025-12-25T18:30:00Z", "2025-12-25T19:30:00+01:00", "2025-12-25T18:30:00.000Z"] { #expect(try Self.read("\"\(text)\"") == date) }
        #expect(try Self.read(Date.self, #""2025-12-25T18:30:00.500Z""#).timeIntervalSince(date) == 0.5)
        #expect(throws: JSONReadingError.self) { try Self.read(Date.self, "\"today\"") }
        #expect(throws: JSONReadingError.self) { try Self.read(Date.self, "1") }
        #expect(try Self.read("1766687400") == SecondsSince1970(date) && Self.read("1766687400000") == MillisecondsSince1970(date))
        #expect(Self.text(SecondsSince1970(date)) == "1766687400" && Self.text(MillisecondsSince1970(date)) == "1766687400000")
    }

    @Test func `dates that are written can be read`() throws {
        for seconds in [0, -1, 59, 86399, 951_782_399, 951_782_400, 253_402_300_799, 253_402_300_800, -62_167_219_200, -62_167_219_201, -1e12, 1e13, -3.1e13] {
            let date = Date(timeIntervalSince1970: seconds)
            #expect(try Self.read(Self.text(date)) == date, "\(seconds)")
        }
        #expect(Self.text(Date(timeIntervalSince1970: 253_402_300_800)) == "\"+010000-01-01T00:00:00Z\"" && Self.text(Date(timeIntervalSince1970: -62_167_219_201)) == "\"-000001-12-31T23:59:59Z\"")
        #expect(Self.text(Date(timeIntervalSince1970: -0.5)) == "\"1969-12-31T23:59:59Z\"")
        for seconds in [1e14, -1e14, 1e18, 1e300, .infinity, .nan] { #expect(Self.text(Date(timeIntervalSince1970: seconds)) == "null") }
        // Foundation's own, over four hundred years.
        for index in 0..<2000 {
            let date = Date(timeIntervalSince1970: Double(index - 1000) * 6_311_433), text = date.formatted(.iso8601)
            #expect(Self.text(date) == "\"\(text)\"" && Self.isSame("\"\(text)\"", date))
        }
    }

    private static func isSame(_ text: String, _ date: Date) -> Bool { (try? read(Date.self, text)) == date }

    @Test func `text that isn't a date`() {
        let right = "2026-12-25T18:30:00.25+01:00"
        #expect(Self.isSame("\"\(right)\"", Date(timeIntervalSince1970: 1_798_219_800.25)))
        for text in ["2026-12-25T18:30:00+0100", "2026-12-25t18:30:00+01", "2026-12-25 17:30:00z", "2026-12-25T12:30:00-05:00"] {
            #expect(Self.isSame("\"\(text)\"", Date(timeIntervalSince1970: 1_798_219_800)), "\(text)")
        }
        for count in 0..<right.count where count != 25 { #expect((try? Self.read(Date.self, "\"\(right.prefix(count))\"")) == nil, "\(count)") }
        for text in [
            "2026-12-25T18:30:00Zgarbage", "2026-12-25T18:30:00Z ", " 2026-12-25T18:30:00Z", "2026-02-29T00:00:00Z", "2026-00-10T00:00:00Z", "2026-13-10T00:00:00Z", "2026-04-31T00:00:00Z", "2026-12-25T24:00:00Z",
            "2026-12-25T18:60:00Z", "2026-12-25T18:30:61Z", "2026-12-25T18:30:00.Z", "2026-12-25T18:30:00+24:00", "2026-12-25T18:30:00+01:60", "+2026-12-25T18:30:00Z", "2026-12-25T18:30:00+01:", "٢٠٢٦-12-25T18:30:00Z",
        ] {
            #expect((try? Self.read(Date.self, "\"\(text)\"")) == nil, "\(text)")
        }
    }

    @Test func `data, URLs, UUIDs`() throws {
        for count in 0..<40 {
            let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 7) })
            #expect(Self.text(data) == "\"\(data.base64EncodedString())\"")
            #expect(try Self.read(Self.text(data)) == data)
        }
        #expect(throws: JSONReadingError.self) { try Self.read(Data.self, "\"?\"") }
        let url = try #require(URL(string: "https://example.com/a?b=c#d")), id = UUID()
        #expect(try Self.read(Self.text(url)) == url && Self.read(Self.text(id)) == id)
        #expect(throws: JSONReadingError.self) { try Self.read(UUID.self, "\"1\"") }
    }

    @Test func decimals() throws {
        for text in ["0", "-1.5", "123456789012345678901234567890.12345678", "0.00000000000000000001"] {
            let decimal = try Self.read(Decimal.self, text)
            #expect(decimal == Decimal(string: text) && Self.text(decimal) == text)
        }
        #expect(try Self.read(Decimal.self, "1.5e3") == 1500)
        #expect(Self.text(Decimal.nan) == "null" && Self.text(Decimal(sign: .plus, exponent: 100, significand: 1)) == "1" + String(repeating: "0", count: 100))
    }
}
