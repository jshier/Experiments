import Bytes
import BytesCrypto
import SwurlCommand
import SwurlCore

/// What swurl reads that somebody else wrote: fields of responses, a name server's answers, and files. Functions that read an input, and say what's wrong with what came of
/// it (`nil` if nothing is). `Tools/fuzz` makes targets of them; a fuzzer isn't imported here. What's kept beside them are inputs to begin with.
///
/// Where something is written too, what was read is written and read again: it has to be the same.
public enum FuzzedText {
    private static let now = 1_800_000_000
    private static let host = Array("www.example.com".utf8)

    private static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
    private static func lines(_ bytes: some Collection<UInt8>) -> [[UInt8]] { bytes.split(separator: 0x0A).map { Array($0) } }

    // MARK: Cookies

    /// A cookie file, or `Set-Cookie` fields, one a line. The first byte says which, and whether they came encrypted, and through a proxy.
    public static func cookies(_ input: RawSpan) -> String? {
        guard input.byteCount > 1 else { return nil }
        let flags = input.byte(at: 0), contents = input.extracting(1...), path = Array("/a/b/c".utf8)
        var jar = CookieJar()
        if flags & 1 != 0 {
            jar.load(contents, now: now)
        } else {
            jar.beginResponse()
            for field in lines([UInt8](copying: contents)) {
                jar.receive(setCookie: field.span.bytes, host: host.span.bytes, path: path.span.bytes, isSecure: flags & 2 != 0, isProxied: flags & 4 != 0, now: now)
            }
        }
        // (A file's `Set-Cookie` may name any domain. One with several dots in front loses one each time it's written and read, and one that begins with `#HttpOnly_` is another then: as
        // with curl.)
        let names = text([UInt8](copying: contents)).filter { !$0.isWhitespace }
        if flags & 1 != 0, ["..", "=#", "=.#"].contains(where: names.contains) { return nil }
        let written = jar.serialized(now: now)
        var again = CookieJar()
        again.load(written.span.bytes, now: now)
        // (A file has the newest first, and so what's read from it is the other way round.)
        guard let first = entries(written), let second = entries(again.serialized(now: now)) else { return nil }
        if sorted(first) != sorted(second) { return "written and read again, other cookies" }
        /// The parts of a `Cookie` field, in an order that's always the same.
        func parts(_ field: [UInt8]) -> [[UInt8]] { sorted(field.split(separator: UInt8(ascii: ";")).map { Array($0.drop { $0 == 0x20 }) }.filter { !$0.isEmpty }) }
        var one: [UInt8] = [], other: [UInt8] = []
        jar.write(for: host.span.bytes, path: path.span.bytes, isSecure: true, isProxied: false, now: now, to: &one)
        again.write(for: host.span.bytes, path: path.span.bytes, isSecure: true, isProxied: false, now: now, to: &other)
        // (Past the limits of a request the order says which cookies there's room for.)
        if first.count < 150, one.count < 4000, other.count < 4000, parts(one) != parts(other) {
            return "written and read again, the cookies for a request are others"
        }
        return nil
    }

    /// A cookie file's lines, but those that files lose, curl's too: a domain that begins with `#` makes its line a comment, and one that begins with `Set-Cookie:` a field.
    /// `nil` if a path ends with several slashes: one of them goes each time, and may make it another cookie's.
    private static func entries(_ file: [UInt8]) -> [[UInt8]]? {
        let kept = lines(file).filter { line in
            let line = text(line), rest = line.hasPrefix("#HttpOnly_") ? line.dropFirst(10) : line[...]
            return !rest.hasPrefix("#") && !rest.lowercased().hasPrefix("set-cookie:")
        }
        let hasSlashes = kept.contains { line in
            let fields = line.split(separator: 0x09, omittingEmptySubsequences: false)
            return fields.count > 2 && fields[2].count > 1 && fields[2].last == UInt8(ascii: "/")
        }
        return hasSlashes ? nil : kept
    }

    private static func sorted(_ parts: [[UInt8]]) -> [[UInt8]] { parts.sorted { $0.lexicographicallyPrecedes($1) } }

    public static var cookieSeeds: [[UInt8]] {
        let fields = "a=b; Domain=.example.com; Path=/; Secure; HttpOnly; Max-Age=3600\nc=\"d e\"; Expires=Fri, 01 Jan 2038 00:00:00 GMT; SameSite=Lax\n__Host-x=1; Secure; Path=/\na=; max-age=0\nname"
        let file = "# Netscape HTTP Cookie File\n\n#HttpOnly_.example.com\tTRUE\t/a\tTRUE\t1900000000\tname\tvalue\nwww.example.com\tFALSE\t/\tFALSE\t0\tsession\t\nSet-Cookie: x=y; domain=example.com\n"
        return [0, 2, 6].map { [$0] + Array(fields.utf8) } + [[1] + Array(file.utf8), [1] + Array(fields.split(separator: "\n").map { "Set-Cookie: \($0)\r\n" }.joined().utf8)]
    }

    // MARK: Lists of hosts

    /// The lists of `--hsts` and `--alt-svc`: a file, or fields, one a line. The first byte says which.
    public static func hostLists(_ input: RawSpan) -> String? {
        guard input.byteCount > 1 else { return nil }
        let flags = input.byte(at: 0), contents = [UInt8](copying: input.extracting(1...))
        return flags & 1 != 0 ? strictHosts(contents, isFile: flags & 2 != 0) : alternatives(contents, isFile: flags & 2 != 0, port: flags & 4 != 0 ? 443 : 8443)
    }

    private static func strictHosts(_ contents: [UInt8], isFile: Bool) -> String? {
        let hosts = StrictHosts(), again = StrictHosts()
        if isFile { hosts.load(contents, now: now) } else { for field in lines(contents) { hosts.receive(field.span.bytes, host: host.span.bytes, now: now) } }
        let written = hosts.serialized()
        again.load(written, now: now)
        // (Hosts that aren't text are written as what stands for it, where two may be the same.)
        guard String(validating: contents, as: UTF8.self) != nil else { return nil }
        if again.serialized() != written { return "HSTS: written and read again, other hosts" }
        for name in [host, Array("under.www.example.com".utf8), Array("example.com".utf8)] where hosts.contains(name.span.bytes, now: now) != again.contains(name.span.bytes, now: now) {
            return "HSTS: written and read again, another answer for \(text(name))"
        }
        return nil
    }

    private static func alternatives(_ contents: [UInt8], isFile: Bool, port: UInt16) -> String? {
        let services = AlternativeServices(), again = AlternativeServices()
        if isFile {
            services.load(contents, now: now)
        } else {
            for field in lines(contents) { services.receive(field.span.bytes, host: host.span.bytes, port: port, version: .http2, now: now) }
        }
        let written = services.serialized()
        // (One for no time at all is over at once, and isn't read any more.)
        again.load(written, now: now - 1)
        guard String(validating: contents, as: UTF8.self) != nil else { return nil }
        if again.serialized() != written { return "Alt-Svc: written and read again, other services" }
        func service(_ list: AlternativeServices) -> AlternativeServices.Service? { list.alternative(to: host.span.bytes, port, from: [.http2, .http1], allowing: [.http3, .http2], now: now) }
        return service(services) == service(again) ? nil : "Alt-Svc: written and read again, another service"
    }

    public static var hostListSeeds: [[UInt8]] {
        let strict = "max-age=31536000; includeSubDomains\nmax-age=\"5\";preload\n MAX-AGE = 0", strictFile = "# a\n.example.com \"20301231 10:00:00\"\nwww.example.com \"unlimited\"\r\nold.example \"20000101 00:00:00\"\n"
        let services = "h3=\":443\"; ma=86400, h2=\"alt.example.com:8443\"; persist=1\nclear\nh3-29=\":1\", h3=\"[::1]:5\";ma=\"60\"", file = "h2 www.example.com 443 h3 b.example 8443 \"20301231 10:00:00\" 1 0\nh1 a.example 80 h2 [::1] 81 \"20301231 10:00:00\" 0 0\n"
        return [(1, strict), (3, strictFile), (0, services), (4, services), (2, file), (6, file)].map { [$0.0] + Array($0.1.utf8) }
    }

    // MARK: DNS

    /// An answer of a name server over HTTPS, and the same one read by the code here, which is written another way. The first byte: the type that's asked for.
    public static func nameAnswer(_ input: RawSpan) -> String? {
        guard input.byteCount > 1 else { return nil }
        let type: DNSMessage.RecordType = input.byte(at: 0) & 1 != 0 ? .aaaa : .a, message = [UInt8](copying: input.extracting(1...))
        let found = DNSMessage.addresses(type, in: message), other = try? answers(type, message[...])
        // (`nil` for one that's no good.)
        return found == other ? nil : "\(found?.count ?? -1) addresses, by the other reading \(other?.count ?? -1)"
    }

    private struct Malformed: Error {}

    private static func answers(_ type: DNSMessage.RecordType, _ message: ArraySlice<UInt8>) throws(Malformed) -> [[UInt8]] {
        var rest = message
        func take(_ count: Int) throws(Malformed) -> ArraySlice<UInt8> {
            guard rest.count >= count else { throw Malformed() }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
        func number() throws(Malformed) -> Int { try take(2).reduce(0) { $0 << 8 | Int($1) } }
        func name() throws(Malformed) {
            while true {
                let length = try Int(take(1).first!)
                switch length {
                case 0: return
                case 0xC0...: _ = try take(1); return
                case ..<64: _ = try take(length)
                default: throw Malformed()
                }
            }
        }
        _ = try take(2)
        let flags = try number(), questions = try number(), records = try number()
        _ = try take(4)
        // (An error, but for the one that says that there's no such name.)
        guard flags & 0x8000 != 0, flags & 15 == 0 || flags & 15 == 3 else { throw Malformed() }
        for _ in 0..<questions {
            try name()
            _ = try take(4)
        }
        var found: [[UInt8]] = []
        for _ in 0..<records {
            try name()
            let isWanted = try (number(), number()) == (Int(type.rawValue), 1)
            _ = try take(4)
            let data = try take(number())
            if isWanted, data.count == (type == .a ? 4 : 16) { found.append(Array(data)) }
        }
        return found
    }

    public static var nameAnswerSeeds: [[UInt8]] {
        [(DNSMessage.RecordType.a, [[192, 0, 2, 1], [192, 0, 2, 2]]), (.aaaa, [[0x20, 1, 0x0D, 0xB8] + [UInt8](repeating: 1, count: 12)])].map { type, addresses in
            var message = DNSMessage.query(host, type)!
            (message[2], message[3], message[7]) = (0x81, 0x80, UInt8(addresses.count + 1))
            // An alias first, and its name as a pointer.
            message += [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 6, 3, 97, 98, 99, 0xC0, 16]
            for address in addresses { message += [0xC0, 12, 0, UInt8(type.rawValue), 0, 1, 0, 0, 0, 60, 0, UInt8(address.count)] + address }
            return [type == .aaaa ? 1 : 0] + message
        }
    }

    // MARK: Files of the user's

    /// A `.netrc`: who it has for a host, asked for with the name that came of it too, and written in quotes and read again.
    public static func netrc(_ input: RawSpan) -> String? {
        var kept = Netrc.withoutComments([UInt8](copying: input))
        let text = SecretBytes(clearing: &kept), host = Self.host.span.bytes
        do throws(Netrc.Failure) {
            guard let found = try Netrc.credentials(for: host, user: nil, in: text) else { return nil }
            // (A name without a password isn't an answer to the question for that name.)
            if !found.user.isEmpty, found.password.byteCount > 0, try Netrc.credentials(for: host, user: found.user, in: text) != found { return "others for the name that was found" }
            func quoted(_ bytes: [UInt8]) -> [UInt8] {
                [0x22] + bytes.flatMap { byte -> [UInt8] in
                    switch byte {
                    case 0x0A: Array("\\n".utf8)
                    case 0x22, 0x5C: [0x5C, byte]
                    default: [byte]
                    }
                } + [0x22]
            }
            var written = Array("machine www.example.com\n  login ".utf8) + quoted(found.user) + Array(" password ".utf8) + found.password.withBytes { quoted([UInt8](copying: $0)) }
            return try Netrc.credentials(for: host, user: nil, in: SecretBytes(clearing: &written)) == found ? nil : "written and read again, others"
        } catch { return nil }
    }

    public static var netrcSeeds: [[UInt8]] {
        [
            "machine www.example.com login me password secret\nmachine b login x\n", "default login \"a b\" password \"c\\\"\\n\\t\\\\\"", "# a\nmachine other login a password b\nmacdef init\ncd /\n\nmachine WWW.example.com\n\tlogin one\n\taccount z\n\tpassword two\n",
            "machine www.example.com login a\nmachine www.example.com login b password c",
        ].map { Array($0.utf8) }
    }

    /// A file of options (`-K`): its lines, and the same written with every value in quotes.
    public static func configFile(_ input: RawSpan) -> String? {
        let lines = ConfigFile.lines(of: [UInt8](copying: input))
        var written: [UInt8] = []
        for line in lines {
            let option = line.option.commandLineBytes
            written += option
            if option.isEmpty, line.value == nil { written.append(UInt8(ascii: "=")) }
            if let value = line.value?.commandLineBytes {
                // (After dashes only a blank ends an option.)
                written += option.first == UInt8(ascii: "-") ? [0x20, 0x22] : [0x20, 0x3D, 0x22]
                for byte in value {
                    switch byte {
                    case 0x0A: written += Array("\\n".utf8)
                    case 0x22, 0x5C: written += [0x5C, byte]
                    default: written.append(byte)
                    }
                }
                written.append(0x22)
            }
            written.append(0x0A)
        }
        let again = ConfigFile.lines(of: written)
        return lines.elementsEqual(again) { $0.option == $1.option && $0.value == $1.value } ? nil : "written and read again, other options"
    }

    public static var configFileSeeds: [[UInt8]] {
        ["url = \"https://example.com/a\\\"b\"\n-o out.txt\n# no\n--header \"A: b\\tc\"\nuser-agent: x y\n", "silent\r\n data='a'\r\n-d@file\n=\n\"a\" b\nproxy=\n", "url=\u{E9}\n--data \"\\\\ \\n \\v\" # more"].map { Array($0.utf8) } + [[0x61, 0x3D, 0xFF, 0xF4, 0x8F, 0xBE, 0x80, 0x0A]]
    }
}
