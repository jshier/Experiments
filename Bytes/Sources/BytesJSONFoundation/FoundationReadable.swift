internal import Bytes
internal import BytesBase64
public import BytesJSON
public import Foundation

// Foundation's types as members of `@JSONRecord` types, read and written the same way: what's written can be read.

/// As an ISO 8601 date in UTC, `2026-12-25T18:30:00Z`; read with any offset, and with fractions of a second too, but written without. Years before 0 and after 9999 have a sign and six digits, and
/// a date that isn't within 999,999 years is `null`. (For numbers there are ``SecondsSince1970`` and ``MillisecondsSince1970``.)
extension Date: JSONReadable, JSONWritable {
    public static func read(from scanner: inout JSONScanner) -> Date? {
        guard let text = String.read(from: &scanner) else { return nil }
        return InternetDate.date(text.utf8.span.bytes) ?? scanner.refuse("\"\(text.prefix(100))\" isn't an ISO 8601 date")
    }

    public func write(to writer: inout JSONTextWriter) {
        if InternetDate.withText(self, { writer.write($0) }) == nil { writer.writeNull() }
    }
}

/// A date as a number of seconds since the start of 1970.
public struct SecondsSince1970: JSONReadable, JSONWritable, Hashable, Sendable {
    public var date: Date

    public init(_ date: Date) { self.date = date }

    public static func read(from scanner: inout JSONScanner) -> SecondsSince1970? { Double.read(from: &scanner).map { SecondsSince1970(Date(timeIntervalSince1970: $0)) } }

    public func write(to writer: inout JSONTextWriter) { date.timeIntervalSince1970.write(to: &writer) }
}

/// A date as a number of milliseconds since the start of 1970, as JavaScript has them.
public struct MillisecondsSince1970: JSONReadable, JSONWritable, Hashable, Sendable {
    public var date: Date

    public init(_ date: Date) { self.date = date }

    public static func read(from scanner: inout JSONScanner) -> MillisecondsSince1970? { Double.read(from: &scanner).map { MillisecondsSince1970(Date(timeIntervalSince1970: $0 / 1000)) } }

    public func write(to writer: inout JSONTextWriter) { (date.timeIntervalSince1970 * 1000).write(to: &writer) }
}

/// As a string of Base64.
extension Data: JSONReadable, JSONWritable {
    public static func read(from scanner: inout JSONScanner) -> Data? {
        guard let text = String.read(from: &scanner) else { return nil }
        return decoded(text.utf8.span.bytes) ?? Data(base64Encoded: text) ?? scanner.refuse("a string isn't Base64")
    }

    public func write(to writer: inout JSONTextWriter) { Base64.encodedString(bytes).write(to: &writer) }

    private static func decoded(_ text: RawSpan) -> Data? {
        var data = Data(count: Base64.maximumDecodedByteCount(of: text.byteCount)), bytes = data.mutableSpan, writer = AlignedBytesWriter(&bytes)
        do throws(LocatedBytesError) {
            try Base64.decode(text, into: &writer)
        } catch {
            return nil
        }
        let count = writer.byteCount
        data.removeLast(data.count - count)
        return data
    }
}

/// As a string.
extension URL: JSONReadable, JSONWritable {
    public static func read(from scanner: inout JSONScanner) -> URL? {
        guard let text = String.read(from: &scanner) else { return nil }
        return URL(string: text) ?? scanner.refuse("\"\(text)\" isn't a URL")
    }

    public func write(to writer: inout JSONTextWriter) { absoluteString.write(to: &writer) }
}

/// As a string.
extension UUID: JSONReadable, JSONWritable {
    public static func read(from scanner: inout JSONScanner) -> UUID? {
        guard let text = String.read(from: &scanner) else { return nil }
        return UUID(uuidString: text) ?? scanner.refuse("\"\(text)\" isn't a UUID")
    }

    public func write(to writer: inout JSONTextWriter) { uuidString.write(to: &writer) }
}

/// As a number, not by way of a `Double`: with as many of its digits as a `Decimal` holds, 38 at least.
extension Decimal: JSONReadable, JSONWritable {
    public static func read(from scanner: inout JSONScanner) -> Decimal? {
        guard let text = JSONNumberText.read(from: &scanner)?.text else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? scanner.refuse("\(text.prefix(100)) doesn't fit in Decimal")
    }

    /// (One that isn't a number is `null`, as a `Double` is.)
    public func write(to writer: inout JSONTextWriter) {
        // Digits, a minus, and a point: a number as it is. (Never an exponent.)
        if isNaN { Double.nan.write(to: &writer) } else { JSONNumberText(description)?.write(to: &writer) }
    }
}
