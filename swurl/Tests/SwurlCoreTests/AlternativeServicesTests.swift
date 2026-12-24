import SwurlCore
import Testing

/// `--alt-svc`'s list: the field's grammar and the file's, as curl reads both. (`SecureParityTests` compares whole commands.)
struct AlternativeServicesTests {
    private static let now = 1_800_000_000
    /// In a day, the usual time.
    private static let day = "\"20270116 08:00:00\" 0 0"

    /// The list, as its file has it, after `field` from `host`.
    private func entries(_ field: String, host: String = "a.test", version: AlternativeServices.Version = .http2, before: String = "") -> [String] {
        let services = AlternativeServices()
        services.load(Array(before.utf8), now: Self.now)
        let field = Array(field.utf8), host = Array(host.utf8)
        services.receive(field.span.bytes, host: host.span.bytes, port: 443, version: version, now: Self.now)
        return lines(services)
    }

    private func lines(_ services: AlternativeServices) -> [String] {
        String(decoding: services.serialized(), as: UTF8.self).split(separator: "\n").dropFirst(2).map(String.init)
    }

    @Test(arguments: [
        ("h3=\":443\"", ["h2 a.test 443 h3 a.test 443 \(day)"]), ("H3 = \":443\"", []), ("h3 =\":443\"", ["h2 a.test 443 h3 a.test 443 \(day)"]),
        ("h3=\":8443\"; ma=60; persist=1", ["h2 a.test 443 h3 a.test 8443 \"20270115 08:01:00\" 1 0"]),
        ("h3=\"b.test:1\", h2=\"[::1]:2\"", ["h2 a.test 443 h3 b.test 1 \(day)", "h2 a.test 443 h2 [::1] 2 \(day)"]),
        ("h3-29=\":1\", http/1.1=\":2\", %683=\":3\"", ["h2 a.test 443 h1 a.test 2 \(day)", "h2 a.test 443 h3 a.test 3 \(day)"]),
        ("h3=\":1\"; ma=\"60\" ; x=y, h2=\":2\";ma=x, h2=\":3\"", ["h2 a.test 443 h3 a.test 1 \"20270115 08:01:00\" 0 0", "h2 a.test 443 h2 a.test 2 \(day)", "h2 a.test 443 h2 a.test 3 \(day)"]),
        ("h3=\":1\"; ma=99999999999", ["h2 a.test 443 h3 a.test 1 \"20290114 08:00:00\" 0 0"]), ("h3=\":65536\"", []), ("h3=\":x\"", []), ("h3=\"a b:1\"", []),
        ("h3=:443", []), ("h3=\":443", []), ("h3", []), ("", []), ("clear", []), ("h3=\"[z z]:1\"", []), ("h3=\":1\", clear", ["h2 a.test 443 h3 a.test 1 \(day)"]),
    ])
    func fields(_ field: String, _ expected: [String]) { #expect(entries(field) == expected) }

    @Test func whatChanges() {
        let before = "h1 a.test 443 h2 b.test 1 \"20301231 10:00:00\" 1 0\nh2 c.test 443 h3 c.test 443 \"20301231 10:00:00\" 0 0\n"
        let other = "h2 c.test 443 h3 c.test 443 \"20301231 10:00:00\" 0 0"
        #expect(entries("h3=\":443\"", host: "A.test.", before: before) == [other, "h2 A.test 443 h3 A.test 443 \(Self.day)"])
        #expect(entries(" Clear ; x", before: before) == [other])
        // What says nothing that's understood changes nothing.
        #expect(entries("h9=\":443\"", before: before).count == 2)
    }

    @Test func files() {
        let services = AlternativeServices()
        let good = "h2 a.test 443 h3 b.test 8443 \"20301231 10:00:00\" 0 0"
        services.load(Array("""
          \(good)
        # \(good)
        \(good) x
        \(good.dropLast())1
        h2 a.test 443 h3 b.test 8443 "20191231 10:00:00" 0 0
        h2 a.test 443 h9 b.test 8443 "20301231 10:00:00" 0 0
        h2  a.test 443 h3 b.test 8443 "20301231 10:00:00" 0 0
        h3 [::1]. 443 h1 [::2] 1 "20301231 10:00:00" 1 0
        h3 [::1] 443 h1 [::2] 1 "20301231 10:00:00" 1 0\r

        """.utf8), now: Self.now)
        #expect(lines(services).contains(good) && lines(services).last == "h3 [::1] 443 h1 [::2] 1 \"20301231 10:00:00\" 1 0")
        #expect(lines(services).filter { $0 == good }.count == 1)
    }

    @Test func lookups() {
        let services = AlternativeServices(), host = Array("A.TEST.".utf8), other = Array("b.test".utf8)
        services.load(Array("h1 a.test 443 h3 one 1 \"20301231 10:00:00\" 0 0\nh2 a.test 443 h2 two 2 \"20270115 08:01:00\" 0 0\n".utf8), now: Self.now)
        func found(_ versions: [AlternativeServices.Version], _ allowed: [AlternativeServices.Version], _ port: UInt16 = 443, now: Int = Self.now) -> UInt16? {
            services.alternative(to: host.span.bytes, port, from: versions, allowing: allowed, now: now)?.port
        }
        #expect(services.alternative(to: other.span.bytes, 443, from: [.http1], allowing: [.http3], now: Self.now) == nil)
        #expect(found([.http2, .http1], [.http1, .http2, .http3]) == 2)
        #expect(found([.http2, .http1], [.http3]) == 1)
        #expect(found([.http1], [.http1, .http2]) == nil)
        #expect(found([.http2], [.http2], 444) == nil)
        #expect(found([.http2, .http1], [.http1, .http2, .http3], now: Self.now + 61) == 1)
    }
}
