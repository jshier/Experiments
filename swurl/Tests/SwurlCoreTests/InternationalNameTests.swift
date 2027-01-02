import Bytes
import HTTPBytes
import SwurlCore
import Testing

/// Names in any script, and what curl makes of them (8.24.0 with AppleIDN, in a UTF-8 locale).
struct InternationalNameTests {
    private static let names: [(String, String?)] = [
        ("bücher.example", "xn--bcher-kva.example"), ("BÜCHER.EXAMPLE", "xn--bcher-kva.example"), ("bu\u{308}cher.example", "xn--bcher-kva.example"),
        ("straße.example", "xn--strae-oqa.example"), ("ς.example", "xn--3xa.example"), ("中国。中国", "xn--fiqs8s.xn--fiqs8s"), ("😀.example", "xn--e28h.example"),
        ("ｅｘａｍｐｌｅ．test", "example.test"), ("１２７.0.0.1", "127.0.0.1"), ("a\u{200D}b.example", "xn--ab-m1t.example"), ("a\u{AD}b.example", "ab.example"),
        ("ü_b.example", "xn--_b-wka.example"), ("א1.example", "xn--1-zhc.example"), ("ü.", "xn--tda."), ("a＃b.example", "a#b.example"),
        (String(repeating: "ü", count: 50) + ".example", "xn--td" + String(repeating: "a", count: 50) + ".example"),
        // As they are.
        ("example.test", "example.test"), ("EXAMPLE", "EXAMPLE"), ("a b", "a b"), ("", ""),
        // None.
        ("\u{301}a.example", nil), ("a‥b.example", nil), ("ü..example", nil), ("-ü.example", nil), ("ü-.example", nil), ("üa--b.example", nil), ("xn--ü.example", nil),
        ("אa.example", nil), ("\u{AD}", nil), (String(repeating: "ü", count: 60) + ".example", nil), ("ü." + String(repeating: "abcdefghi.", count: 26) + "example", nil),
        (String(repeating: "ü", count: 100_000), nil),
    ]

    @Test func forms() {
        for (name, ascii) in Self.names {
            #expect(InternationalName.ascii(Array(name.utf8).span.bytes) == ascii.map { Array($0.utf8) }, "\(name.prefix(100))")
        }
        // No UTF-8, whatever the locale.
        for name in [[0xFF], [0x62, 0xFC, 0x63, 0x68, 0x65, 0x72], [0xC3]] as [[UInt8]] { #expect(InternationalName.ascii(name.span.bytes) == nil, "\(name)") }
    }

    @Test func urls() throws {
        for (text, normal) in [
            ("bücher.example", "http://xn--bcher-kva.example/"), ("https://u:p@BÜCHER.example:81/ä?ö#ü", "https://u:p@xn--bcher-kva.example:81/ä?ö#ü"),
            ("http://b%C3%BCcher.example/", "http://xn--bcher-kva.example/"), ("http://１２７.1/", "http://127.0.0.1/"), ("http://example.test/ü", "http://example.test/ü"),
            ("http://" + String(repeating: "ü.", count: 31) + "de", "http://" + String(repeating: "xn--tda.", count: 31) + "de/"),
        ] {
            let url = try HTTPURL(inAnyScript: Array(text.utf8).span.bytes)
            #expect(String(decoding: url.bytes, as: UTF8.self) == normal)
        }
        for (text, reason) in [("http://-ü/", HTTPURLError.internationalizedHost), ("http://a＃b.example/", .invalidHost), ("http://a％b.example/", .invalidHost), ("http://ü b/", .invalidHost), ("http://ü:x/", .invalidPort)] {
            #expect(throws: reason, "\(text)") { _ = try HTTPURL(inAnyScript: Array(text.utf8).span.bytes) }
        }
    }

    /// A route's names are those of URLs.
    @Test func routes() {
        let route = ConnectionOptions.Route(host: Array("bücher.example".utf8), port: 1, targetHost: Array("-ü".utf8), targetPort: 2)
        #expect(route.host == Array("xn--bcher-kva.example".utf8) && route.targetHost == Array("-ü".utf8))
    }
}
