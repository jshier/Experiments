public import Bytes

/// A cookie from a `Cookie` field: a name and a value (its surrounding double quotes, if any, removed).
@frozen
public struct HTTPCookie: ~Escapable {
    /// The name.
    public let name: RawSpan
    /// The value.
    public let value: RawSpan

    @inlinable
    @_lifetime(copy name, copy value)
    init(name: RawSpan, value: RawSpan) {
        self.name = name
        self.value = value
    }
}

/// The cookies of a `Cookie` field (RFC 6265 §4.2.1: `name=value` separated by `; `), read as user agents send them:
/// pairs split at `;`, trimmed, a pair without `=` skipped. Several `Cookie` field lines (HTTP/2 and HTTP/3 split them):
/// iterate each line.
@frozen
public struct HTTPCookies: ~Escapable {
    @usableFromInline let bytes: RawSpan
    @usableFromInline var position = 0

    /// The cookies of `value`.
    @inlinable
    @_lifetime(copy value)
    public init(_ value: RawSpan) { bytes = value }

    /// The next cookie, or `nil` at the end.
    @inlinable
    @_lifetime(copy self)
    public mutating func next() -> HTTPCookie? {
        while position < bytes.byteCount {
            let rest = bytes.extracting(droppingFirst: position)
            let length = rest.firstByteOffset(where: { $0.matching(0x3B) }) ?? rest.byteCount
            position &+= length &+ 1
            let pair = FieldGrammar.trimmed(rest.extracting(0..<length))
            guard let equals = pair.firstByteOffset(where: { $0.matching(0x3D) }), equals > 0 else { continue }
            let name = FieldGrammar.trimmed(pair.extracting(0..<equals))
            var value = FieldGrammar.trimmed(pair.extracting(droppingFirst: equals &+ 1))
            if value.byteCount >= 2, value.byte(at: 0) == 0x22, value.byte(at: value.byteCount &- 1) == 0x22 {
                value = value.extracting(1..<value.byteCount &- 1)
            }
            return HTTPCookie(name: name, value: value)
        }
        return nil
    }

    /// The value of the first cookie named `name` (case-sensitive), or `nil`.
    @inlinable
    @_lifetime(copy value)
    public static func value(named name: RawSpan, in value: RawSpan) -> RawSpan? {
        var cookies = HTTPCookies(value)
        while let cookie = cookies.next() {
            if cookie.name.bytesEqual(name) { return cookie.value }
        }
        return nil
    }
}

/// A `Set-Cookie` field to write (RFC 6265 §4.1, with `SameSite` and `Partitioned` from RFC 6265bis): the name and value
/// checked against RFC 6265's grammar, attribute values against control characters and `;`.
///
/// ```swift
/// var cookie = HTTPSetCookie(name: sessionName, value: token)
/// cookie.maxAge = 3600; cookie.isSecure = true; cookie.isHTTPOnly = true; cookie.sameSite = .lax
/// try cookie.write(to: &writer)
/// ```
@frozen
public struct HTTPSetCookie: ~Escapable {
    /// `SameSite`'s values.
    @frozen
    public enum SameSite: Sendable, Hashable {
        /// `Strict`.
        case strict
        /// `Lax`.
        case lax
        /// `None` (needs `Secure`).
        case none
    }

    /// The name: a token.
    public var name: RawSpan
    /// The value: cookie-octets, optionally in double quotes.
    public var value: RawSpan
    /// `Expires`.
    public var expires: HTTPDate?
    /// `Max-Age`, in seconds (0 or less: expire now).
    public var maxAge: Int?
    /// `Domain`.
    public var domain: RawSpan?
    /// `Path`.
    public var path: RawSpan?
    /// `Secure`.
    public var isSecure = false
    /// `HttpOnly`.
    public var isHTTPOnly = false
    /// `SameSite`.
    public var sameSite: SameSite?
    /// `Partitioned`.
    public var isPartitioned = false

    /// A cookie `name=value` with no attributes.
    @inlinable
    @_lifetime(copy name, copy value)
    public init(name: RawSpan, value: RawSpan) {
        self.name = name
        self.value = value
        domain = nil
        path = nil
    }

    /// cookie-octet: 0x21, 0x23–0x2B, 0x2D–0x3A, 0x3C–0x5B, 0x5D–0x7E.
    @inlinable
    static func isCookieOctet(_ byte: UInt8) -> Bool {
        byte == 0x21 || byte >= 0x23 && byte <= 0x7E && byte != 0x2C && byte != 0x3B && byte != 0x5C
    }

    /// Writes the field's value.
    ///
    /// - Throws: ``HTTPFieldValueError/invalidCookie`` for a name that isn't a token, a value with a byte outside
    ///   cookie-octets (or an unmatched quote), a `Domain` or `Path` with a control character, `;`, or a byte past ASCII, or `SameSite=None`
    ///   without `Secure`; ``HTTPFieldValueError/outputTooSmall``.
    @inlinable
    public func write(to writer: inout AlignedBytesWriter) throws(HTTPFieldValueError) {
        guard FieldGrammar.isToken(name) else { throw .invalidCookie }
        var octets = value
        if value.byteCount >= 2, value.byte(at: 0) == 0x22, value.byte(at: value.byteCount &- 1) == 0x22 {
            octets = value.extracting(1..<value.byteCount &- 1)
        }
        for offset in 0..<octets.byteCount where !Self.isCookieOctet(octets.byte(at: offset)) {
            throw .invalidCookie
        }
        if sameSite == SameSite.none, !isSecure { throw .invalidCookie }
        try FieldGrammar.write(name, to: &writer)
        try FieldGrammar.write(0x3D, to: &writer)
        try FieldGrammar.write(value, to: &writer)
        if let expires {
            try Self.attribute("; Expires=", to: &writer)
            do throws(BytesError) { try expires.write(to: &writer) } catch { throw .outputTooSmall }
        }
        if let maxAge {
            try Self.attribute("; Max-Age=", to: &writer)
            if maxAge <= 0 { try FieldGrammar.write(0x30, to: &writer) } else {
                do throws(BytesError) { try FieldGrammar.writeNumber(maxAge, to: &writer) } catch { throw .outputTooSmall }
            }
        }
        if let domain {
            try Self.checkAttributeValue(domain)
            try Self.attribute("; Domain=", to: &writer)
            try FieldGrammar.write(domain, to: &writer)
        }
        if let path {
            try Self.checkAttributeValue(path)
            try Self.attribute("; Path=", to: &writer)
            try FieldGrammar.write(path, to: &writer)
        }
        if isSecure { try Self.attribute("; Secure", to: &writer) }
        if isHTTPOnly { try Self.attribute("; HttpOnly", to: &writer) }
        switch sameSite {
        case .strict?: try Self.attribute("; SameSite=Strict", to: &writer)
        case .lax?: try Self.attribute("; SameSite=Lax", to: &writer)
        case .none?: try Self.attribute("; SameSite=None", to: &writer)
        case nil: break
        }
        if isPartitioned { try Self.attribute("; Partitioned", to: &writer) }
    }

    @inlinable
    static func checkAttributeValue(_ value: RawSpan) throws(HTTPFieldValueError) {
        for offset in 0..<value.byteCount {
            let byte = value.byte(at: offset)
            // RFC 6265's path-value: any CHAR (ASCII) but controls and `;`.
            guard byte >= 0x20, byte < 0x7F, byte != 0x3B else { throw .invalidCookie }
        }
    }

    @inlinable
    static func attribute(_ text: StaticString, to writer: inout AlignedBytesWriter) throws(HTTPFieldValueError) {
        try FieldGrammar.write(text.bytes, to: &writer)
    }
}

// MARK: - Reading Set-Cookie

public extension HTTPSetCookie {
    /// Reads a `Set-Cookie` field's value as user agents do (RFC 6265bis §5.6), leniently: names and values keep every
    /// byte but controls, unknown attributes are skipped, and an attribute with a value that can't be used is as if it
    /// weren't there. Of an attribute given twice, the last usable one counts.
    ///
    /// `nil` for what a user agent ignores as a whole: no `=` or no name before the first `;`, a control character
    /// anywhere (a tab only inside a name or value: around them it's space), or a name and value of more than 4,096 bytes
    /// together. The value, `Domain`, and `Path` are as sent, quotes included. Whether the server may set the cookie is
    /// for the caller to decide.
    @_lifetime(copy value)
    init?(parsing value: RawSpan) {
        // The name and value, then the attributes.
        guard let (pairEnd, equals) = Self.pair(in: value, from: 0), let equals else { return nil }
        let name = FieldGrammar.trimmed(value.extracting(0..<equals))
        let text = FieldGrammar.trimmed(value.extracting(equals &+ 1..<pairEnd))
        guard name.byteCount > 0, name.byteCount &+ text.byteCount <= 4096, !Self.hasControl(name), !Self.hasControl(text) else {
            return nil
        }
        self.init(name: name, value: text)
        var position = pairEnd &+ 1
        while position < value.byteCount {
            guard let (end, equals) = Self.pair(in: value, from: position) else { break }
            let attribute = FieldGrammar.trimmed(value.extracting(position..<(equals ?? end)))
            let text = FieldGrammar.trimmed(value.extracting(min((equals ?? end) &+ 1, end)..<end))
            position = end &+ 1
            guard !Self.hasControl(attribute), !Self.hasControl(text) else { return nil }
            // By length first: most attributes are told apart by it.
            switch attribute.byteCount {
            case 4:
                // A path that isn't absolute (inside its quotes, if any) is ignored.
                let first = text.byteCount > 1 && text.byte(at: 0) == 0x22 ? 1 : 0
                if text.byteCount > first, text.byte(at: first) == 0x2F, HTTPToken.equalsIgnoringCase(attribute, "path") { path = text }
            case 6:
                if HTTPToken.equalsIgnoringCase(attribute, "secure") {
                    isSecure = true
                } else if text.byteCount > 0, HTTPToken.equalsIgnoringCase(attribute, "domain") {
                    domain = text
                }
            case 7:
                if HTTPToken.equalsIgnoringCase(attribute, "max-age") {
                    if let seconds = Self.seconds(text) { maxAge = seconds }
                } else if HTTPToken.equalsIgnoringCase(attribute, "expires"), let date = HTTPDate(parsingCookieDate: text) {
                    expires = date
                }
            case 8:
                if HTTPToken.equalsIgnoringCase(attribute, "httponly") {
                    isHTTPOnly = true
                } else if HTTPToken.equalsIgnoringCase(attribute, "samesite") {
                    if HTTPToken.equalsIgnoringCase(text, "strict") { sameSite = .strict }
                    if HTTPToken.equalsIgnoringCase(text, "lax") { sameSite = .lax }
                    if HTTPToken.equalsIgnoringCase(text, "none") { sameSite = SameSite.none }
                }
            case 11:
                if HTTPToken.equalsIgnoringCase(attribute, "partitioned") { isPartitioned = true }
            default: break
            }
        }
    }
}

extension HTTPSetCookie {
    /// Where the pair at `start` ends (its `;` or the value's end), and its first `=`, if any.
    private static func pair(in value: RawSpan, from start: Int) -> (end: Int, equals: Int?)? {
        guard start < value.byteCount else { return nil }
        var equals: Int?
        var position = start
        while position < value.byteCount {
            let byte = value.byte(at: position)
            if byte == 0x3B { break }
            if byte == 0x3D, equals == nil { equals = position }
            position &+= 1
        }
        return (position, equals)
    }

    private static func hasControl(_ bytes: RawSpan) -> Bool {
        for offset in 0..<bytes.byteCount where bytes.byte(at: offset) < 0x20 || bytes.byte(at: offset) == 0x7F {
            return true
        }
        return false
    }

    /// `Max-Age`'s number, saturated: digits, after `-` perhaps, in quotes perhaps, and nothing else.
    private static func seconds(_ text: RawSpan) -> Int? {
        var position = 0, end = text.byteCount
        if end > 0, text.byte(at: 0) == 0x22 {
            position = 1
            if end > 1, text.byte(at: end &- 1) == 0x22 { end &-= 1 }
        }
        let isNegative = position < end && text.byte(at: position) == 0x2D
        if isNegative { position &+= 1 }
        guard position < end else { return nil }
        var seconds = 0
        while position < end {
            let digit = text.byte(at: position) &- 0x30
            guard digit <= 9 else { return nil }
            let (product, overflowed) = seconds.multipliedReportingOverflow(by: 10)
            let (sum, carried) = product.addingReportingOverflow(Int(digit))
            seconds = overflowed || carried ? Int.max : sum
            position &+= 1
        }
        return isNegative ? -seconds : seconds
    }
}

public extension HTTPDate {
    /// Reads the date of a cookie's `Expires` by RFC 6265bis §5.1.1, which takes far more than the formats of
    /// ``init(parsing:)``: a time (`h:m:s`), a day, a month's name, and a year (two digits: 1970–2069), in any order and
    /// between any separators; everything else, day names and time zones included, is skipped.
    ///
    /// `nil` when one of the four is missing or there's no such date (or it's before 1601).
    init?(parsingCookieDate value: RawSpan) {
        // What servers write.
        if let seconds = Self.imfFixdate(value) {
            self.init(secondsSince1970: seconds)
            return
        }
        var time: (Int, Int, Int)?
        var day: Int?, month: Int?, year: Int?
        var position = 0
        while position < value.byteCount {
            if Self.isCookieDateDelimiter(value.byte(at: position)) {
                position &+= 1
                continue
            }
            let start = position
            while position < value.byteCount, !Self.isCookieDateDelimiter(value.byte(at: position)) {
                position &+= 1
            }
            let token = value.extracting(start..<position)
            if time == nil, let found = Self.cookieTime(token) {
                time = found
                continue
            }
            let (number, digits) = Self.leadingNumber(token, from: 0)
            if day == nil, digits == 1 || digits == 2 {
                day = number
            } else if month == nil, token.byteCount >= 3, let found = Self.cookieMonth(token) {
                month = found
            } else if year == nil, digits >= 2, digits <= 4 {
                year = number < 70 ? number &+ 2000 : number < 100 ? number &+ 1900 : number
            }
        }
        guard let time, let day, let month, let year, year >= 1601 else { return nil }
        self.init(year: year, month: month, day: day, hour: time.0, minute: time.1, second: time.2)
    }

    private static func isCookieDateDelimiter(_ byte: UInt8) -> Bool {
        byte == 0x09 || byte >= 0x20 && byte <= 0x2F || byte >= 0x3B && byte <= 0x40 || byte >= 0x5B && byte <= 0x60
            || byte >= 0x7B && byte <= 0x7E
    }

    /// The digits at `start`, up to five of them (more than any field has), and how many.
    private static func leadingNumber(_ token: RawSpan, from start: Int) -> (value: Int, digits: Int) {
        var value = 0, digits = 0
        while start &+ digits < token.byteCount, digits < 5, case let digit = token.byte(at: start &+ digits) &- 0x30, digit <= 9 {
            value = value &* 10 &+ Int(digit)
            digits &+= 1
        }
        return (value, digits)
    }

    /// `h:m:s`, one or two digits each; what follows after a byte that isn't a digit is ignored.
    private static func cookieTime(_ token: RawSpan) -> (Int, Int, Int)? {
        let hour = leadingNumber(token, from: 0)
        guard hour.digits == 1 || hour.digits == 2, hour.digits < token.byteCount, token.byte(at: hour.digits) == 0x3A else { return nil }
        let minuteStart = hour.digits &+ 1
        let minute = leadingNumber(token, from: minuteStart)
        let minuteEnd = minuteStart &+ minute.digits
        guard minute.digits == 1 || minute.digits == 2, minuteEnd < token.byteCount, token.byte(at: minuteEnd) == 0x3A else { return nil }
        let second = leadingNumber(token, from: minuteEnd &+ 1)
        guard second.digits == 1 || second.digits == 2 else { return nil }
        return (hour.value, minute.value, second.value)
    }

    /// The month a token of at least three bytes begins with, in any case.
    private static func cookieMonth(_ token: RawSpan) -> Int? {
        // Capitalized, as `month(_:)` takes them; bytes that aren't letters match nothing either way.
        let letters = UInt32(token.byte(at: 0) & ~0x20) | UInt32(token.byte(at: 1) | 0x20) &<< 8 | UInt32(token.byte(at: 2) | 0x20) &<< 16
        let month = Self.month(letters)
        return month == 0 ? nil : month
    }
}
