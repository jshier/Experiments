internal import Bytes
internal import Darwin
internal import HTTPBytes

/// `--hsts`: the hosts that have said they're only to be asked over TLS (RFC 6797), by curl 8.24's rules and in its file format. An `http` URL
/// that leads to one becomes an `https` one before anything is sent.
///
/// A class: the course of a transfer asks it and the response's reader adds to it. It's one command's, whose transfers are followed by one
/// thread (hence `@unchecked`).
public final class StrictHosts: @unchecked Sendable, KeptContents {
    private struct Entry {
        var host: [UInt8]
        var includesSubdomains: Bool
        /// Seconds since 1970, or `.max`.
        var expires: Int
    }

    private var entries: [Entry] = [] { didSet { changeCount &+= 1 } }
    public private(set) var changeCount = 0
    private static let maximumCount = 1000
    /// Two years: what a server asks for beyond is as if it had asked for this.
    private static let maximumAge = 2 * 365 * 24 * 3600
    private static let maximumHostByteCount = 2048, maximumDateByteCount = 17, maximumLineByteCount = 4095

    public init() {}

    // MARK: Asking

    /// Whether `host` is one of these, or under one that speaks for its subdomains.
    package func contains(_ host: RawSpan, now: Int) -> Bool {
        guard !entries.isEmpty else { return false }
        removeExpired(now)
        let host = Self.withoutDot(host)
        return entries.contains { entry in
            let extra = host.byteCount - entry.host.count
            guard extra == 0 || extra > 0 && entry.includesSubdomains && host.byte(at: extra - 1) == UInt8(ascii: ".") else { return false }
            return HTTPToken.equalsIgnoringCase(host.extracting(droppingFirst: extra), entry.host.span.bytes)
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
        let host = [UInt8](copying: Self.withoutDot(host)), index = index(of: host)
        guard age > 0 else {
            if let index { entries.remove(at: index) }
            return
        }
        if let index {
            entries[index].expires = now + age
            entries[index].includesSubdomains = includesSubdomains
        } else {
            add(Entry(host: host, includesSubdomains: includesSubdomains, expires: now + age))
        }
    }

    /// The seconds and `includeSubDomains`; `nil` if there are no seconds, or anything is there twice.
    private static func parse(_ field: RawSpan) -> (age: Int, includesSubdomains: Bool)? {
        var position = 0, age: Int?, includesSubdomains = false
        func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
        func skipBlanks() { while position < field.byteCount, isBlank(field.byte(at: position)) { position += 1 } }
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
            if let value, HTTPToken.equalsIgnoringCase(field.extracting(name), "max-age") {
                guard age == nil else { return nil }
                var seconds = 0, end = value.lowerBound
                while end < value.upperBound, field.byte(at: end) &- 0x30 < 10 {
                    seconds = Swift.min(seconds * 10 + Int(field.byte(at: end) &- 0x30), maximumAge)
                    end += 1
                }
                guard end > value.lowerBound else { return nil }
                age = seconds
            } else if HTTPToken.equalsIgnoringCase(field.extracting(name), "includesubdomains") {
                guard !includesSubdomains else { return nil }
                includesSubdomains = true
            }
        }
        return age.map { ($0, includesSubdomains) }
    }

    // MARK: Files

    /// Adds a file's entries; one that isn't there has none.
    public func load(path: [UInt8]) {
        guard !path.isEmpty else { return }
        let descriptor = SystemFile.open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var contents: [UInt8] = []
        _ = SystemFile.readAll(descriptor, maximumLineByteCount: Self.maximumLineByteCount, maximumByteCount: 1 << 26, into: &contents)
        load(contents, now: Self.now)
    }

    /// `host "20301231 10:00:00"` a line, the host with a dot before it if its subdomains are meant too.
    package func load(_ contents: [UInt8], now: Int) {
        for line in contents.split(separator: 0x0A) {
            let line = line.drop { $0 == 0x20 || $0 == 0x09 }
            guard line.first != UInt8(ascii: "#"), let space = line.firstIndex(of: 0x20), space > line.startIndex, space - line.startIndex <= Self.maximumHostByteCount else { continue }
            let date = line[(space + 1)...]
            guard date.first == UInt8(ascii: "\""), let end = date.dropFirst().firstIndex(of: UInt8(ascii: "\"")) else { continue }
            let text = Array(date[(date.startIndex + 1)..<end]), rest = date[(end + 1)...]
            guard rest.isEmpty || rest.first == 0x0D, text.count <= Self.maximumDateByteCount else { continue }
            let expires = text.elementsEqual("unlimited".utf8) ? Int.max : LooseDate.parse(text) ?? 0
            var host = line[..<space]
            let includesSubdomains = host.first == UInt8(ascii: ".")
            if includesSubdomains { host = host.dropFirst() }
            if host.last == UInt8(ascii: ".") { host = host.dropLast() }
            guard expires > now, !host.isEmpty else { continue }
            if let index = index(of: Array(host)) {
                entries[index].expires = Swift.max(entries[index].expires, expires)
                if includesSubdomains { entries[index].includesSubdomains = true }
            } else {
                add(Entry(host: Array(host), includesSubdomains: includesSubdomains, expires: expires))
            }
        }
    }

    /// All of them, those that have expired too until ``contains(_:now:)`` comes by them.
    public func contents(now _: Int) -> (bytes: [UInt8], until: Int) { (serialized(), .max) }

    package func serialized() -> [UInt8] {
        var text = "# Your HSTS cache. https://curl.se/docs/hsts.html\n# This file was generated by libcurl! Edit at your own risk.\n"
        for entry in entries {
            let date = entry.expires == .max ? "unlimited" : UTCTime(entry.expires).spaced
            text += "\(entry.includesSubdomains ? "." : "")\(String(decoding: entry.host, as: UTF8.self)) \"\(date)\"\n"
        }
        return Array(text.utf8)
    }

    // MARK: The list

    package static var now: Int { Int(Timestamp.now.seconds) }

    private static func withoutDot(_ host: RawSpan) -> RawSpan {
        host.byteCount > 0 && host.byte(at: host.byteCount - 1) == UInt8(ascii: ".") ? host.extracting(0..<host.byteCount - 1) : host
    }

    private func index(of host: [UInt8]) -> Int? { entries.firstIndex { HTTPToken.equalsIgnoringCase($0.host.span.bytes, host.span.bytes) } }

    private func removeExpired(_ now: Int) { if entries.contains(where: { $0.expires <= now }) { entries.removeAll { $0.expires <= now } } }

    private func add(_ entry: Entry) {
        // The oldest makes room.
        if entries.count == Self.maximumCount { entries.removeFirst() }
        entries.append(entry)
    }
}
