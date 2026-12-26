import BytesJSON
import BytesJSONFoundation
import Foundation
import Testing

@Suite struct FoundationTypesTests {
    private struct Post: Codable, Equatable {
        var date: Date?
        var data: Data?
        var url: URL?
        var amount: Decimal?
        var dates: [String: [Date]]?
    }

    /// The same value as `JSONDecoder`'s, or an error from both.
    private static func check(_ text: String, _ dates: JSONTextDecoder.DateStyle, _ strategy: JSONDecoder.DateDecodingStrategy) {
        let foundation = JSONDecoder(), data = Data(text.utf8)
        foundation.dateDecodingStrategy = strategy
        let ours = try? JSONTextDecoder.foundation(dates: dates).decode(Post.self, from: data), theirs = try? foundation.decode(Post.self, from: data)
        #expect(ours == theirs, "\(text)")
    }

    @Test(arguments: [
        #"{"date":1.5}"#, #"{"date":-86400}"#, #"{"date":null}"#, #"{"date":"2026-12-25T18:30:00Z"}"#, #"{"date":"2026-12-25T18:30:00+02:00"}"#, #"{"date":"2026-12-25"}"#, #"{"date":true}"#,
        #"{"date":""}"#, #"{"dates":{"a":[0,1],"b":[]}}"#, #"{"dates":{"a":["2026-12-25T18:30:00Z"]}}"#, #"{"dates":{"a":[null]}}"#,
    ]) func dates(_ text: String) {
        Self.check(text, .deferredToDate, .deferredToDate)
        Self.check(text, .secondsSince1970, .secondsSince1970)
        Self.check(text, .millisecondsSince1970, .millisecondsSince1970)
        Self.check(text, .iso8601, .iso8601)
        Self.check(text, .custom { value, _ in Date(timeIntervalSince1970: value.double ?? 7) }, .custom { decoder in
            Date(timeIntervalSince1970: (try? decoder.singleValueContainer().decode(Double.self)) ?? 7)
        })
    }

    @Test(arguments: [
        #"{"data":""}"#, #"{"data":"AA=="}"#, #"{"data":"aGVsbG8gd29ybGQ="}"#, #"{"data":"aGVs\u0062G8="}"#, #"{"data":"aGVsbG8"}"#, #"{"data":"a"}"#, #"{"data":"YR=="}"#, #"{"data":"===="}"#, #"{"data":"YWJj===="}"#, #"{"data":"YW Jj"}"#, #"{"data":"YW\nJj"}"#, #"{"data":"aGV$"}"#, #"{"data":5}"#,
        #"{"data":"\/\/\/\/"}"#, #"{"url":"https://example.com/a?b=c#d"}"#, #"{"url":"https:\/\/example.com\/é"}"#, #"{"url":""}"#, #"{"url":1}"#, #"{"url":null}"#, #"{"amount":0.1}"#,
        #"{"amount":-12345678901234567890.123456789}"#, #"{"amount":1e10}"#, #"{"amount":"1"}"#, #"{"amount":1e500}"#, #"{"amount":0}"#,
    ]) func `data, URLs, and decimals`(_ text: String) { Self.check(text, .deferredToDate, .deferredToDate) }

    @Test func `a decimal that isn't a number`() {
        #expect {
            _ = try JSONTextDecoder.foundation().decode([Decimal].self, from: Data(#"["1"]"#.utf8))
        } throws: { error in
            if case .typeMismatch = error as? DecodingError { true } else { false }
        }
    }

    @Test func `where the error is`() {
        let text = Data(#"{"dates":{"a":["2026-12-25T18:30:00Z","soon"]}}"#.utf8)
        #expect {
            _ = try JSONTextDecoder.foundation(dates: .iso8601).decode(Post.self, from: text)
        } throws: { error in
            guard case let .dataCorrupted(context) = error as? DecodingError else { return false }
            return context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue } == ["dates", "a", "1"]
        }
    }
}
