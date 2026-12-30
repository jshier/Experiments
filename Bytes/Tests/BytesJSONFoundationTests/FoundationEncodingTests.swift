import BytesJSON
import BytesJSONFoundation
import Foundation
import Testing

@Suite struct FoundationEncodingTests {
    private struct Post: Codable, Equatable {
        var date = Date(timeIntervalSince1970: 1_798_223_400)
        var dates: [String: [Date?]] = ["a": [Date(timeIntervalSince1970: 0), nil, Date(timeIntervalSinceReferenceDate: -5)]]
        var data = Data([0, 1, 2, 255, 254])
        var empty = Data()
        var url = URL(string: "https://example.com/a?b=c#d")
        var amount = Decimal(string: "-12345678901234567890.123456789")
        var amounts: [Decimal] = [0, 1, 0.25, Decimal(sign: .plus, exponent: 20, significand: 3)]
    }

    /// The same text as `JSONEncoder`'s, in which nothing can be in another order or spelling.
    private static func check(_ dates: JSONTextEncoder.DateStyle, _ strategy: JSONEncoder.DateEncodingStrategy) throws {
        let foundation = JSONEncoder(), post = Post(), encoder = JSONTextEncoder.foundation(dates: dates)
        foundation.outputFormatting = .withoutEscapingSlashes
        foundation.dateEncodingStrategy = strategy
        func check(_ value: some Encodable) throws { #expect(try String(decoding: encoder.encode(value), as: UTF8.self) == String(decoding: foundation.encode(value), as: UTF8.self)) }
        try check(post.date)
        try check(post.dates)
        try check(post.data)
        try check(post.empty)
        try check(post.url)
        try check(post.amount)
        try check(post.amounts)
    }

    @Test func `as JSONEncoder`() throws {
        try Self.check(.deferredToDate, .deferredToDate)
        try Self.check(.secondsSince1970, .secondsSince1970)
        try Self.check(.millisecondsSince1970, .millisecondsSince1970)
        try Self.check(.iso8601, .iso8601)
        try Self.check(.custom { try ["\($0.timeIntervalSince1970)"].encode(to: $1) }, .custom { try ["\($0.timeIntervalSince1970)"].encode(to: $1) })
    }

    @Test func `there and back`() throws {
        let post = Post()
        #expect(try JSONTextDecoder.foundation().decode(Post.self, from: Data(JSONTextEncoder.foundation().encode(post))) == post)
        #expect(try JSONTextDecoder.foundation(dates: .iso8601).decode(Post.self, from: Data(JSONTextEncoder.foundation(dates: .iso8601).encode(post))) == post)
    }

    @Test func `a decimal that isn't a number`() {
        #expect {
            _ = try JSONTextEncoder.foundation().encode([Decimal.nan])
        } throws: { error in
            guard case let EncodingError.invalidValue(_, context) = error else { return false }
            return context.codingPath.map(\.intValue) == [0]
        }
    }

    @Test(arguments: [Double.infinity, -.infinity, .nan, 1e14, -1e14, 1e300]) func `dates that have no text`(_ seconds: Double) {
        #expect {
            _ = try JSONTextEncoder.foundation(dates: .iso8601).encode([Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: seconds)])
        } throws: { error in
            guard case let EncodingError.invalidValue(value, context) = error else { return false }
            return value is Date && context.codingPath.map(\.intValue) == [1]
        }
        if !seconds.isFinite {
            #expect(throws: EncodingError.self) { _ = try JSONTextEncoder.foundation(dates: .secondsSince1970).encode([Date(timeIntervalSince1970: seconds)]) }
        }
    }

    @Test func `dates long ago and far off`() throws {
        let dates = [Date.distantPast, Date(timeIntervalSince1970: 253_402_300_799), Date(timeIntervalSince1970: 253_402_300_800), Date(timeIntervalSince1970: -62_167_219_201)]
        let text = try JSONTextEncoder.foundation(dates: .iso8601).encode(dates)
        #expect(String(decoding: text, as: UTF8.self) == #"["0000-12-30T00:00:00Z","9999-12-31T23:59:59Z","+010000-01-01T00:00:00Z","-000001-12-31T23:59:59Z"]"#)
    }

    @Test func `a date in a way that encodes nothing`() throws {
        let encoder = JSONTextEncoder.foundation(dates: .custom { _, _ in })
        #expect(try String(decoding: encoder.encode([Date()]), as: UTF8.self) == "[{}]")
        #expect(try String(decoding: encoder.encode(Date()), as: UTF8.self) == "{}")
        struct Failure: Error {}
        #expect(throws: Failure.self) { _ = try JSONTextEncoder.foundation(dates: .custom { _, _ in throw Failure() }).encode([Date()]) }
    }
}
