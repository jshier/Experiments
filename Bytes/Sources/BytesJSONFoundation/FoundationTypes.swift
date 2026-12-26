internal import Bytes
internal import BytesBase64
public import BytesJSON
public import Foundation

// `JSONDecoder`'s readings of Foundation's own types, for `JSONTextDecoder`. Apart from BytesJSON, which doesn't depend on Foundation.

public extension JSONTextDecoder {
    /// How a `Date` is written: `JSONDecoder.DateDecodingStrategy`'s cases.
    enum DateStyle {
        /// As `Date` decodes itself: seconds since the start of 2001.
        case deferredToDate
        case secondsSince1970
        case millisecondsSince1970
        /// `2026-12-25T18:30:00Z`.
        case iso8601
        /// Any other way, for anything but a null.
        case custom((borrowing JSONView, any Decoder) throws -> Date)
    }

    /// A decoder that reads Foundation's types as `JSONDecoder` does: `Data` from Base64, `URL` from a string, `Decimal` by all of a number's digits, and dates by `dates`.
    ///
    /// ```swift
    /// let posts = try JSONTextDecoder.foundation(dates: .iso8601).decode([Post].self, from: data)
    /// ```
    static func foundation(dates: DateStyle = .deferredToDate) -> JSONTextDecoder {
        var decoder = JSONTextDecoder()
        decoder.conversion = { type, value, decoder in
            // (Compared, not cast: this is asked for every type that isn't a number, a string, or a Boolean.)
            if type == Date.self { return try dates.date(value, decoder) }
            if type == Data.self { return try data(value, decoder) }
            if type == URL.self { return try url(value, decoder) }
            if type == Decimal.self { return try decimal(value, decoder) }
            return nil
        }
        return decoder
    }

    /// Decodes a text in a `Data`.
    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try decode(type, from: data.bytes) }
}

private extension JSONTextDecoder.DateStyle {
    func date(_ value: borrowing JSONView, _ decoder: any Decoder) throws -> Date? {
        switch self {
        case .deferredToDate: nil
        case .secondsSince1970: try Date(timeIntervalSince1970: seconds(decoder))
        case .millisecondsSince1970: try Date(timeIntervalSince1970: seconds(decoder) / 1000)
        case .iso8601:
            if let string = value.string, let date = try? Date(string, strategy: .iso8601) { date } else { throw invalid(Date.self, value, decoder, "an ISO 8601 date") }
        case let .custom(date):
            if value.isNull { throw invalid(Date.self, value, decoder, "a date") } else { try date(value, decoder) }
        }
    }

    /// (By the decoder, whose errors say what's there instead.)
    func seconds(_ decoder: any Decoder) throws -> Double { try decoder.singleValueContainer().decode(Double.self) }
}

/// The error of a string that isn't what `type` needs, or of another kind of value.
private func invalid(_ type: any Any.Type, _ value: borrowing JSONView, _ decoder: any Decoder, _ expected: String) -> any Error {
    let context = DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected \(expected).")
    return switch value.kind {
    case .null: DecodingError.valueNotFound(type, context)
    case .string: DecodingError.dataCorrupted(context)
    default: DecodingError.typeMismatch(type, context)
    }
}

private func data(_ value: borrowing JSONView, _ decoder: any Decoder) throws -> Data {
    guard let count = value.utf8Count else { throw invalid(Data.self, value, decoder, "a string of Base64") }
    var data = Data(count: Base64.maximumDecodedByteCount(of: count))
    let written = value.withUTF8 { text -> Int? in
        var bytes = data.mutableSpan, writer = AlignedBytesWriter(&bytes)
        do throws(LocatedBytesError) {
            try Base64.decode(text, into: &writer)
        } catch {
            return nil
        }
        return writer.byteCount
    }
    guard let written = written ?? nil else {
        // Foundation takes some that RFC 4648 lets a reader refuse, such as bits that are left over and not zero.
        if let string = value.string, let data = Data(base64Encoded: string) { return data }
        throw invalid(Data.self, value, decoder, "a string of Base64")
    }
    data.removeLast(data.count - written)
    return data
}

private func url(_ value: borrowing JSONView, _ decoder: any Decoder) throws -> URL {
    guard let string = value.string, let url = URL(string: string) else { throw invalid(URL.self, value, decoder, "a URL") }
    return url
}

private func decimal(_ value: borrowing JSONView, _ decoder: any Decoder) throws -> Decimal {
    guard value.kind == .number else {
        let context = DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected a number.")
        throw value.isNull ? DecodingError.valueNotFound(Decimal.self, context) : DecodingError.typeMismatch(Decimal.self, context)
    }
    let text = String(decoding: value.literal, as: UTF8.self)
    guard let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else {
        throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "The number \(text.prefix(100)) does not fit in Decimal."))
    }
    return decimal
}
