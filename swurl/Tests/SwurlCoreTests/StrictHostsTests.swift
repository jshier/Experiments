import SwurlCore
import Testing

/// `--hsts`' list: the field's grammar and the file's, as curl reads both. (`SecureParityTests` compares whole commands.)
struct StrictHostsTests {
    private static let now = 1_800_000_000

    /// The list, as its file has it, after `field` from `host`.
    private func entries(_ field: String, host: String = "a.test", before: String = "") -> [String] {
        let hosts = StrictHosts()
        hosts.load(Array(before.utf8), now: Self.now)
        let field = Array(field.utf8), host = Array(host.utf8)
        hosts.receive(field.span.bytes, host: host.span.bytes, now: Self.now)
        return String(decoding: hosts.serialized(), as: UTF8.self).split(separator: "\n").dropFirst(2).map(String.init)
    }

    @Test(arguments: [
        ("max-age=60", ["a.test \"20270115 08:01:00\""]), ("MAX-AGE=60; IncludeSubDomains", [".a.test \"20270115 08:01:00\""]),
        ("max-age=\"60\"", ["a.test \"20270115 08:01:00\""]), (" ;; max-age = 60 ; preload", ["a.test \"20270115 08:01:00\""]),
        ("includeSubDomains; max-age=60;", [".a.test \"20270115 08:01:00\""]), ("max-age=60x", ["a.test \"20270115 08:01:00\""]),
        ("max-age=99999999999999999999999", ["a.test \"20290114 08:00:00\""]), ("max-age=0", []), ("max-age", []), ("max-age=", []), ("max-age=x", []),
        ("includeSubDomains", []), ("", []), ("max-age=1; max-age=2", []), ("includeSubDomains; includeSubDomains; max-age=1", []), ("max-age=\"60", []),
    ])
    func fields(_ field: String, _ expected: [String]) { #expect(entries(field) == expected) }

    @Test func whatChanges() {
        let before = "a.test \"unlimited\"\n"
        #expect(entries("max-age=60; includeSubDomains", before: before) == [".a.test \"20270115 08:01:00\""])
        #expect(entries("max-age=60", host: "A.TEST.", before: before) == ["a.test \"20270115 08:01:00\""])
        #expect(entries("max-age=0", before: before) == [])
        #expect(entries("max-age=x", before: before) == ["a.test \"unlimited\""])
        #expect(entries("max-age=0", host: "b.a.test", before: before) == ["a.test \"unlimited\""])
        #expect(entries("max-age=60", host: "127.0.0.1") == [])
        #expect(entries("max-age=60", host: "::1") == [])
    }

    @Test func files() {
        #expect(entries("", before: """
        # one
          .a.test "20300101 00:00:00"\r
        b.test. "20300101"
        c.test "20200101 00:00:00"
        d.test 20300101
        e.test  "20300101 00:00:00"
        f.test "20300101 00:00:00" more
        A.test "20310101 00:00:00"
        "unlimited"
        g.test "unlimited"
        """) == [".a.test \"20310101 00:00:00\"", "b.test \"20300101 00:00:00\"", "g.test \"unlimited\""])
    }

    @Test func whomItCovers() {
        let hosts = StrictHosts()
        hosts.load(Array("a.test \"20270115 08:00:01\"\n.b.test \"unlimited\"\n".utf8), now: Self.now)
        func covers(_ host: String, _ now: Int = Self.now) -> Bool {
            let host = Array(host.utf8)
            return hosts.contains(host.span.bytes, now: now)
        }
        #expect(covers("a.test") && covers("A.TEST.") && covers("b.test") && covers("x.b.test") && covers("y.x.B.test"))
        #expect(!covers("x.a.test") && !covers("xb.test") && !covers("test") && !covers("") && !covers("."))
        #expect(!covers("a.test", Self.now + 1) && covers("b.test", Self.now + 1))
    }

    /// The oldest makes room for the thousand and first.
    @Test func howManyThereCanBe() {
        let hosts = StrictHosts()
        hosts.load((0...1000).flatMap { Array("h\($0).test \"unlimited\"\n".utf8) }, now: Self.now)
        let kept = [0, 1, 1000].map { number in
            let host = Array("h\(number).test".utf8)
            return hosts.contains(host.span.bytes, now: Self.now)
        }
        #expect(kept == [false, true, true])
    }
}
