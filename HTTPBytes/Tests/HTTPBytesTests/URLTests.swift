import Bytes
import HTTPBytes
import Testing

/// A string's scalars as bytes: `\u{E9}` is the byte 0xE9.
private func latin1(_ text: String) -> [UInt8] { text.unicodeScalars.map { UInt8($0.value) } }

private func latin1(_ bytes: RawSpan) -> String {
    var text = ""
    for offset in 0..<bytes.byteCount {
        text.unicodeScalars.append(Unicode.Scalar(bytes.byte(at: offset)))
    }
    return text
}

private func latin1(optional bytes: RawSpan?) -> String? {
    if let bytes { return latin1(bytes) }
    return nil
}

/// A URL as parsed, as text. Out of line, for loops: a `HTTPURL` from a throwing call in a loop crashes Swift 6.4's
/// optimizer (CopyPropagation, "Found over consume"), and so does `resolve` inlined.
@inline(never)
private func normalized(_ text: String) throws -> String {
    let url = try parse(text)
    return latin1(url.bytes)
}

private func parse(
    _ text: String, defaultScheme: HTTPURL.Scheme? = .http, options: HTTPURL.Options = []
) throws(HTTPURLError) -> HTTPURL {
    let bytes = latin1(text)
    return try HTTPURL(parsing: bytes.span.bytes, defaultScheme: defaultScheme, options: options)
}

@inline(never)
private func resolve(_ base: HTTPURL, _ reference: String, options: HTTPURL.Options = []) throws(HTTPURLError) -> String {
    let bytes = latin1(reference)
    // (Bound first: without optimization, Swift 6.4 releases the unfinished result of a throwing call whose span is taken in the same expression.)
    let url = try base.resolving(bytes.span.bytes, options: options)
    return latin1(url.bytes)
}

/// What `body` writes, which must be exactly `count` bytes.
private func written(_ count: Int, _ body: (inout AlignedBytesWriter) throws(BytesError) -> Void) throws -> String {
    let bytes = try [UInt8](alignedByteCapacity: count, writing: body)
    #expect(bytes.count == count)
    return latin1(bytes.span.bytes)
}

private func requestTarget(_ url: HTTPURL) throws -> String {
    try written(url.requestTargetByteCount) { writer throws(BytesError) in try url.writeRequestTarget(to: &writer) }
}

private func host(_ url: HTTPURL) throws -> String {
    let host = try written(url.hostByteCount) { writer throws(BytesError) in try url.writeHost(to: &writer) }
    // The same in one piece, unless a zone is left out.
    #expect((url.hostWithPort == nil) == (url.zoneID != nil))
    if let whole = url.hostWithPort { #expect([UInt8](copying: whole) == Array(host.utf8)) }
    return host
}

private func decoded(_ text: String, isQuery: Bool) throws -> String {
    let bytes = latin1(text).map { isQuery && $0 == 0x2B ? 0x20 : $0 }
    let decoded = try [UInt8](alignedByteCapacity: bytes.count) { writer throws(BytesError) in
        try HTTPPercentEncoding.decodeLeniently(bytes.span.bytes, to: &writer)
    }
    return latin1(decoded.span.bytes)
}

private func encoded(_ text: String, isQuery: Bool) throws -> String {
    let bytes = latin1(text)
    let count = HTTPPercentEncoding.normalizedByteCount(bytes.span.bytes, spacesAsPlus: isQuery)
    return try written(count) { writer throws(BytesError) in
        try HTTPPercentEncoding.normalize(bytes.span.bytes, spacesAsPlus: isQuery, to: &writer)
    }
}

private extension CurlURLFlags {
    var defaultScheme: HTTPURL.Scheme? { contains(.defaultHTTPS) ? .https : contains(.guess) ? .http : nil }

    var options: HTTPURL.Options {
        var options: HTTPURL.Options = []
        if contains(.encode) { options.insert(.percentEncodes) }
        if contains(.allowSpace) { options.insert(.allowsSpaces) }
        if contains(.pathAsIs) { options.insert(.pathAsIs) }
        return options
    }
}

/// A URL's parts as `curl_url_get` gives them with some flags.
private struct CurlParts {
    let scheme: String?, user: String?, password: String?, host: String, zone: String?, port: String?
    let path: String, query: String?, fragment: String?

    init(_ url: HTTPURL, wasGuessed: Bool, _ flags: CurlURLFlags) throws {
        func part(_ bytes: String?, isQuery: Bool = false) throws -> String? {
            guard var text = bytes else { return nil }
            if flags.contains(.decode) { text = try decoded(text, isQuery: isQuery) }
            return flags.contains(.encode) ? try encoded(text, isQuery: isQuery) : text
        }
        scheme = wasGuessed && flags.contains(.noGuess) ? nil : "\(url.scheme.name)"
        user = try part(latin1(optional: url.user))
        password = try part(latin1(optional: url.password))
        host = url.hostKind == .ipv6 ? "[" + latin1(url.host) + "]" : latin1(url.host)
        zone = latin1(optional: url.zoneID)
        let isDefault = url.port == url.scheme.defaultPort
        port = url.hasExplicitPort && !(isDefault && flags.contains(.noDefaultPort)) || flags.contains(.defaultPort) ? "\(url.port)" : nil
        path = try part(latin1(url.path)) ?? ""
        let empty = flags.contains(.getEmpty)
        query = try part(latin1(optional: url.query), isQuery: true).flatMap { $0.isEmpty && !empty ? nil : $0 }
        fragment = try part(latin1(optional: url.fragment)).flatMap { $0.isEmpty && !empty ? nil : $0 }
    }

    /// `scheme | user | password | options | host zone | port | path | query | fragment`, as lib1560.c prints them.
    var list: String {
        [
            scheme ?? "[10]", user ?? "[11]", password ?? "[12]", "[13]", zone.map { host + " " + $0 } ?? host, port ?? "[15]", path,
            query ?? "[16]", fragment ?? "[17]",
        ].joined(separator: " | ")
    }

    var url: String {
        var text = scheme.map { $0 + "://" } ?? ""
        if let user { text += user + (password.map { ":" + $0 } ?? "") + "@" }
        text += zone.map { host.dropLast() + "%25" + $0 + "]" } ?? host
        if let port { text += ":" + port }
        text += path
        if let query { text += "?" + query }
        if let fragment { text += "#" + fragment }
        return text
    }
}

@Suite struct URLTests {
    /// Without its name and password a URL is as if it never had any.
    @Test(arguments: [
        ("http://u:p@h", "http://h"), ("https://u@h:8443/a?b#c", "https://h:8443/a?b#c"), ("http://:p@h/", "http://h/"), ("http://@h/", "http://h/"),
        ("http://u:a-long-password-longer-than-the-rest@h", "http://h"), ("http://u:p@[fe80::1%25en0]:81/x", "http://[fe80::1%25en0]:81/x"),
        ("http://u:p@127.1/x?y", "http://127.1/x?y"), ("http://h/u:p@x", "http://h/u:p@x"),
    ])
    func userInfoRemoved(_ given: String, _ expected: String) throws {
        var url = try parse(given)
        let original = url
        url.removeUserInfo()
        #expect(try url == parse(expected))
        #expect(latin1(optional: url.user) == nil && latin1(optional: url.password) == nil)
        // (A copy keeps its own.)
        #expect(try original == parse(given))
        let target = try requestTarget(url), name = try host(url)
        #expect(try target == requestTarget(original) && name == host(original))
    }

    // MARK: Published cases

    /// curl's URLs, by their parts and whole.
    @Test(arguments: [(CurlURLCases.parts, true), (CurlURLCases.urls, false)])
    func curlURLs(cases: [CurlURLCase], isParts: Bool) throws {
        #expect(cases.count > 100)
        for test in cases {
            let result = Result { () throws(HTTPURLError) in
                try parse(test.input, defaultScheme: test.set.defaultScheme, options: test.set.options)
            }
            let wasGuessed = !test.input.contains("://")
            let actual: Result<String, HTTPURLError>
            switch result {
            case let .success(url):
                let parts = try CurlParts(url, wasGuessed: wasGuessed, test.get)
                actual = .success(isParts ? parts.list : parts.url)
            case let .failure(error): actual = .failure(error)
            }
            #expect(actual == test.expected, "\(test.input)")
        }
    }

    /// curl's references, resolved.
    @Test func curlReferences() throws {
        for test in CurlURLCases.references {
            let base = try parse(test.base, defaultScheme: nil)
            #expect(try resolve(base, test.reference, options: test.set.options) == test.resolved, "\(test.base) + \(test.reference)")
        }
    }

    /// RFC 3986 §5.4's examples, all of them. `nil`: refused, as by curl, since only `http` and `https` with slashes are
    /// URLs here (the RFC's strict answers are `g:h` and `http:g`).
    @Test(arguments: [
        // §5.4.1, normal examples.
        ("g:h", nil), ("g", "http://a/b/c/g"), ("./g", "http://a/b/c/g"), ("g/", "http://a/b/c/g/"), ("/g", "http://a/g"),
        ("//g", "http://g/"), ("?y", "http://a/b/c/d;p?y"), ("g?y", "http://a/b/c/g?y"), ("#s", "http://a/b/c/d;p?q#s"),
        ("g#s", "http://a/b/c/g#s"), ("g?y#s", "http://a/b/c/g?y#s"), (";x", "http://a/b/c/;x"), ("g;x", "http://a/b/c/g;x"),
        ("g;x?y#s", "http://a/b/c/g;x?y#s"), ("", "http://a/b/c/d;p?q"), (".", "http://a/b/c/"), ("./", "http://a/b/c/"),
        ("..", "http://a/b/"), ("../", "http://a/b/"), ("../g", "http://a/b/g"), ("../..", "http://a/"), ("../../", "http://a/"),
        ("../../g", "http://a/g"),
        // §5.4.2, abnormal examples.
        ("../../../g", "http://a/g"), ("../../../../g", "http://a/g"), ("/./g", "http://a/g"), ("/../g", "http://a/g"),
        ("g.", "http://a/b/c/g."), (".g", "http://a/b/c/.g"), ("g..", "http://a/b/c/g.."), ("..g", "http://a/b/c/..g"),
        ("./../g", "http://a/b/g"), ("./g/.", "http://a/b/c/g/"), ("g/./h", "http://a/b/c/g/h"), ("g/../h", "http://a/b/c/h"),
        ("g;x=1/./y", "http://a/b/c/g;x=1/y"), ("g;x=1/../y", "http://a/b/c/y"), ("g?y/./x", "http://a/b/c/g?y/./x"),
        ("g?y/../x", "http://a/b/c/g?y/../x"), ("g#s/./x", "http://a/b/c/g#s/./x"), ("g#s/../x", "http://a/b/c/g#s/../x"),
        ("http:g", nil),
    ] as [(String, String?)])
    func rfc3986References(reference: String, resolved: String?) throws {
        let base = try parse("http://a/b/c/d;p?q")
        #expect((try? resolve(base, reference)) == resolved)
        #expect((try? resolve(base, reference, options: .redirect)) == resolved)
    }

    // MARK: What a client sends

    /// Checked against curl 8.24.0's request line and `Host`.
    @Test(arguments: [
        ("example.com", "/", "example.com"),
        ("http://EXAMPLE.com:18080/a%2fb/\u{C3}\u{A9}%7e?\u{C3}\u{A9}%c3#x", "/a%2Fb/%C3%A9%7E?\u{C3}\u{A9}%c3", "EXAMPLE.com:18080"),
        ("http://127.1:18080/x?", "/x?", "127.0.0.1:18080"), ("http://127.1:18080?#", "/?", "127.0.0.1:18080"),
        ("http://a:80/", "/", "a"), ("https://a:80/", "/", "a:80"), ("https://a:443/", "/", "a"), ("http://a:/", "/", "a"),
        ("http://[::1%25lo0]:18080/?q", "/?q", "[::1]:18080"), ("http://u:p@[::1]/%zz", "/%zz", "[::1]"),
    ])
    func requests(text: String, target: String, hostField: String) throws {
        let url = try parse(text)
        #expect(try requestTarget(url) == target)
        #expect(try host(url) == hostField)
        #expect(latin1(optional: url.requestTarget) == nil || latin1(optional: url.requestTarget) == target)
    }

    /// A redirect as curl 8.24.0 follows it ("Issue another request to this URL").
    @Test(arguments: [
        ("http://h/r?x", "foo?", "http://h/foo"), ("http://h/r?x", "foo?#", "http://h/foo"), ("http://h/r?x", "//i:1/a%2f?x", "http://i:1/a%2F?x"),
        ("http://h/r?x=%23n", "#new", "http://h/r?x=%23n#new"), ("http://h/r#keep", "foo", "http://h/foo"),
        ("http://h/r", "http://h/q?a\u{C3}\u{A9}", "http://h/q?a%C3%A9"), ("http://u:p@h/r", "x", "http://u:p@h/x"),
        ("http://h/\u{E9}/r?\u{E9}", "a b?c d#e f", "http://h/%E9/a%20b?c+d#e+f"), ("http://h/\u{E9}?\u{E9}", "#a b?c d", "http://h/%E9?%E9#a%20b?c+d"),
        ("http://h/", "http://i/a b?c d#e f", "http://i/a%20b?c+d#e%20f"), ("http://h/r", "\ta\u{0}", "http://h/%09a%00"),
        ("https://h/r", "//i", "https://i/"), ("https://h/r", "HTTP://i", "http://i/"),
    ])
    func redirects(base: String, location: String, resolved: String) throws {
        #expect(try resolve(parse(base), location, options: .redirect) == resolved)
    }

    /// A path kept as it is loses its dot segments only when a reference replaces part of the URL, as with curl.
    @Test func pathAsIs() throws {
        let url = try parse("http://h/a/../b/./c", options: .pathAsIs)
        #expect(latin1(url.path) == "/a/../b/./c")
        #expect(try resolve(url, "", options: .pathAsIs) == "http://h/a/../b/./c")
        #expect(try resolve(url, "#f", options: .pathAsIs) == "http://h/b/c#f")
        #expect(try resolve(url, "../d", options: .pathAsIs) == "http://h/d")
        #expect(try resolve(url, "http://h/x/../y", options: .pathAsIs) == "http://h/x/../y")
    }

    @Test func credentials() throws {
        let url = try parse("http://u%zz%41:p%3a:x@h:1/a?b#c")
        #expect(latin1(optional: url.user) == "u%zz%41")
        #expect(latin1(optional: url.password) == "p%3a:x")
        #expect(try written(url.byteCountWithoutUserInfo) { writer throws(BytesError) in try url.writeWithoutUserInfo(to: &writer) }
            == "http://h:1/a?b#c")
        #expect(throws: HTTPURLError.invalidHost) { _ = try parse("http://a@b@c/") }
        let plain = try parse("h")
        #expect(latin1(optional: plain.user) == nil && latin1(optional: plain.password) == nil)
        #expect(plain.byteCountWithoutUserInfo == "http://h/".utf8.count)
    }

    @Test func sameOrigin() throws {
        let url = try parse("http://a.example/x")
        #expect(try url.hasSameOrigin(as: parse("http://u@A.EXAMPLE:80/y?z")))
        for other in ["https://a.example/", "http://a.example:81/", "http://b.example/", "http://a.example./"] {
            #expect(try !url.hasSameOrigin(as: parse(other)))
        }
        #expect(try !parse("https://a:80").hasSameOrigin(as: parse("http://a")))
        let zoned = try parse("http://[fe80::1%25en0]")
        #expect(try zoned.hasSameOrigin(as: parse("http://[FE80:0::1%25EN0]:80")))
        #expect(try !zoned.hasSameOrigin(as: parse("http://[fe80::1%25en1]")))
        #expect(try !zoned.hasSameOrigin(as: parse("http://[fe80::1]")))
    }

    /// Differences from curl: only `http` is guessed, and only `http` and `https` are read.
    @Test func schemes() throws {
        #expect(try latin1(parse("ftp.example.com/x").bytes) == "http://ftp.example.com/x")
        #expect(throws: HTTPURLError.unsupportedScheme) { _ = try parse("ftp://example.com/x") }
        let text = Array("gopher://x".utf8), host = Array("host:80".utf8)
        #expect(latin1(optional: HTTPURL.scheme(of: text.span.bytes)) == "gopher")
        #expect(latin1(optional: HTTPURL.scheme(of: host.span.bytes)) == nil)
    }

    @Test func lengthLimit() throws {
        var longest = [UInt8](repeating: 0x61, count: HTTPURL.maximumByteCount)
        longest[1] = 0x2F
        #expect(try HTTPURL(parsing: longest.span.bytes).path.byteCount == HTTPURL.maximumByteCount - 1)
        longest.append(0x61)
        #expect(throws: HTTPURLError.tooLong) { _ = try HTTPURL(parsing: longest.span.bytes) }
    }

    // MARK: Numeric hosts

    /// Every pattern of zero and nonzero groups: written in RFC 5952's form and read back.
    @Test func ipv6Forms() throws {
        for pattern in 0..<256 {
            let groups = (0..<8).map { pattern >> $0 & 1 == 0 ? "0" : "a\($0)" }
            let url = try parse("http://[" + groups.joined(separator: ":") + "]/")
            let expected = (0..<8).reduce(UInt128(0)) { value, index in value << 16 | (pattern >> index & 1 == 0 ? 0 : 0xA0 + UInt128(index)) }
            #expect(IPAddress(ipv6: url.host) == IPAddress(ipv6: expected), "\(latin1(url.host))")
            // The longest run of zeros, if there are two or more, is `::`.
            let runs = String(groups.map { $0 == "0" ? "0" : "x" }).split(separator: "x")
            #expect(latin1(url.host).contains("::") == runs.contains { $0.count > 1 })
            #expect(!latin1(url.host).contains(":::"))
        }
    }

    // MARK: Text that's normal already

    /// Whether `text`, which starts with `http`, is read as it is with another spelling of the scheme, which is never normal already: the same
    /// URL or error, and the same parts.
    private static func isReadAlike(_ text: [UInt8], _ options: HTTPURL.Options) -> Bool {
        func read(_ text: [UInt8]) -> Result<HTTPURL, HTTPURLError> {
            Result { () throws(HTTPURLError) in try HTTPURL(parsing: text.span.bytes, options: options) }
        }
        let given = read(text), respelled = read([0x48] + text.dropFirst())
        guard given == respelled else { return false }
        guard case let .success(a) = given, case let .success(b) = respelled else { return true }
        return a.hashValue == b.hashValue && latin1(a.path) == latin1(b.path) && latin1(optional: a.query) == latin1(optional: b.query)
            && latin1(optional: a.fragment) == latin1(optional: b.fragment) && a.hasExplicitPort == b.hasExplicitPort
    }

    @Test(arguments: [
        "http://a/", "https://a/", "http://h.example/p", "https://www.example.com/a/b.c/.d/..e/f?q=1&r=a%20b/../c#x?y/.", "https://h/a?b?c#", "https://h/?#", "https://h/#?",
        "http://h:8080/a%2Fb", "https://h:443/", "https://h:0443/", "https://h:65536/", "https://h:/", "https://1.2.3.4/", "https://1a/", "https://h./", "https://h../",
        "https://h", "https://h?q", "https://h/a/./b", "https://h/a/..", "https://h/%2e/a", "https://h/a%2f", "https://h/?%2f", "https://user@h/", "https://h/@", "https:///h/",
    ])
    func normalText(_ text: String) {
        let bytes = Array(text.utf8)
        for options in Self.optionSets {
            #expect(Self.isReadAlike(bytes, options), "\(options)")
        }
        for options in [[], .redirect] as [HTTPURL.Options] {
            // Each byte in each place after the scheme (which would be part of the host otherwise, and that keeps its case).
            for offset in (text.hasPrefix("https") ? 8 : 7)..<bytes.count {
                for value in UInt8.min...UInt8.max {
                    var changed = bytes
                    changed[offset] = value
                    if !Self.isReadAlike(changed, options) { Issue.record("\(latin1(changed.span.bytes)), \(options)") }
                }
            }
        }
    }

    /// Hosts, paths, and queries of every length around those of the blocks that are read at once, with what matters at every place.
    @Test func normalTextLengths() {
        let ends = ["", "/", "?", "#", "/.", "/..", "/./", "%2E", " ", "\u{E9}", ":", ":81/"].map(latin1)
        for (start, longest) in [("http://", 70), ("https://", 70), ("https://h/", 140), ("https://h/?", 140)] {
            for count in 0...longest {
                let filler = [UInt8](repeating: 0x61, count: count)
                for end in ends {
                    for rest in ["", "/b?c/.d", "%zz#/../"] {
                        let text = Array(start.utf8) + filler + end + Array(rest.utf8)
                        for options in [[], .redirect] as [HTTPURL.Options] where !Self.isReadAlike(text, options) {
                            Issue.record("\(latin1(text.span.bytes)), \(options)")
                        }
                    }
                }
            }
        }
    }

    // MARK: Hostile input

    /// What every URL that parses must be: its own normal form, with parts that make it up.
    static func check(_ bytes: [UInt8], _ options: HTTPURL.Options, parts: Bool) throws {
        guard let url = try? HTTPURL(parsing: bytes.span.bytes, options: options) else { return }
        #expect(try HTTPURL(parsing: url.bytes, defaultScheme: nil, options: options) == url)
        #expect(url.host.byteCount > 0 && url.path.byteCount > 0 && url.path.byte(at: 0) == 0x2F)
        // What's sent has no byte that could end a line or a word.
        let sent = try [UInt8](alignedByteCapacity: url.requestTargetByteCount &+ url.hostByteCount) { writer throws(BytesError) in
            try url.writeRequestTarget(to: &writer)
            try url.writeHost(to: &writer)
        }
        #expect(sent.count == url.requestTargetByteCount + url.hostByteCount)
        if !options.contains(.allowsSpaces) || options.contains(.percentEncodes) {
            let hasForbidden = sent.span.bytes.containsByte(where: { $0.matching(in: 0x00...0x20) | $0.matching(0x7F) })
            #expect(!hasForbidden)
        }
        if parts { #expect(try CurlParts(url, wasGuessed: false, .getEmpty).url == latin1(url.bytes)) }
        // A redirect to anything leaves a URL that can be sent as it is.
        if let next = try? url.resolving(bytes.span.bytes, options: .redirect) {
            let canBeSent = if next.requestTarget == nil { false } else { true }
            #expect(canBeSent)
            #expect(try HTTPURL(parsing: next.bytes, defaultScheme: nil, options: .redirect) == next)
        }
    }

    static let samples = [
        "http://user:pa%20ss@www.example.com:8080/a/./b/../c%2e/%2E%2e/d?q=1&r=%zz#frag?x",
        "https://[2001:DB8:0:0:1::ffff:192.0.2.33%25eth0]:443?query#", "0x7f.1:80/..", "http:/%31%32%37.1./%2", "h:1#?",
    ]
    static let optionSets: [HTTPURL.Options] = [[], .pathAsIs, .allowsSpaces, .redirect, [.redirect, .pathAsIs]]

    /// Every prefix and suffix of the samples.
    @Test func truncated() throws {
        for sample in Self.samples {
            let bytes = Array(sample.utf8)
            for cut in 0...bytes.count {
                for options in Self.optionSets {
                    try Self.check(Array(bytes[..<cut]), options, parts: true)
                    try Self.check(Array(bytes[cut...]), options, parts: true)
                }
            }
        }
    }

    /// Every byte before each byte of the samples, and every delimiter in place of it.
    @Test(arguments: samples) func everyByteEverywhere(sample: String) throws {
        let bytes = Array(sample.utf8)
        let delimiters = Set("/?#:@[]%.\\ \t0x".utf8)
        for offset in bytes.indices {
            for value in UInt8.min...UInt8.max {
                var changed = bytes
                changed.insert(value, at: offset)
                try Self.check(changed, value & 1 == 0 ? [] : .redirect, parts: false)
                guard delimiters.contains(value) else { continue }
                changed = bytes
                changed[offset] = value
                try Self.check(changed, [], parts: false)
                try Self.check(changed, .redirect, parts: false)
            }
        }
    }

    /// Each byte in each part: refused with the part's own error, or read.
    @Test func bytesInParts() {
        let hostBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        for value in 0...255 {
            let byte = String(Unicode.Scalar(UInt8(value)))
            let isForbidden = value <= 0x20 || value == 0x7F
            func error(_ text: String) -> HTTPURLError? {
                do throws(HTTPURLError) { _ = try parse(text) } catch { return error }
                return nil
            }
            // `/`, `?`, `#`, `:`, and `@` end a part, so what's wrong is said of the next.
            if !"/?#:@".utf8.contains(UInt8(value)) {
                #expect(error("http://u\(byte)v:p@h/") == (isForbidden ? .invalidUser : nil), "\(value)")
                #expect(error("http://u:p\(byte)q@h/") == (isForbidden ? .invalidPassword : nil), "\(value)")
                #expect(error("http://h\(byte)i/") == (hostBytes.contains(UInt8(value)) ? nil : value > 0x7F ? .internationalizedHost : .invalidHost),
                        "\(value)")
                #expect(error("http://h:1\(byte)/") == ("0123456789".utf8.contains(UInt8(value)) ? nil : value == 0x5C ? .backslash : .invalidPort),
                        "\(value)")
            }
            #expect(error("http://h/a\(byte)b") == (isForbidden ? .invalidPath : nil), "\(value)")
            #expect(error("http://h/?a\(byte)b") == (isForbidden ? .invalidQuery : nil), "\(value)")
            #expect(error("http://h/#a\(byte)b") == (isForbidden ? .invalidFragment : nil), "\(value)")
        }
    }

    /// From a string, as from its bytes; and what's printed has no password.
    @Test(arguments: [
        ("https://example.com/a/../b?c#d", "https://example.com/b?c#d"), ("example.com", "http://example.com/"),
        ("https://name:secret@example.com:444/a", "https://name@example.com:444/a"), ("http://:secret@h/", "http://@h/"), ("http://name:@h/", "http://name@h/"),
        ("http://name@h/a:b@c", "http://name@h/a:b@c"), ("http://name:se:cret@h/?a:b@c", "http://name@h/?a:b@c"),
        ("https://name:secret@example.com/" + String(repeating: "a", count: 100), "https://name@example.com/" + String(repeating: "a", count: 100)),
    ]) func strings(text: String, description: String) throws {
        let url = try HTTPURL(text)
        #expect(try url == HTTPURL(parsing: Array(text.utf8).span.bytes))
        #expect(url.description == description && description == "\(url)" && !String(reflecting: [url]).contains("cret"))
    }

    /// Names with other bytes than ASCII's are someone else's to translate, who is asked about nothing else; what that gives is read like any host.
    @Test func convertedHosts() {
        /// `reference` from `http://a.test/b/c`, or by itself, with `answer` for the host; and what was asked for.
        func read(_ text: String, answer: String?, resolves: Bool = false) -> (url: Result<String, HTTPURLError>, asked: [String]) {
            var asked: [String] = []
            let bytes = latin1(text), convert = { (host: RawSpan) -> [UInt8]? in
                asked.append(latin1(host))
                return answer.map(latin1)
            }
            do throws(HTTPURLError) {
                let base = try parse("http://a.test/b/c"), url: HTTPURL
                url = try resolves ? base.resolving(bytes.span.bytes, options: .redirect, asciiHost: convert) : HTTPURL(parsing: bytes.span.bytes, asciiHost: convert)
                return (.success(latin1(url.bytes)), asked)
            } catch { return (.failure(error), asked) }
        }
        let long = String(repeating: "x", count: 255)
        for (text, answer, url) in [
            ("\u{FC}.test", "xn--tda.test", .success("http://xn--tda.test/")), ("https://u:\u{FC}@%FC.test:81/\u{FC}?\u{FC}#\u{FC}", "xn--tda.test", .success("https://u:\u{FC}@xn--tda.test:81/\u{FC}?\u{FC}#\u{FC}")),
            ("http://\u{FC}", "127.1", .success("http://127.0.0.1/")), ("http://\u{FC}", long, .success("http://\(long)/")),
            ("http://\u{FC}/", nil, .failure(.internationalizedHost)), ("http://\u{FC}/", "\u{FC}", .failure(.internationalizedHost)), ("http://\u{FC}/", "a#b", .failure(.invalidHost)),
            ("http://\u{FC}/", "a%62", .failure(.invalidHost)), ("http://\u{FC}/", "", .failure(.invalidHost)), ("http://\u{FC}/", ".", .failure(.invalidHost)),
        ] as [(String, String?, Result<String, HTTPURLError>)] {
            let found = read(text, answer: answer)
            #expect(found.url == url && found.asked == [text.hasSuffix("test") || text.contains("%") ? "\u{FC}.test" : "\u{FC}"], "\(text)")
        }
        for text in ["http://a.test/\u{FC}", "http://u:\u{FC}@127.1", "http://a b/", "http://\u{FC} b/", ""] { #expect(read(text, answer: "b").asked.isEmpty, "\(text)") }
        for (reference, url) in [("//\u{FC}.test/../d", "http://e.test/d"), ("https://\u{FC}/d e", "https://e.test/d%20e"), ("\u{FC}", "http://a.test/b/%FC")] {
            #expect(read(reference, answer: "e.test", resolves: true).url == .success(url), "\(reference)")
        }
    }

    @Test func stringsThatAreNoURLs() {
        #expect(throws: HTTPURLError.empty) { _ = try HTTPURL("") }
        #expect(throws: HTTPURLError.missingScheme) { _ = try HTTPURL("example.com", defaultScheme: nil) }
        #expect(throws: HTTPURLError.invalidPath) { _ = try HTTPURL("http://h/a b") }
        #expect(throws: Never.self) { _ = try HTTPURL("http://h/a b", options: .allowsSpaces) }
    }

    /// Dot segments against a definition with an array of segments.
    @Test func dotSegments() throws {
        let segments = ["", ".", "..", "%2e", ".%2E", "a", "...", "%2", ".b"]
        for count in 1...4 {
            var indices = [Int](repeating: 0, count: count)
            while true {
                let path = indices.map { "/" + segments[$0] }.joined()
                var kept: [String] = []
                for (position, index) in indices.enumerated() {
                    let segment = segments[index], isLast = position == count - 1
                    switch segment {
                    case ".", "%2e": if isLast { kept.append("") }
                    case "..", ".%2E":
                        _ = kept.popLast()
                        if isLast { kept.append("") }
                    default: kept.append(segment)
                    }
                }
                #expect(try normalized("http://h" + path + "?q/..#f") == "http://h" + kept.map { "/" + $0 }.joined() + "?q/..#f", "\(path)")
                guard let next = indices.lastIndex(where: { $0 < segments.count - 1 }) else { break }
                indices[next] += 1
                for index in (next + 1)..<count {
                    indices[index] = 0
                }
            }
        }
    }
}
