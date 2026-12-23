internal import Bytes
internal import Darwin
internal import HTTPBytes

/// The cookies of a command (`-b FILE`, `-c FILE`): read from files, taken from responses, and sent with the requests they
/// match, by curl 8.24's rules.
///
/// There's no public suffix list here. The jar knows only that a single label (`Domain=com`) is one: as a curl with a list,
/// it refuses that from every host but the one of that very name (`localhost`), which gets it for itself alone. It can't
/// know that `co.uk` is one too: as with a curl without a list, a server under it can set cookies for every other.
///
/// Hosts are as in the URL, without a port, which cookies ignore (an IPv6 address with or without its brackets), and paths
/// are the URL's without query and fragment. Times are seconds since 1970. Every cookie's bytes are in one array, so that
/// storing one allocates nothing of its own.
public struct CookieJar: Sendable {
    /// The most `Set-Cookie` fields taken from one response (or lines of that form from files before the first).
    static let maximumPerResponse = 50
    /// The longest `Set-Cookie` value looked at.
    static let maximumFieldByteCount = 5000
    /// The most cookies in one request.
    static let maximumSent = 150
    /// The size a request's `Cookie: ` line stays under.
    static let maximumLineByteCount = 8190
    /// The furthest ahead a cookie's expiry is kept (RFC 6265bis: 400 days).
    static let maximumAge = 400 * 24 * 3600
    /// The longest line of a cookie file.
    static let maximumFileLineByteCount = 8_000_000

    /// `-j`: cookies without an expiry are left out when files are read.
    public var dropsSessionCookies: Bool
    /// Requests go through a proxy: `localhost` isn't this machine then, and gets no `Secure` cookies without encryption.
    public var usesProxy = false

    /// Names, values, domains, and paths of `cookies`.
    private var storage: [UInt8] = []
    /// In the order they were set; what was replaced or has expired stays, marked, until there's too much of it.
    private var cookies: [Cookie] = []
    /// The newest cookie of each bucket of name hashes, or -1; empty until the first cookie.
    private var buckets: [Int32] = []
    private var removedCount = 0
    private var lastCreation: UInt32 = 0
    private var receivedCount = 0

    private struct Cookie: Sendable {
        /// Where its bytes start in `storage`: the name, the value, the domain, the path.
        var start: Int
        var nameByteCount: Int
        var valueByteCount: Int
        var domainByteCount: Int
        var pathByteCount: Int
        /// When it expires, or 0 for a session cookie.
        var expires: Int
        /// Its place in the order of creation, kept when it's replaced.
        var creation: UInt32
        /// The next older cookie in its bucket, or -1.
        var next: Int32
        /// Sent to its domain's subdomains too.
        var includesSubdomains: Bool
        var isSecure: Bool
        var isHTTPOnly: Bool
        /// From a response, not a file.
        var isLive: Bool
        var isRemoved = false

        var name: Range<Int> { start..<start &+ nameByteCount }
        var value: Range<Int> { name.upperBound..<name.upperBound &+ valueByteCount }
        var domain: Range<Int> { value.upperBound..<value.upperBound &+ domainByteCount }
        var path: Range<Int> { domain.upperBound..<domain.upperBound &+ pathByteCount }

        func isExpired(at now: Int) -> Bool { expires != 0 && expires < now }

        /// The order cookies are sent in.
        func comes(before other: Self) -> Bool {
            if pathByteCount != other.pathByteCount { return pathByteCount > other.pathByteCount }
            if domainByteCount != other.domainByteCount { return domainByteCount > other.domainByteCount }
            if nameByteCount != other.nameByteCount { return nameByteCount > other.nameByteCount }
            return creation > other.creation
        }
    }

    /// A cookie about to be stored.
    private struct Candidate: ~Escapable {
        var name: RawSpan
        var value: RawSpan
        var domain: RawSpan
        var path: RawSpan
        var expires = 0
        var includesSubdomains = false
        var isSecure = false
        var isHTTPOnly = false

        @_lifetime(copy name, copy value, copy domain, copy path)
        init(name: RawSpan, value: RawSpan, domain: RawSpan, path: RawSpan) {
            self.name = name
            self.value = value
            self.domain = domain
            self.path = path
        }
    }

    public init(dropsSessionCookies: Bool = false) { self.dropsSessionCookies = dropsSessionCookies }

    /// How many cookies there are, expired ones not yet noticed included.
    public var count: Int { cookies.count &- removedCount }

    // MARK: Receiving

    /// A response begins: the limit on its `Set-Cookie` fields starts over.
    public mutating func beginResponse() { receivedCount = 0 }

    /// Stores the cookie of a response's `Set-Cookie` field, or ignores it: malformed, too long, not this host's to set
    /// (another domain, a single label), `Secure` or prefixed without the right to be, or one that would hide a `Secure`
    /// cookie from a request without encryption. (Responses with a 1xx status set none: don't pass theirs.)
    ///
    /// - Parameters:
    ///   - host: The host requested, or the one of `-H Host:`.
    ///   - path: The path requested: the cookie's when it has none is this one up to its last `/`.
    ///   - isSecure: The response came encrypted; `localhost`, `127.0.0.1`, and `::1` count as if it had.
    /// - Returns: Whether it was stored.
    @discardableResult
    public mutating func receive(setCookie: RawSpan, host: RawSpan, path: RawSpan, isSecure: Bool, now: Int) -> Bool {
        let host = Self.withoutBrackets(host)
        let isTrusted = isSecure || !usesProxy && Self.isThisMachine(host)
        return receive(setCookie: setCookie, host: host, path: path, isTrusted: isTrusted, isLive: true, now: now)
    }

    /// Whether `domain` is one under which strangers register names: `co.uk`, `com.au`. A cookie for all of it would be sent to all
    /// of them. There's no public suffix list here (curl's own build has libpsl's), only the shape most of them have: a
    /// country's two letters after a second level such as `co`. Others get through (`github.io`, `kyoto.jp`), and are the known
    /// gap; none that belongs to one owner is refused, unless its name is one of these words.
    private static func isPublicSuffix(_ domain: RawSpan) -> Bool {
        let count = domain.byteCount
        guard count >= 5, domain.byte(at: count &- 3) == UInt8(ascii: ".") else { return false }
        let second = domain.extracting(first: count &- 3)
        guard !second.containsByte(where: { $0.matching(UInt8(ascii: ".")) }) else { return false }
        let words: [StaticString] = ["ac", "co", "com", "edu", "gob", "gouv", "gov", "gen", "go", "ltd", "mil", "ne", "net", "nhs", "nom", "or", "org",
                                     "plc", "police", "sch", "school"]
        return words.contains { HTTPToken.equalsIgnoringCase(second, $0.bytes) }
    }

    /// `host` is `nil` for a file's line.
    private mutating func receive(
        setCookie: RawSpan, host: RawSpan?, path: RawSpan, isTrusted: Bool, isLive: Bool, now: Int
    ) -> Bool {
        guard receivedCount < Self.maximumPerResponse, setCookie.byteCount <= Self.maximumFieldByteCount,
              let parsed = HTTPSetCookie(parsing: setCookie), isTrusted || !parsed.isSecure else { return false }

        var domain = RawSpan()
        if let host { domain = host }
        var includesSubdomains = false
        if let given = parsed.domain {
            // One leading dot means nothing.
            domain = given.byte(at: 0) == UInt8(ascii: ".") ? given.extracting(droppingFirst: 1) : given
            guard domain.byteCount > 0, !Self.isPublicSuffix(domain) else { return false }
            // An address, and a name without dots, is only itself.
            var isAlone = Self.isSingleLabel(domain) || Self.isAddress(domain)
            if let host {
                isAlone = isAlone || Self.isAddress(host)
                guard isAlone ? HTTPToken.equalsIgnoringCase(host, domain) : Self.domain(domain, covers: host) else { return false }
            }
            includesSubdomains = !isAlone
        }

        var cookiePath = Self.directory(of: path)
        if let given = parsed.path { cookiePath = given }
        var cookie = Candidate(name: parsed.name, value: parsed.value, domain: domain, path: Self.storedPath(cookiePath))
        cookie.includesSubdomains = includesSubdomains
        cookie.isSecure = parsed.isSecure
        cookie.isHTTPOnly = parsed.isHTTPOnly
        if let maxAge = parsed.maxAge {
            // 1 is long past, where 0 would mean a session's.
            cookie.expires = maxAge <= 0 ? 1 : Self.capped(maxAge > Int.max &- now ? Int.max : now &+ maxAge, now: now)
        } else if let expires = parsed.expires {
            let seconds = Int(expires.secondsSince1970)
            cookie.expires = Self.capped(seconds == 0 ? 1 : seconds, now: now)
        }
        guard store(cookie, isTrusted: isTrusted, isLive: isLive, now: now) else { return false }
        receivedCount &+= 1
        return true
    }

    /// Adds `cookie`, instead of the one with its name, domain, and path, if it may.
    private mutating func store(_ cookie: borrowing Candidate, isTrusted: Bool, isLive: Bool, now: Int) -> Bool {
        // Both prefixes in this case only, as curl.
        if cookie.name.hasPrefix("__Secure-"), !cookie.isSecure { return false }
        if cookie.name.hasPrefix("__Host-"),
           !cookie.isSecure || cookie.includesSubdomains || cookie.path.byteCount != 1 { return false }
        if !isLive, dropsSessionCookies, cookie.expires == 0 { return false }

        let bucket = Self.bucket(cookie.name)
        if buckets.isEmpty { buckets = [Int32](repeating: -1, count: Self.bucketCount) }
        var replaced: Int?
        var index = Int(buckets[bucket])
        while index >= 0 {
            let old = cookies[index], oldIndex = index
            index = Int(old.next)
            guard !old.isRemoved, storage.span.bytes.extracting(old.name).bytesEqual(cookie.name) else { continue }
            if isLive, old.isExpired(at: now) {
                remove(oldIndex)
                continue
            }
            let oldDomain = storage.span.bytes.extracting(old.domain), oldPath = storage.span.bytes.extracting(old.path)
            if old.isSecure, !cookie.isSecure, !isTrusted, Self.areRelated(oldDomain, cookie.domain),
               Self.path(oldPath, isHiddenBy: cookie.path) { return false }
            if replaced == nil, old.includesSubdomains == cookie.includesSubdomains,
               HTTPToken.equalsIgnoringCase(oldDomain, cookie.domain), oldPath.bytesEqual(cookie.path) {
                // A response's cookie is newer than any file's.
                if old.isLive, !isLive { return false }
                replaced = oldIndex
            }
        }

        var creation: UInt32
        if let replaced {
            creation = cookies[replaced].creation
            remove(replaced)
        } else {
            lastCreation &+= 1
            creation = lastCreation
        }
        if removedCount > 64, removedCount > cookies.count / 2 { compact() }

        let start = storage.count
        storage.append(copying: cookie.name)
        storage.append(copying: cookie.value)
        storage.append(copying: cookie.domain)
        storage.append(copying: cookie.path)
        cookies.append(Cookie(
            start: start, nameByteCount: cookie.name.byteCount, valueByteCount: cookie.value.byteCount,
            domainByteCount: cookie.domain.byteCount, pathByteCount: cookie.path.byteCount,
            expires: cookie.expires, creation: creation, next: buckets[bucket],
            includesSubdomains: cookie.includesSubdomains, isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly,
            isLive: isLive
        ))
        buckets[bucket] = Int32(cookies.count &- 1)
        return true
    }

    private mutating func remove(_ index: Int) {
        cookies[index].isRemoved = true
        removedCount &+= 1
    }

    private mutating func removeExpired(now: Int) {
        for index in cookies.indices where !cookies[index].isRemoved && cookies[index].isExpired(at: now) {
            remove(index)
        }
    }

    /// Drops the bytes of removed cookies: without this a server setting one cookie forever would fill memory.
    private mutating func compact() {
        var kept: [UInt8] = []
        var live: [Cookie] = []
        live.reserveCapacity(cookies.count &- removedCount)
        buckets = [Int32](repeating: -1, count: Self.bucketCount)
        for var cookie in cookies where !cookie.isRemoved {
            let bucket = Self.bucket(storage.span.bytes.extracting(cookie.name))
            let bytes = storage[cookie.start..<cookie.path.upperBound]
            cookie.start = kept.count
            cookie.next = buckets[bucket]
            buckets[bucket] = Int32(live.count)
            kept.append(contentsOf: bytes)
            live.append(cookie)
        }
        storage = kept
        cookies = live
        removedCount = 0
    }

    // MARK: Sending

    /// Appends to `output` the value of the `Cookie` field for a request, `name=value; …`: the longest path first, then
    /// the longest domain, the longest name, and the newest; then `extra` (`-b NAME=VALUE`), unless the line has reached
    /// its limit.
    ///
    /// - Returns: `false`, with nothing appended, when there's nothing to send.
    @discardableResult
    public func write(
        for host: RawSpan, path: RawSpan, isSecure: Bool, now: Int, appending extra: [UInt8] = [], to output: inout [UInt8]
    ) -> Bool {
        let start = output.count
        var isFull = false
        if !cookies.isEmpty {
            let host = Self.withoutBrackets(host)
            isFull = !writeMatches(host: host, path: path, isSecure: isSecure || !usesProxy && Self.isThisMachine(host), now: now, to: &output)
        }
        if !isFull, !extra.isEmpty {
            if output.count > start { output.append(text: "; ") }
            output.append(contentsOf: extra)
        }
        return output.count > start
    }

    /// `false` when the line's limit left some out.
    private func writeMatches(host: RawSpan, path: RawSpan, isSecure: Bool, now: Int, to output: inout [UInt8]) -> Bool {
        let bytes = storage.span.bytes
        let isAddress = Self.isAddress(host)
        // The matches, sorted: indices in `cookies`.
        var matches = InlineArray<150, Int32>(repeating: 0)
        var count = 0
        for index in cookies.indices {
            let cookie = cookies[index]
            guard !cookie.isRemoved, !cookie.isExpired(at: now), isSecure || !cookie.isSecure else { continue }
            let domain = bytes.extracting(cookie.domain)
            guard cookie.includesSubdomains && !isAddress
                ? Self.domain(domain, covers: host) : HTTPToken.equalsIgnoringCase(domain, host),
                Self.path(bytes.extracting(cookie.path), covers: path) else { continue }
            var place = count
            while place > 0, cookie.comes(before: cookies[Int(matches[place &- 1])]) {
                matches[place] = matches[place &- 1]
                place &-= 1
            }
            matches[place] = Int32(index)
            count &+= 1
            if count == Self.maximumSent { break }
        }

        // `Cookie: ` counts.
        var lineByteCount = 8
        for place in 0..<count {
            let cookie = cookies[Int(matches[place])]
            let added = cookie.nameByteCount &+ cookie.valueByteCount &+ 1
            guard lineByteCount &+ added < Self.maximumLineByteCount else { return false }
            if place > 0 { output.append(text: "; ") }
            output.append(contentsOf: storage[cookie.name])
            output.append(UInt8(ascii: "="))
            output.append(contentsOf: storage[cookie.value])
            lineByteCount &+= added &+ (place > 0 ? 2 : 0)
        }
        return true
    }

    // MARK: Files

    /// What came of reading a cookie file. curl goes on after each, and says so only with `-v`.
    public enum LoadResult: Sendable, Equatable {
        case loaded
        /// The file couldn't be opened or read (`errno`).
        case failed(Int32)
        /// The path names a folder.
        case isDirectory
        /// A line of more than 8 MB: what came before it was read.
        case lineTooLong
    }

    /// Adds the cookies of the file at `path` (`-` is standard input, an empty path no file): curl's format, or lines
    /// `Set-Cookie: …` as a server sends them. Lines that are neither are skipped, and expired cookies left out.
    ///
    /// A `Set-Cookie` line without `Domain` has no host, and is sent to none.
    public mutating func load(path: [UInt8], now: Int) -> LoadResult {
        guard !path.isEmpty else { return .loaded }
        let isStandardInput = path.elementsEqual([UInt8(ascii: "-")])
        var descriptor = STDIN_FILENO
        if !isStandardInput {
            descriptor = SystemFile.open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return .failed(errno) }
        }
        defer { if !isStandardInput { close(descriptor) } }
        var contents: [UInt8] = []
        let result = SystemFile.readAll(descriptor, maximumLineByteCount: Self.maximumFileLineByteCount, into: &contents)
        load(contents.span.bytes, now: now)
        return result
    }

    /// Adds the cookies of a cookie file's contents, as ``load(path:now:)``.
    public mutating func load(_ contents: RawSpan, now: Int) {
        var position = 0
        while position < contents.byteCount {
            let rest = contents.extracting(droppingFirst: position)
            let length = rest.firstByteOffset(where: { $0.matching(0x0A) }) ?? rest.byteCount
            position &+= length &+ 1
            var line = rest.extracting(0..<length)
            // Everything ends at a CR.
            if let end = line.firstByteOffset(where: { $0.matching(0x0D) }) { line = line.extracting(0..<end) }
            loadLine(line, now: now)
        }
        removeExpired(now: now)
    }

    private mutating func loadLine(_ line: RawSpan, now: Int) {
        let prefix: StaticString = "set-cookie:"
        if line.byteCount >= prefix.utf8CodeUnitCount,
           HTTPToken.equalsIgnoringCase(line.extracting(0..<prefix.utf8CodeUnitCount), prefix) {
            var start = prefix.utf8CodeUnitCount
            while start < line.byteCount, line.byte(at: start) == 0x20 || line.byte(at: start) == 0x09 {
                start &+= 1
            }
            _ = receive(setCookie: line.extracting(droppingFirst: start), host: nil, path: RawSpan(), isTrusted: true, isLive: false, now: now)
        } else if receivedCount < Self.maximumPerResponse {
            loadNetscapeLine(line, now: now)
        }
    }

    /// `domain TAB subdomains TAB path TAB secure TAB expires TAB name TAB value`.
    private mutating func loadNetscapeLine(_ whole: RawSpan, now: Int) {
        let isHTTPOnly = whole.hasPrefix("#HttpOnly_")
        let line = isHTTPOnly ? whole.extracting(droppingFirst: 10) : whole
        guard line.byteCount > 0, line.byte(at: 0) != UInt8(ascii: "#") else { return }

        var fields = Fields(rest: line)
        guard var domain = fields.next() else { return }
        if domain.byteCount > 0, domain.byte(at: 0) == UInt8(ascii: ".") { domain = domain.extracting(droppingFirst: 1) }
        guard domain.byteCount > 0, let subdomains = fields.next(), let third = fields.next() else { return }
        var cookie = Candidate(name: RawSpan(), value: RawSpan(), domain: domain, path: Self.rootPath.bytes)
        cookie.isHTTPOnly = isHTTPOnly
        cookie.includesSubdomains = Self.isStart(subdomains, of: "true", ignoringCase: true)

        // A file may leave the path out: the field is `secure`'s then. An empty one reads as that too, as in curl.
        if Self.isStart(third, of: "TRUE", ignoringCase: false) || Self.isStart(third, of: "FALSE", ignoringCase: false) {
            cookie.isSecure = Self.isStart(third, of: "true", ignoringCase: true)
        } else {
            cookie.path = Self.storedPath(third)
            guard let secure = fields.next() else { return }
            cookie.isSecure = Self.isStart(secure, of: "true", ignoringCase: true)
        }
        guard let expires = fields.next(), let seconds = Self.leadingNumber(expires),
              let name = fields.next(), name.byteCount > 0, !Self.hasControl(name) else { return }
        cookie.expires = seconds
        cookie.name = name
        // A missing value is an empty one.
        if let value = fields.next() {
            guard !Self.hasControl(value), fields.isAtEnd else { return }
            cookie.value = value
        }
        _ = store(cookie, isTrusted: true, isLive: false, now: now)
    }

    /// A line's fields, split at tabs.
    private struct Fields: ~Escapable {
        var rest: RawSpan
        var isAtEnd = false

        @_lifetime(copy rest)
        init(rest: RawSpan) { self.rest = rest }

        @_lifetime(copy self)
        mutating func next() -> RawSpan? {
            guard !isAtEnd else { return nil }
            let length = rest.firstByteOffset(where: { $0.matching(0x09) })
            let field = rest.extracting(0..<(length ?? rest.byteCount))
            if let length { rest = rest.extracting(droppingFirst: length &+ 1) } else { isAtEnd = true }
            return field
        }
    }

    /// The jar as curl writes it: a heading, then a line for each cookie with a domain that hasn't expired, newest first.
    public func serialized(now: Int) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(Self.heading.utf8CodeUnitCount &+ storage.count &+ count &* 48)
        output.append(text: Self.heading)
        var order = cookies.indices.filter { !cookies[$0].isRemoved && !cookies[$0].isExpired(at: now) && cookies[$0].domainByteCount > 0 }
        order.sort { cookies[$0].creation > cookies[$1].creation }
        for index in order {
            let cookie = cookies[index]
            if cookie.isHTTPOnly { output.append(text: "#HttpOnly_") }
            if cookie.includesSubdomains, storage[cookie.domain.lowerBound] != UInt8(ascii: ".") { output.append(UInt8(ascii: ".")) }
            output.append(contentsOf: storage[cookie.domain])
            output.append(text: cookie.includesSubdomains ? "\tTRUE\t" : "\tFALSE\t")
            output.append(contentsOf: storage[cookie.path])
            output.append(text: cookie.isSecure ? "\tTRUE\t" : "\tFALSE\t")
            output.append(decimal: cookie.expires)
            output.append(UInt8(ascii: "\t"))
            output.append(contentsOf: storage[cookie.name])
            output.append(UInt8(ascii: "\t"))
            output.append(contentsOf: storage[cookie.value])
            output.append(UInt8(ascii: "\n"))
        }
        return output
    }

    /// Writes the jar to the file at `path` (`-` is standard output: flush what's buffered first). A regular file is
    /// replaced whole, by a temporary one beside it that takes its permissions; anything else (a device, a pipe) is
    /// written to.
    ///
    /// curl only mentions a failure, with `-v`, and still ends with 0.
    public func save(path: [UInt8], now: Int) throws(TransferError) {
        let contents = serialized(now: now)
        let isWritten = path.elementsEqual([UInt8(ascii: "-")])
            ? SystemFile.writeAll(STDOUT_FILENO, contents) : SystemFile.replace(path, with: contents)
        guard isWritten else {
            throw TransferError(.writeError, "Failed writing received data to disk/application", systemError: errno)
        }
    }

    private static let heading: StaticString =
        "# Netscape HTTP Cookie File\n# https://curl.se/docs/http-cookies.html\n# This file was generated by libcurl! Edit at your own risk.\n\n"
    private static let rootPath: StaticString = "/"

    // MARK: Rules

    private static let bucketCount = 512

    private static func bucket(_ name: RawSpan) -> Int {
        var hash: UInt32 = 5381
        for offset in 0..<name.byteCount {
            hash = (hash &* 33) ^ UInt32(name.byte(at: offset))
        }
        return Int((hash ^ (hash &>> 16)) % UInt32(bucketCount))
    }

    /// No further ahead than the limit, and then on a whole minute, as curl.
    private static func capped(_ expires: Int, now: Int) -> Int {
        let limit = now &+ maximumAge
        return expires > limit ? (limit &+ 30) / 60 * 60 : expires
    }

    /// Whether `host` is `domain` or a name under it.
    private static func domain(_ domain: RawSpan, covers host: RawSpan) -> Bool {
        let extra = host.byteCount &- domain.byteCount
        guard extra >= 0, HTTPToken.equalsIgnoringCase(host.extracting(droppingFirst: extra), domain) else { return false }
        return extra == 0 || host.byte(at: extra &- 1) == UInt8(ascii: ".")
    }

    private static func areRelated(_ one: RawSpan, _ other: RawSpan) -> Bool {
        domain(one, covers: other) || domain(other, covers: one)
    }

    /// Whether a request for `path` gets the cookies of `cookiePath`: the same, or below it.
    private static func path(_ cookiePath: RawSpan, covers path: RawSpan) -> Bool {
        if cookiePath.byteCount == 1 { return true }
        guard path.byteCount >= cookiePath.byteCount, path.extracting(0..<cookiePath.byteCount).bytesEqual(cookiePath) else { return false }
        return path.byteCount == cookiePath.byteCount || path.byte(at: cookiePath.byteCount) == UInt8(ascii: "/")
    }

    /// Whether a cookie for `path` would be sent in place of one for `secured`, by the first folder of that one's path.
    private static func path(_ secured: RawSpan, isHiddenBy path: RawSpan) -> Bool {
        var length = 1
        while length < secured.byteCount, secured.byte(at: length) != UInt8(ascii: "/") {
            length &+= 1
        }
        return path.byteCount >= length && path.extracting(0..<length).bytesEqual(secured.extracting(0..<length))
    }

    /// `path` up to its last `/`, that included.
    @_lifetime(copy path)
    private static func directory(of path: RawSpan) -> RawSpan {
        var end = path.byteCount
        while end > 0, path.byte(at: end &- 1) != UInt8(ascii: "/") {
            end &-= 1
        }
        return path.extracting(0..<end)
    }

    /// A path as it's stored: without quotes and without its last `/`; `/` for one that isn't absolute.
    @_lifetime(copy given)
    private static func storedPath(_ given: RawSpan) -> RawSpan {
        var start = 0, end = given.byteCount
        if end > 0, given.byte(at: 0) == UInt8(ascii: "\"") {
            start = 1
            if end > 1, given.byte(at: end &- 1) == UInt8(ascii: "\"") { end &-= 1 }
        }
        guard start < end, given.byte(at: start) == UInt8(ascii: "/") else { return rootPath.bytes }
        if end &- start > 1, given.byte(at: end &- 1) == UInt8(ascii: "/") { end &-= 1 }
        return given.extracting(start..<end)
    }

    /// Whether `domain` has no dot, or only a last one: a top-level domain, or a host of the local network.
    private static func isSingleLabel(_ domain: RawSpan) -> Bool {
        let dot = domain.firstByteOffset(where: { $0.matching(0x2E) }) ?? domain.byteCount
        return dot &+ 1 >= domain.byteCount
    }

    private static func isThisMachine(_ host: RawSpan) -> Bool {
        HTTPToken.equalsIgnoringCase(host, "localhost") || HTTPToken.equalsIgnoringCase(host, "127.0.0.1")
            || HTTPToken.equalsIgnoringCase(host, "::1")
    }

    @_lifetime(copy host)
    private static func withoutBrackets(_ host: RawSpan) -> RawSpan {
        guard host.byteCount >= 2, host.byte(at: 0) == UInt8(ascii: "["), host.byte(at: host.byteCount &- 1) == UInt8(ascii: "]") else {
            return host
        }
        return host.extracting(1..<host.byteCount &- 1)
    }

    /// Whether `host` is an IP address. A name can't have a colon, so one decides IPv6; IPv4 is four numbers to 255
    /// without leading zeros, as `inet_pton` takes them.
    private static func isAddress(_ host: RawSpan) -> Bool {
        if host.firstByteOffset(where: { $0.matching(0x3A) }) != nil { return true }
        var parts = 1, digits = 0, value = 0
        for offset in 0..<host.byteCount {
            let byte = host.byte(at: offset)
            if byte == UInt8(ascii: "."), digits > 0 {
                parts &+= 1
                digits = 0
                value = 0
                continue
            }
            guard byte &- 0x30 <= 9, digits == 0 || value > 0 else { return false }
            value = value &* 10 &+ Int(byte &- 0x30)
            digits &+= 1
            guard value <= 255 else { return false }
        }
        return parts == 4 && digits > 0
    }

    /// Whether `field` is `text` or its first bytes, none included: how curl compares a file's `TRUE` and `FALSE`.
    /// `text` is lowercase when case is ignored.
    private static func isStart(_ field: RawSpan, of text: StaticString, ignoringCase: Bool) -> Bool {
        guard field.byteCount <= text.utf8CodeUnitCount else { return false }
        let start = text.bytes.extracting(0..<field.byteCount)
        return ignoringCase ? HTTPToken.equalsIgnoringCase(field, start) : field.bytesEqual(start)
    }

    /// The number `field` begins with, or `nil` without one or past what fits.
    private static func leadingNumber(_ field: RawSpan) -> Int? {
        var number = 0, offset = 0
        while offset < field.byteCount, case let digit = field.byte(at: offset) &- 0x30, digit <= 9 {
            let (product, overflowed) = number.multipliedReportingOverflow(by: 10)
            let (sum, carried) = product.addingReportingOverflow(Int(digit))
            guard !overflowed, !carried else { return nil }
            number = sum
            offset &+= 1
        }
        return offset > 0 ? number : nil
    }

    private static func hasControl(_ bytes: RawSpan) -> Bool {
        for offset in 0..<bytes.byteCount where bytes.byte(at: offset) < 0x20 || bytes.byte(at: offset) == 0x7F {
            return true
        }
        return false
    }
}
