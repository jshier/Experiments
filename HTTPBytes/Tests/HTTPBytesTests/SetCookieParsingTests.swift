import Bytes
import HTTPBytes
import Testing

@Suite struct SetCookieParsingTests {
    /// A cookie's parts as text, for comparing.
    static func parse(_ field: String) -> String? {
        let bytes = Array(field.utf8)
        guard let cookie = HTTPSetCookie(parsing: bytes.span.bytes) else { return nil }
        func text(_ span: RawSpan) -> String {
            var bytes: [UInt8] = []
            for offset in 0..<span.byteCount {
                bytes.append(span.byte(at: offset))
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        var parts = ["\(text(cookie.name))=\(text(cookie.value))"]
        if let domain = cookie.domain { parts.append("domain \(text(domain))") }
        if let path = cookie.path { parts.append("path \(text(path))") }
        if let maxAge = cookie.maxAge { parts.append("age \(maxAge)") }
        if let expires = cookie.expires { parts.append("expires \(expires.secondsSince1970)") }
        if cookie.isSecure { parts.append("secure") }
        if cookie.isHTTPOnly { parts.append("httponly") }
        if let sameSite = cookie.sameSite { parts.append("\(sameSite)") }
        if cookie.isPartitioned { parts.append("partitioned") }
        return parts.joined(separator: "|")
    }

    @Test(arguments: [
        ("a=1", "a=1"), (" a = 1 ", "a=1"), ("a=", "a="), ("a=\"b c\"", "a=\"b c\""), ("a=b=c", "a=b=c"), ("a b=\u{E9}", "a b=\u{E9}"),
        ("a=1;", "a=1"), ("a=1;;;Secure", "a=1|secure"), ("a=1; =; =x; x", "a=1"), ("a=1\t; Secure\t", "a=1|secure"),
        ("a=1; DOMAIN=.Example.com; pAtH=/x; SECURE; httpONLY; SameSite=LAX; Partitioned",
         "a=1|domain .Example.com|path /x|secure|httponly|lax|partitioned"),
        ("a=1; Secure=no; HttpOnly=0", "a=1|secure|httponly"), ("a=1; Domain; Path; Max-Age; Expires; SameSite", "a=1"),
        ("a=1; Domain=; Domain=b.c; Domain=", "a=1|domain b.c"), ("a=1; Path=/x; Path=y", "a=1|path /x"), ("a=1; Path=\"/x\"", "a=1|path \"/x\""),
        ("a=1; Path=\"", "a=1"), ("a=1; Max-Age=60; Max-Age=6x", "a=1|age 60"), ("a=1; Max-Age=-5", "a=1|age -5"),
        ("a=1; Max-Age=\"7\"", "a=1|age 7"), ("a=1; Max-Age=99999999999999999999", "a=1|age 9223372036854775807"),
        ("a=1; Max-Age=-99999999999999999999", "a=1|age -9223372036854775807"), ("a=1; Max-Age=-; Max-Age=\"; Max-Age=\"\"", "a=1"),
        ("a=1; SameSite=None; SameSite=other", "a=1|none"), ("a=1; Expires=never", "a=1"),
        ("a=1; Expires=Sun, 06 Nov 1994 08:49:37 GMT", "a=1|expires 784111777"),
    ])
    func cookiesAreRead(field: String, expected: String) {
        #expect(Self.parse(field) == expected)
    }

    @Test(arguments: ["", ";", "=", "=1", " =1", "a", "a; b=1", "; a=1", "a\tb=1", "a=1\t2", "a=1\0", "a=1; x=\u{7F}", "a=1; \u{1}", "a=1\r\nb=2"])
    func malformedCookiesAreIgnored(field: String) {
        #expect(Self.parse(field) == nil)
    }

    @Test func namesAndValuesAreLimited() {
        let value = String(repeating: "x", count: 4095)
        #expect(Self.parse("a=" + value) != nil)
        #expect(Self.parse("a=" + value + "; Path=/") != nil)
        #expect(Self.parse("a=" + value + "x") == nil)
    }

    @Test(arguments: [
        ("Sun, 06 Nov 1994 08:49:37 GMT", 784_111_777), ("Sunday, 06-Nov-94 08:49:37 GMT", 784_111_777), ("Sun Nov  6 08:49:37 1994", 784_111_777),
        // The day name is skipped, right or wrong; so are zones.
        ("Mon, 06-nov-1994 8:49:37 EST", 784_111_777), ("08:49:37 1994 november 6", 784_111_777), ("08:49:37 6 1994 november", 784_111_777),
        ("6 Nov 94 08:49:37.5", 784_111_777), ("Thu, 01-Jan-70 00:00:00 GMT", 0), ("1 Jan 69 0:0:0", 3_124_224_000),
        ("1 Jan 1601 00:00:00", -11_644_473_600), ("1 Jan 1600 00:00:00", nil), ("31 Feb 2030 00:00:00", nil), ("0 Jan 2030 00:00:00", nil),
        ("1 Jan 2030 24:00:00", nil), ("1 Jan 2030 00:60:00", nil), ("1 Jan 2030", nil), ("1 Jan 00:00:00", nil), ("Jan 2030 00:00:00", nil),
        ("1 Jan 20300 00:00:00", nil), ("1 Jan 2030 000:00:00", nil), ("", nil), (";;", nil),
    ] as [(String, Int64?)])
    func cookieDatesAreRead(text: String, expected: Int64?) {
        let bytes = Array(text.utf8)
        #expect(HTTPDate(parsingCookieDate: bytes.span.bytes)?.secondsSince1970 == expected)
    }

    @Test func everyCutAndByteIsRead() {
        let field = Array("name=value; Domain=.example.com; Path=/x; Max-Age=\"60\"; Expires=Wed, 21-Oct-2037 07:28:00 GMT; SameSite=Lax; HttpOnly".utf8)
        for count in 0...field.count {
            let isRead = HTTPSetCookie(parsing: field.span.bytes.extracting(0..<count)) != nil
            #expect(isRead == (count >= 5))
        }
        for offset in field.indices {
            for byte in Array(0...0x20) + [0x22, 0x2C, 0x3A, 0x3B, 0x3D, 0x7F, 0x80, 0xFF] as [UInt8] {
                var changed = field
                changed[offset] = byte
                let isRead = HTTPSetCookie(parsing: changed.span.bytes) != nil
                if byte < 0x20 && byte != 0x09 || byte == 0x7F { #expect(!isRead) }
            }
        }
    }
}
