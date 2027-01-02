internal import Bytes
internal import BytesSockets
internal import Darwin
internal import FileBytes
internal import HTTPBytes
internal import Synchronization

/// `--hsts`: the hosts that have said they're only to be asked over TLS (RFC 6797), by curl 8.24's rules and in its file format. An `http` URL
/// that leads to one becomes an `https` one before anything is sent.
///
/// A class: the course of a transfer asks it and the response's reader adds to it. Any number of clients may share one (``TransferOptions/strictHosts``), each with a thread
/// of its own.
public final class StrictHosts: Sendable, KeptContents {
    private struct Entry: Sendable {
        var host: [UInt8]
        var includesSubdomains: Bool
        /// Seconds since 1970, or `.max`.
        var expires: Int
    }

    private struct List: Sendable {
        private(set) var entries: [Entry] = [] { didSet { changeCount &+= 1 } }
        private(set) var changeCount = 0

        private func index(of host: [UInt8]) -> Int? { entries.firstIndex { $0.host.span.bytes.equalsIgnoringASCIICase(host.span.bytes) } }

        mutating func removeExpired(_ now: Int) { if entries.contains(where: { $0.expires <= now }) { entries.removeAll { $0.expires <= now } } }

        mutating func remove(_ host: [UInt8]) { if let index = index(of: host) { entries.remove(at: index) } }

        /// Has what's known of the host replaced, or changed by `merge`, if there's something.
        mutating func add(_ entry: Entry, merging merge: (inout Entry) -> Void) {
            if let index = index(of: entry.host) { return merge(&entries[index]) }
            // The oldest makes room.
            if entries.count == maximumCount { entries.removeFirst() }
            entries.append(entry)
        }
    }

    private let list = Mutex(List())
    public var changeCount: Int { list.withLock { $0.changeCount } }
    private static let maximumCount = 1000
    /// Two years: what a server asks for beyond is as if it had asked for this.
    private static let maximumAge = 2 * 365 * 24 * 3600
    private static let maximumHostByteCount = 2048, maximumDateByteCount = 17, maximumLineByteCount = 4095

    public init() {}

    // MARK: Asking

    /// Whether `host` is one of these, or under one that speaks for its subdomains.
    package func contains(_ host: RawSpan, now: Int) -> Bool {
        list.withLock { list in
            guard !list.entries.isEmpty else { return false }
            list.removeExpired(now)
            let host = HTTPHost.withoutTrailingDot(host)
            return list.entries.contains { entry in
                let extra = host.byteCount - entry.host.count
                guard extra == 0 || extra > 0 && entry.includesSubdomains && host.byte(at: extra - 1) == UInt8(ascii: ".") else { return false }
                return host.extracting(droppingFirst: extra).equalsIgnoringASCIICase(entry.host.span.bytes)
            }
        }
    }

    /// `url`, over TLS if its host is one of these.
    func secured(_ url: HTTPURL) -> HTTPURL {
        guard url.scheme == .http, contains(url.host, now: Self.now) else { return url }
        // (A port that's named stays, as curl has it.)
        return (try? HTTPURL(parsing: (Array("https".utf8) + [UInt8](copying: url.bytes.extracting(droppingFirst: 4))).span.bytes, options: .pathAsIs)) ?? url
    }

    // MARK: Learning

    /// A `Strict-Transport-Security` field that came over TLS. What isn't one changes nothing.
    package func receive(_ field: RawSpan, host: RawSpan, now: Int = StrictHosts.now) {
        // An address isn't a name one can hold to anything (RFC 6797 §8.1.1).
        guard SocketAddress(numeric: [UInt8](copying: host), port: 0) == nil, let (age, includesSubdomains) = Self.parse(field) else { return }
        let host = [UInt8](copying: HTTPHost.withoutTrailingDot(host))
        list.withLock { list in
            guard age > 0 else { return list.remove(host) }
            list.add(Entry(host: host, includesSubdomains: includesSubdomains, expires: now + age)) { ($0.includesSubdomains, $0.expires) = (includesSubdomains, now + age) }
        }
    }

    /// The seconds and `includeSubDomains`; `nil` if there are no seconds, or anything is there twice.
    private static func parse(_ field: RawSpan) -> (age: Int, includesSubdomains: Bool)? {
        var position = 0, age: Int?, includesSubdomains = false
        func skipBlanks() { while position < field.byteCount, field.byte(at: position).isASCIIBlank { position += 1 } }
        /// Up to one of `ends`; `nil` if that's here.
        func word(until ends: StaticString) -> Range<Int>? {
            let start = position
            while position < field.byteCount, !ends.bytes.containsByte(where: { [byte = field.byte(at: position)] in $0.matching(byte) }) { position += 1 }
            return position > start ? start..<position : nil
        }
        while position < field.byteCount {
            skipBlanks()
            while position < field.byteCount, field.byte(at: position) == UInt8(ascii: ";") {
                position += 1
                skipBlanks()
            }
            guard let name = word(until: ";= \t") else { break }
            skipBlanks()
            var value: Range<Int>?
            if position < field.byteCount, field.byte(at: position) == UInt8(ascii: "=") {
                position += 1
                skipBlanks()
                if position < field.byteCount, field.byte(at: position) == UInt8(ascii: "\"") {
                    position += 1
                    let start = position
                    while position < field.byteCount, field.byte(at: position) != UInt8(ascii: "\"") { position += 1 }
                    guard position < field.byteCount else { break }
                    value = start..<position
                    position += 1
                } else {
                    value = word(until: ", ;")
                    if value == nil { break }
                }
            }
            if let value, field.extracting(name).equalsIgnoringASCIICase("max-age") {
                guard age == nil else { return nil }
                var seconds = 0, end = value.lowerBound
                while end < value.upperBound, let digit = field.byte(at: end).asciiDigitValue {
                    seconds = Swift.min(seconds * 10 + Int(digit), maximumAge)
                    end += 1
                }
                guard end > value.lowerBound else { return nil }
                age = seconds
            } else if field.extracting(name).equalsIgnoringASCIICase("includesubdomains") {
                guard !includesSubdomains else { return nil }
                includesSubdomains = true
            }
        }
        return age.map { ($0, includesSubdomains) }
    }

    // MARK: Files

    /// Adds a file's entries; one that isn't there has none.
    public func load(path: [UInt8]) {
        guard !path.isEmpty, let file = try? FileDescriptorOwner(opening: path, O_RDONLY) else { return }
        var contents: [UInt8] = []
        // (What comes before a line that's too long, or past the limit, counts.)
        try? FileIO.readAll(file.descriptor, limit: 1 << 26, maximumLineByteCount: Self.maximumLineByteCount, into: &contents)
        load(contents, now: Self.now)
    }

    /// `host "20301231 10:00:00"` a line, the host with a dot before it if its subdomains are meant too.
    package func load(_ contents: [UInt8], now: Int) {
        for line in contents.split(separator: 0x0A) {
            let line = line.drop(while: \.isASCIIBlank)
            guard line.first != UInt8(ascii: "#"), let space = line.firstIndex(of: 0x20), space > line.startIndex, space - line.startIndex <= Self.maximumHostByteCount else { continue }
            let date = line[(space + 1)...]
            guard date.first == UInt8(ascii: "\""), let end = date.dropFirst().firstIndex(of: UInt8(ascii: "\"")) else { continue }
            let text = Array(date[(date.startIndex + 1)..<end]), rest = date[(end + 1)...]
            guard rest.isEmpty || rest.first == 0x0D, text.count <= Self.maximumDateByteCount else { continue }
            let expires = text.elementsEqual("unlimited".utf8) ? Int.max : LooseDate.parse(text) ?? 0
            var host = [UInt8](copying: HTTPHost.withoutTrailingDot(line.span.bytes.extracting(0..<space - line.startIndex)))
            let includesSubdomains = host.first == UInt8(ascii: ".")
            if includesSubdomains { host.removeFirst() }
            guard expires > now, !host.isEmpty else { continue }
            list.withLock { list in
                list.add(Entry(host: host, includesSubdomains: includesSubdomains, expires: expires)) { known in
                    known.expires = Swift.max(known.expires, expires)
                    if includesSubdomains { known.includesSubdomains = true }
                }
            }
        }
    }

    /// All of them, those that have expired too until a question comes by them.
    public func contents(now _: Int) -> (bytes: [UInt8], until: Int) { (serialized(), .max) }

    package func serialized() -> [UInt8] {
        var text = "# Your HSTS cache. https://curl.se/docs/hsts.html\n# This file was generated by libcurl! Edit at your own risk.\n"
        for entry in list.withLock({ $0.entries }) {
            let date = entry.expires == .max ? "unlimited" : UTCTime(entry.expires).spaced
            text += "\(entry.includesSubdomains ? "." : "")\(String(decoding: entry.host, as: UTF8.self)) \"\(date)\"\n"
        }
        return Array(text.utf8)
    }

    package static var now: Int { Int(Timestamp.now.seconds) }
}
