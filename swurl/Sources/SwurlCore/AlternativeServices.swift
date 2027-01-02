internal import Bytes
internal import Darwin
internal import FileBytes
internal import HTTPBytes
internal import Synchronization

/// `--alt-svc`: where else servers say they can be asked (`Alt-Svc`, RFC 7838), by curl 8.24's rules and in its file format. A server that has
/// HTTP/3 says so this way, and is asked by it from the next request on.
///
/// A class that any number of clients may share, as ``StrictHosts`` is.
public final class AlternativeServices: Sendable, KeptContents {
    /// The versions of HTTP, by the names ALPN has for them.
    package enum Version: String, Sendable {
        case http1 = "h1", http2 = "h2", http3 = "h3"

        init?(_ name: [UInt8]) {
            // (In small letters only, as ALPN's names are.)
            let name = String(decoding: name, as: UTF8.self)
            if name == "http/1.1" { self = .http1 } else { self.init(rawValue: name) }
        }
    }

    package struct Service: Sendable, Equatable {
        package var version: Version, host: [UInt8], port: UInt16
    }

    private struct Entry: Sendable {
        /// Who said so, and in which version: what a server says of itself over HTTP/1.1 it says to those who'd use that.
        var origin: Service
        var alternative: Service
        /// Seconds since 1970.
        var expires: Int
        var persists: Bool
    }

    private struct List: Sendable {
        private(set) var entries: [Entry] = [] { didSet { changeCount &+= 1 } }
        private(set) var changeCount = 0

        mutating func removeExpired(_ now: Int) { if entries.contains(where: { $0.expires < now }) { entries.removeAll { $0.expires < now } } }

        mutating func forget(_ origin: Service) {
            entries.removeAll { $0.origin.port == origin.port && $0.origin.host.span.bytes.equalsIgnoringASCIICase(origin.host.span.bytes) }
        }

        mutating func add(_ entry: Entry) {
            guard !entry.origin.host.isEmpty else { return }
            // The oldest makes room.
            if entries.count == maximumCount { entries.removeFirst() }
            entries.append(entry)
        }
    }

    private let list = Mutex(List())
    public var changeCount: Int { list.withLock { $0.changeCount } }
    private static let maximumCount = 5000
    private static let maximumAge = 2 * 365 * 24 * 3600, usualAge = 24 * 3600
    private static let maximumHostByteCount = 2048, maximumDateByteCount = 17, maximumNameByteCount = 10, maximumLineByteCount = 4095

    public init() {}

    // MARK: Asking

    /// The alternative for the first of `versions` there's one for that speaks one of `allowed`.
    package func alternative(to host: RawSpan, _ port: UInt16, from versions: [Version], allowing allowed: [Version], now: Int = StrictHosts.now) -> Service? {
        list.withLock { list in
            guard !list.entries.isEmpty else { return nil }
            list.removeExpired(now)
            let host = HTTPHost.withoutTrailingDot(host)
            for version in versions {
                for entry in list.entries where entry.origin.version == version && entry.origin.port == port && allowed.contains(entry.alternative.version) {
                    if entry.origin.host.span.bytes.equalsIgnoringASCIICase(host) { return entry.alternative }
                }
            }
            return nil
        }
    }

    // MARK: Learning

    /// An `Alt-Svc` field that came from `host` over TLS, in `version`. What isn't one is passed over.
    package func receive(_ field: RawSpan, host: RawSpan, port: UInt16, version: Version, now: Int = StrictHosts.now) {
        let origin = Service(version: version, host: [UInt8](copying: HTTPHost.withoutTrailingDot(host)), port: port)
        var text = Text([UInt8](copying: field)), start = text
        if Self.isWord(Self.trimmed(start.word(until: ";")), "clear") { return list.withLock { $0.forget(origin) } }
        var found: [Entry] = []
        while let name = text.word(until: "=") {
            guard text.skip("="), let (host, port) = Self.destination(&text, origin) else { break }
            var age = Self.usualAge, persists = false
            Self.readParameters(&text, &age, &persists)
            if let version = Version(Self.decoded(Self.trimmed(name))) {
                found.append(Entry(origin: origin, alternative: Service(version: version, host: host, port: port), expires: now + age, persists: persists))
            }
            guard text.skip(",") else { break }
        }
        guard !found.isEmpty else { return }
        list.withLock { list in
            // A field replaces what was said before.
            list.forget(origin)
            for entry in found { list.add(entry) }
        }
    }

    /// `"host:port"` or `":port"`, for the same host.
    private static func destination(_ text: inout Text, _ origin: Service) -> (host: [UInt8], port: UInt16)? {
        guard text.skip("\"") else { return nil }
        var host = origin.host
        if !text.skip(":") {
            if text.skip("[") {
                guard let address = text.word(until: "]"), address.count <= 46, text.skip("]") else { return nil }
                host = address
            } else {
                guard let name = text.word(until: ":"), name.count <= maximumHostByteCount else { return nil }
                host = name
            }
            guard text.skip(":"), isHost(host) else { return nil }
        }
        guard let port = text.number(upTo: 0xFFFF), text.skip("\"") else { return nil }
        return (host, UInt16(port))
    }

    /// `; ma=seconds; persist=1`, and whatever else. One that can't be read ends them.
    private static func readParameters(_ text: inout Text, _ age: inout Int, _ persists: inout Bool) {
        text.skipBlanks()
        while text.skip(";") {
            guard let name = text.word(until: "="), text.skip("=") else { return }
            text.skipBlanks()
            let value: [UInt8]
            if text.skip("\"") {
                value = text.word(until: "\"") ?? []
                guard text.skip("\"") else { return }
            } else {
                guard let word = text.word(until: ",;") else { return }
                value = word
            }
            let isAge = isWord(trimmed(name), "ma")
            if isAge || isWord(trimmed(name), "persist") {
                var digits = Text(trimmed(value))
                guard let number = digits.number(upTo: .max), digits.isAtEnd else { return }
                if isAge { age = Swift.min(number, maximumAge) } else if number == 1 { persists = true }
            }
            text.skipBlanks()
        }
    }

    // MARK: Files

    /// Adds a file's entries; one that isn't there has none.
    public func load(path: [UInt8]) {
        guard !path.isEmpty, let file = try? FileDescriptorOwner(opening: path, O_RDONLY) else { return }
        var contents: [UInt8] = []
        // (What comes before a line that's too long, or past the limit, counts.)
        try? FileIO.readAll(file.descriptor, limit: 1 << 26, maximumLineByteCount: Self.maximumLineByteCount, into: &contents)
        load(contents, now: StrictHosts.now)
    }

    /// `h2 a.test 443 h3 b.test 8443 "20301231 10:00:00" 0 0` a line: who said it, who else there is, until when, whether it outlives a
    /// change of network, and a priority that's always 0.
    package func load(_ contents: [UInt8], now: Int) {
        for line in contents.split(separator: 0x0A) {
            var line = line.drop(while: \.isASCIIBlank)
            if line.last == 0x0D { line.removeLast() }
            var text = Text(Array(line))
            func service() -> Service? {
                guard let name = text.word(until: " "), name.count <= Self.maximumNameByteCount, text.skip(" "),
                      let host = text.word(until: " "), host.count <= Self.maximumHostByteCount, text.skip(" "),
                      let port = text.number(upTo: 0xFFFF), text.skip(" "), let version = Version(name) else { return nil }
                return Service(version: version, host: host.count > 2 ? [UInt8](copying: HTTPHost.withoutBrackets(host.span.bytes)) : host, port: UInt16(port))
            }
            guard line.first != UInt8(ascii: "#"), var origin = service(), let alternative = service(), Self.isHost(alternative.host), text.skip("\""),
                  let date = text.word(until: "\""), date.count <= Self.maximumDateByteCount, text.skip("\""), text.skip(" "),
                  let persists = text.number(upTo: 1), text.skip(" "), text.number(upTo: 0) != nil, text.isAtEnd,
                  let expires = LooseDate.parse(date), now < expires else { continue }
            origin.host = [UInt8](copying: HTTPHost.withoutTrailingDot(origin.host.span.bytes))
            guard !origin.host.isEmpty else { continue }
            list.withLock { $0.add(Entry(origin: origin, alternative: alternative, expires: expires, persists: persists == 1)) }
        }
    }

    /// All of them, those that have expired too until someone's asked for by them.
    public func contents(now _: Int) -> (bytes: [UInt8], until: Int) { (serialized(), .max) }

    package func serialized() -> [UInt8] {
        func text(_ service: Service) -> String {
            let host = String(decoding: service.host, as: UTF8.self)
            return "\(service.version.rawValue) \(IPAddress(ipv6: service.host.span.bytes) == nil ? host : "[\(host)]") \(service.port)"
        }
        var lines = "# Your alt-svc cache. https://curl.se/docs/alt-svc.html\n# This file was generated by libcurl! Edit at your own risk.\n"
        for entry in list.withLock({ $0.entries }) {
            lines += "\(text(entry.origin)) \(text(entry.alternative)) \"\(UTCTime(entry.expires).spaced)\" \(entry.persists ? 1 : 0) 0\n"
        }
        return Array(lines.utf8)
    }

    // MARK: Words

    /// Text read from its front.
    private struct Text {
        private let bytes: [UInt8]
        private var position = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var isAtEnd: Bool { position == bytes.count }

        mutating func skip(_ byte: Unicode.Scalar) -> Bool {
            guard position < bytes.count, bytes[position] == UInt8(ascii: byte) else { return false }
            position += 1
            return true
        }

        mutating func skipBlanks() { while position < bytes.count, bytes[position].isASCIIBlank { position += 1 } }

        /// Up to one of `ends`, or the end; `nil` if that's here.
        mutating func word(until ends: String) -> [UInt8]? {
            let start = position
            while position < bytes.count, !ends.utf8.contains(bytes[position]) { position += 1 }
            return position > start ? Array(bytes[start..<position]) : nil
        }

        /// Decimal digits; `nil` if there are none, or they say more than `maximum`.
        mutating func number(upTo maximum: Int) -> Int? {
            let start = position
            var number = 0
            while position < bytes.count, let digit = bytes[position].asciiDigitValue {
                let (tens, isTooLarge) = number.multipliedReportingOverflow(by: 10), (sum, overflows) = tens.addingReportingOverflow(Int(digit))
                guard !isTooLarge, !overflows, sum <= maximum else { return nil }
                number = sum
                position += 1
            }
            return position > start ? number : nil
        }
    }

    private static func trimmed(_ text: [UInt8]?) -> [UInt8] {
        guard let text else { return [] }
        return [UInt8](copying: text.span.bytes.trimmingASCIIBlanks())
    }

    private static func isWord(_ text: [UInt8], _ word: StaticString) -> Bool { text.span.bytes.equalsIgnoringASCIICase(word) }

    /// `%68` is an `h` (RFC 7838 §3).
    private static func decoded(_ name: [UInt8]) -> [UInt8] { name.contains(UInt8(ascii: "%")) ? HTTPPercentEncoding.decodedLeniently(name.span.bytes) : name }

    /// Whether it's a name or an address, as a URL could have it.
    private static func isHost(_ host: [UInt8]) -> Bool {
        if IPAddress(ipv6: host.span.bytes) != nil { return true }
        return (try? HTTPURL(parsing: ([UInt8]("https://".utf8) + host + [UInt8]("/".utf8)).span.bytes)).map { $0.host.byteCount == host.count } ?? false
    }
}
