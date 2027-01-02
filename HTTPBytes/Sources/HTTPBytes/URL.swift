public import Bytes

/// Why text isn't an ``HTTPURL``.
///
/// The cases are libcurl's (`CURLUcode`), named for what's wrong: an application that speaks as curl maps each to its
/// message.
@frozen
public enum HTTPURLError: Error, Sendable, Hashable {
    /// The text is empty.
    case empty
    /// The text is longer than ``HTTPURL/maximumByteCount``.
    case tooLong
    /// No scheme, or something that can't be one, before the `:`, and no default was given.
    case missingScheme
    /// A scheme other than `http` and `https` (``HTTPURL/scheme(of:)`` says which).
    case unsupportedScheme
    /// No slash after the scheme, or more than three.
    case invalidSlashes
    /// A backslash where the authority's port or end should be.
    case backslash
    /// A port that isn't a decimal number from 0 to 65535, or something other than a port after an IPv6 address.
    case invalidPort
    /// An IPv6 address or its zone is malformed, or the bracket isn't closed.
    case invalidIPv6
    /// The host has a character no host has, or ends with two dots.
    case invalidHost
    /// The host has bytes above 0x7F: an internationalized name, which must be given in its `xn--` form, or read by who can make it that
    /// (``HTTPURL/init(parsing:defaultScheme:options:asciiHost:)``).
    case internationalizedHost
    /// No host.
    case emptyHost
    /// A control character or space in the user name.
    case invalidUser
    /// A control character or space in the password.
    case invalidPassword
    /// A control character or space in the path.
    case invalidPath
    /// A control character or space in the query.
    case invalidQuery
    /// A control character or space in the fragment.
    case invalidFragment
}

/// An `http` or `https` URL, normalized, its bytes in one piece: making one allocates once at most (not at all for a text of up to
/// 64 bytes that is such a URL already, without user information), reading its parts doesn't.
///
/// It reads what people type and servers send, as curl's URL API does (compared with libcurl 8.24.0's): a missing scheme,
/// one to three slashes, `127.1`, percent-encoded hosts, a query straight after the host. ``bytes`` is then
/// `scheme://[user[:password]@]host[:port]/path[?query][#fragment]`, with the host decoded, numeric addresses in their
/// canonical form, and dot segments removed.
///
/// ```swift
/// let url = try HTTPURL("example.com/a/../b?c")   // http://example.com/b?c
/// let next = try url.resolving(location, options: .redirect)
/// ```
///
/// The host keeps its case, as curl's does: compare without case (``hasSameOrigin(as:)``).
public struct HTTPURL: Sendable {
    /// The longest text that's parsed: 8,000,000 bytes, as curl.
    public static let maximumByteCount = 8_000_000

    /// The schemes.
    @frozen
    public enum Scheme: Sendable, Hashable {
        /// `http`
        case http
        /// `https`
        case https

        /// The port when a URL names none: 80 or 443.
        @inlinable
        public var defaultPort: UInt16 { self == .http ? 80 : 443 }

        /// `http` or `https`.
        @inlinable
        public var name: StaticString { self == .http ? "http" : "https" }

        @usableFromInline
        var byteCount: Int { self == .http ? 4 : 5 }

        /// The scheme named `name`, ignoring case.
        init?(_ name: RawSpan) {
            if name.equalsIgnoringASCIICase("http") {
                self = .http
            } else if name.equalsIgnoringASCIICase("https") {
                self = .https
            } else {
                return nil
            }
        }
    }

    /// How text is read.
    @frozen
    public struct Options: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8

        @inlinable
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// Dot segments stay (`--path-as-is`). A relative reference's path is always resolved.
        public static let pathAsIs = Options(rawValue: 1)
        /// Spaces are allowed in the user information, path, query, and fragment.
        public static let allowsSpaces = Options(rawValue: 2)
        /// The path, query, and fragment are percent-encoded where they need it (``HTTPPercentEncoding``'s `normalize`, a
        /// query's spaces as `+`) instead of refused.
        public static let percentEncodes = Options(rawValue: 4)
        /// A `?` or `#` with nothing after it is dropped.
        public static let dropsEmptyParts = Options(rawValue: 8)

        /// What curl does with a `Location`.
        public static let redirect: Options = [.allowsSpaces, .percentEncodes, .dropsEmptyParts]
    }

    /// The bytes, unless they're in `short`: then it's empty.
    @export(implementation) private(set) var storage: [UInt8]
    /// The bytes of a URL of up to 64 that `init(parsing:)` found normal, `shortCount` of them, and zeros. (Never one with user information, which mustn't
    /// be left behind wherever a copy was.)
    @export(implementation) private(set) var short: InlineArray<64, UInt8>
    @export(implementation) private(set) var shortCount: UInt8
    // Offsets into the bytes, all set by `Layout`: at most three times `maximumByteCount` and a little.
    @export(implementation) private(set) var layout: Layout

    /// The most bytes that are kept in `short`.
    static var shortByteCount: Int { 64 }

    /// Where the parts are.
    @usableFromInline
    struct Layout: Sendable, Hashable {
        @usableFromInline var scheme = HTTPURL.Scheme.http
        @usableFromInline var hostKind = HTTPHost.Kind.registeredName
        @usableFromInline var hasPassword = false
        @usableFromInline var pathIsNormalized = true
        /// The port, or the scheme's default.
        @usableFromInline var port: UInt16 = 0
        /// The user name's end: `:` or `@`, or the authority's start if there's no user information.
        @usableFromInline var userEnd: UInt32 = 0
        /// Where the host starts, its bracket included: after `@`, if there is one.
        @usableFromInline var authorityHostStart: UInt32 = 0
        /// The host without brackets or a zone.
        @usableFromInline var hostStart: UInt32 = 0
        @usableFromInline var hostEnd: UInt32 = 0
        /// The zone's start and the end of the host with its bracket; the zone ends before the bracket.
        @usableFromInline var zoneStart: UInt32 = 0
        @usableFromInline var authorityHostEnd: UInt32 = 0
        /// Where the path starts: after the port.
        @usableFromInline var pathStart: UInt32 = 0
        /// Where the path ends: `?`, `#`, or the end.
        @usableFromInline var pathEnd: UInt32 = 0
        /// Where the query ends: `#`, or the end.
        @usableFromInline var queryEnd: UInt32 = 0
    }

    init(storage: [UInt8], layout: Layout) {
        self.storage = storage
        short = InlineArray(repeating: 0)
        shortCount = 0
        self.layout = layout
    }

    /// (Out of line, for the registers of those who don't need it.)
    @inline(never)
    private static func copy(_ text: RawSpan) -> [UInt8] { [UInt8](copying: text) }

    /// `text`, which has 8 to 64 bytes, and zeros after it.
    @inline(__always)
    private static func shortBytes(_ text: RawSpan) -> InlineArray<64, UInt8> {
        precondition(8...shortByteCount ~= text.byteCount, "Text that doesn't fit where it's kept")
        var short = InlineArray<64, UInt8>(repeating: 0)
        var span = short.mutableSpan, output = span.mutableBytes
        let bytes = UncheckedRawSpan(text), count = text.byteCount
        if likely(count >= 16) {
            // Vectors that overlap, each of them ending with the text at the latest.
            let last = count &- 16, second = min(16, last), third = min(32, last), fourth = min(48, last)
            // Unsafe: unchecked loads. Safe: they start from 0 through `count - 16`.
            output.storeBytes(of: unsafe bytes.sixteenBytes(at: 0), toByteOffset: 0, as: SIMD16<UInt8>.self)
            output.storeBytes(of: unsafe bytes.sixteenBytes(at: second), toByteOffset: second, as: SIMD16<UInt8>.self)
            output.storeBytes(of: unsafe bytes.sixteenBytes(at: third), toByteOffset: third, as: SIMD16<UInt8>.self)
            output.storeBytes(of: unsafe bytes.sixteenBytes(at: fourth), toByteOffset: fourth, as: SIMD16<UInt8>.self)
        } else {
            // Unsafe and safe as above, with 8.
            output.storeBytes(of: unsafe bytes.eightBytes(at: 0).littleEndian, toByteOffset: 0, as: UInt64.self)
            output.storeBytes(of: unsafe bytes.eightBytes(at: count &- 8).littleEndian, toByteOffset: count &- 8, as: UInt64.self)
        }
        return short
    }
}

extension HTTPURL: CustomStringConvertible {
    /// The URL without its password, if it has one. (The user name is there, and so is a secret in the query.)
    public var description: String {
        guard layout.hasPassword else { return String(decoding: [UInt8](copying: bytes), as: UTF8.self) }
        // From the `:` up to the `@`.
        let end = Int(layout.authorityHostStart) &- 1
        return String(decoding: [UInt8](copying: bytes.extracting(..<Int(layout.userEnd))) + [UInt8](copying: bytes.extracting(end...)), as: UTF8.self)
    }
}

extension HTTPURL: Hashable {
    public static func ==(a: Self, b: Self) -> Bool { a.layout == b.layout && a.bytes.bytesEqual(b.bytes) }

    public func hash(into hasher: inout Hasher) {
        // Unsafe: the bytes as a buffer. Safe: it's only read, and within the closure. (Where the parts are follows from the bytes.)
        bytes.withUnsafeBytes { buffer in unsafe hasher.combine(bytes: buffer) }
    }
}

// MARK: - Parts

public extension HTTPURL {
    /// The whole URL, user information and fragment included.
    @inlinable
    var bytes: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe: an unchecked sub-span. Safe: `shortCount` is at most `short`'s 64 bytes.
            if shortCount > 0 { return unsafe short.span.bytes.extracting(unchecked: 0..<Int(shortCount)) }
            return storage.span.bytes
        }
    }

    /// Those of a URL's `bytes` from `start` to `end`, two of its layout's offsets.
    ///
    /// (Unsafe, and every use of it: an unchecked sub-span. Safe: a URL's bytes and layout are made together, and never changed.)
    @unsafe @inlinable @inline(__always)
    @_lifetime(copy bytes)
    internal static func part(_ bytes: RawSpan, _ start: UInt32, _ end: UInt32) -> RawSpan {
        assert(start <= end && Int(end) <= bytes.byteCount, "A URL's part outside it")
        // Unsafe: an unchecked sub-span. Safe: whoever made `layout` put its offsets in order and in the bytes.
        return unsafe bytes.extracting(unchecked: Range(uncheckedBounds: (Int(start), Int(end))))
    }

    /// The scheme.
    @inlinable
    var scheme: Scheme { layout.scheme }

    /// The user name, still percent-encoded (``HTTPPercentEncoding/decodeLeniently(_:to:)`` decodes it as curl does):
    /// `nil` without user information, empty for `:password@` and `@`.
    var user: RawSpan? {
        @_lifetime(borrow self)
        get {
            let start = layout.scheme.byteCount &+ 3
            guard Int(layout.authorityHostStart) > start else { return nil }
            return bytes.extracting(start..<Int(layout.userEnd))
        }
    }

    /// The password, still percent-encoded: `nil` without a `:`, empty for `user:@`.
    var password: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard layout.hasPassword else { return nil }
            return bytes.extracting(Int(layout.userEnd) &+ 1..<Int(layout.authorityHostStart) &- 1)
        }
    }

    /// The host: a name, an IPv4 address in four decimal octets, or an IPv6 address without its brackets and zone.
    /// Never empty.
    @inlinable
    var host: RawSpan {
        @_lifetime(borrow self)
        get { unsafe Self.part(bytes, layout.hostStart, layout.hostEnd) }
    }

    /// The host's kind: `.registeredName`, `.ipv4`, or `.ipv6`.
    @inlinable
    var hostKind: HTTPHost.Kind { layout.hostKind }

    /// An IPv6 address's zone (`eth0` in `[fe80::1%25eth0]`), if it has one.
    var zoneID: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard layout.zoneStart > 0 else { return nil }
            return bytes.extracting(Int(layout.zoneStart)..<Int(layout.authorityHostEnd) &- 1)
        }
    }

    /// The port to connect to: the URL's, or the scheme's default.
    @inlinable
    var port: UInt16 { layout.port }

    /// Whether the URL names its port (even the default).
    var hasExplicitPort: Bool { layout.pathStart > layout.authorityHostEnd }

    /// The path: `/` at least.
    @inlinable
    var path: RawSpan {
        @_lifetime(borrow self)
        get { unsafe Self.part(bytes, layout.pathStart, layout.pathEnd) }
    }

    /// What follows `?`, if there's one.
    @inlinable
    var query: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard layout.queryEnd > layout.pathEnd else { return nil }
            return unsafe Self.part(bytes, layout.pathEnd &+ 1, layout.queryEnd)
        }
    }

    /// What follows `#`, if there's one.
    @inlinable
    var fragment: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard Int(layout.queryEnd) < bytes.byteCount else { return nil }
            return bytes.extracting(droppingFirst: Int(layout.queryEnd) &+ 1)
        }
    }

    /// Whether credentials given for one URL may be sent to the other: the same scheme, host (ignoring case), zone, and
    /// port.
    func hasSameOrigin(as other: HTTPURL) -> Bool {
        guard scheme == other.scheme, port == other.port, host.equalsIgnoringASCIICase(other.host) else { return false }
        return switch (zoneID, other.zoneID) {
        case (nil, nil): true
        case let (zone?, otherZone?): zone.equalsIgnoringASCIICase(otherZone)
        default: false
        }
    }
}

// MARK: - Writing

public extension HTTPURL {
    /// The origin-form request target, path and query, where it can be sent as it's stored: `nil` if the path has bytes
    /// to encode, when ``writeRequestTarget(to:)`` gives it.
    var requestTarget: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard layout.pathIsNormalized else { return nil }
            return unsafe Self.part(bytes, layout.pathStart, layout.queryEnd)
        }
    }

    /// How many bytes ``writeRequestTarget(to:)`` writes.
    var requestTargetByteCount: Int {
        let query = Int(layout.queryEnd &- layout.pathEnd)
        return query &+ (layout.pathIsNormalized ? path.byteCount : HTTPPercentEncoding.normalizedByteCount(path))
    }

    /// Writes the origin-form request target: the path, percent-encoded where it must be, and the query as it is (as
    /// curl, which sends a query's bytes untouched).
    func writeRequestTarget(to writer: inout AlignedBytesWriter) throws(BytesError) {
        if let requestTarget { return try writer.write(requestTarget) }
        try HTTPPercentEncoding.normalize(path, to: &writer)
        try writer.write(bytes.extracting(Int(layout.pathEnd)..<Int(layout.queryEnd)))
    }

    /// The value of `Host` (and of `:authority`) where it can be sent as it's stored: `nil` if there's a zone, which isn't sent, when ``writeHost(to:)`` gives it.
    var hostWithPort: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard layout.zoneStart == 0 else { return nil }
            return unsafe Self.part(bytes, layout.authorityHostStart, port == scheme.defaultPort ? layout.authorityHostEnd : layout.pathStart)
        }
    }

    /// How many bytes ``writeHost(to:)`` writes.
    var hostByteCount: Int {
        let brackets = layout.hostKind == .ipv6 ? 2 : 0
        return host.byteCount &+ brackets &+ (port == scheme.defaultPort ? 0 : Int(layout.pathStart &- layout.authorityHostEnd))
    }

    /// Writes the value of `Host` (and of `:authority`): the host, in brackets and without its zone if it's an IPv6
    /// address, and the port unless it's the scheme's default.
    func writeHost(to writer: inout AlignedBytesWriter) throws(BytesError) {
        if layout.hostKind == .ipv6 {
            try writer.write(0x5B as UInt8)
            try writer.write(host)
            try writer.write(0x5D as UInt8)
        } else {
            try writer.write(host)
        }
        guard port != scheme.defaultPort else { return }
        try writer.write(bytes.extracting(Int(layout.authorityHostEnd)..<Int(layout.pathStart)))
    }

    /// How many bytes ``writeWithoutUserInfo(to:)`` writes.
    var byteCountWithoutUserInfo: Int { bytes.byteCount &- (Int(layout.authorityHostStart) &- scheme.byteCount &- 3) }

    /// Writes the URL without its user name and password: what can be shown or logged.
    func writeWithoutUserInfo(to writer: inout AlignedBytesWriter) throws(BytesError) {
        try writer.write(bytes.extracting(first: scheme.byteCount &+ 3))
        try writer.write(bytes.extracting(droppingFirst: Int(layout.authorityHostStart)))
    }
}

public extension HTTPURL {
    /// Takes the user name and password out, if there are any: for a URL that's kept for longer than they're needed.
    ///
    /// They're written over where they were, unless something else has the same URL: that keeps them. (As does the text it was parsed from.)
    @inline(never)
    mutating func removeUserInfo() {
        let start = scheme.byteCount &+ 3, end = Int(layout.authorityHostStart), count = end &- start
        guard count > 0 else { return }
        // (`storage`, then: `short` has none.)
        for index in start..<end { storage[index] = 0 }
        storage.removeSubrange(start..<end)
        layout.moveHost(by: count)
    }
}

private extension HTTPURL.Layout {
    /// What's after the user information, once `count` bytes of it are gone.
    mutating func moveHost(by count: Int) {
        let count = UInt32(count)
        hasPassword = false
        authorityHostStart -= count
        userEnd = authorityHostStart
        hostStart -= count
        hostEnd -= count
        // (0 without one.)
        if zoneStart > 0 { zoneStart -= count }
        authorityHostEnd -= count
        pathStart -= count
        pathEnd -= count
        queryEnd -= count
    }
}

// MARK: - Parsing

public extension HTTPURL {
    /// Parses a URL as a person types it or a `Location` spells it.
    ///
    /// - Parameters:
    ///   - text: The URL, without surrounding space.
    ///   - defaultScheme: The scheme of text that has none (`example.com/path`), where `host:80` is a host and a port;
    ///     with `nil`, such text is refused and a scheme needn't be followed by a slash to be one.
    ///   - options: How it's read.
    /// - Throws: ``HTTPURLError``.
    init(parsing text: RawSpan, defaultScheme: Scheme? = .http, options: Options = []) throws(HTTPURLError) {
        if let layout = Layout(ofNormal: text, options) {
            self.layout = layout
            let count = text.byteCount
            if count <= Self.shortByteCount {
                storage = []
                short = Self.shortBytes(text)
                shortCount = UInt8(truncatingIfNeeded: count)
            } else {
                storage = Self.copy(text)
                short = InlineArray(repeating: 0)
                shortCount = 0
            }
        } else {
            self = try Self.normalizing(text, defaultScheme, options)
        }
    }

    /// The same for a string.
    init(_ text: String, defaultScheme: Scheme? = .http, options: Options = []) throws(HTTPURLError) {
        try self.init(parsing: text.utf8Span.span.bytes, defaultScheme: defaultScheme, options: options)
    }

    /// The same with internationalized names, which someone else has to know: UTS 46's tables aren't here.
    ///
    /// - Parameter asciiHost: Asked only about a host with bytes above 0x7F, decoded if it was percent-encoded: its `xn--` form, or `nil` if it has
    ///   none (``HTTPURLError/internationalizedHost``). What it says is the URL's host from then on, and read as any other: full-width digits may
    ///   be an address, and a full-width `#` is refused.
    init(parsing text: RawSpan, defaultScheme: Scheme? = .http, options: Options = [], asciiHost: (RawSpan) -> [UInt8]?) throws(HTTPURLError) {
        do throws(HTTPURLError) {
            try self.init(parsing: text, defaultScheme: defaultScheme, options: options)
        } catch {
            guard error == .internationalizedHost else { throw error }
            let text = try Self.converting(text, needsSlash: defaultScheme != nil, asciiHost)
            try self.init(parsing: text.span.bytes, defaultScheme: defaultScheme, options: options)
        }
    }

    /// What ``init(parsing:defaultScheme:options:)`` gives for any text.
    @inline(never)
    private static func normalizing(_ text: RawSpan, _ defaultScheme: Scheme?, _ options: Options) throws(HTTPURLError) -> HTTPURL {
        guard text.byteCount > 0 else { throw .empty }
        guard text.byteCount <= maximumByteCount else { throw .tooLong }
        let schemeCount = schemeByteCount(text, needsSlash: defaultScheme != nil)
        guard schemeCount > 0 else {
            guard let defaultScheme else { throw .missingScheme }
            return try build(defaultScheme, text, hasScheme: false, isRelative: false, options)
        }
        guard let scheme = Scheme(text.extracting(first: schemeCount)) else { throw .unsupportedScheme }
        let rest = try afterSlashes(text.extracting(droppingFirst: schemeCount &+ 1))
        return try build(scheme, rest, hasScheme: true, isRelative: false, options)
    }

    /// The scheme `text` starts with, of any kind, if it has one that a slash follows: for the message after
    /// ``HTTPURLError/unsupportedScheme``.
    @_lifetime(copy text)
    static func scheme(of text: RawSpan) -> RawSpan? {
        let count = schemeByteCount(text, needsSlash: true)
        return count > 0 ? text.extracting(first: count) : nil
    }

    /// Resolves `reference`, a redirect's `Location` for instance, against this URL (RFC 3986 §5.2), as curl does.
    ///
    /// Where that isn't the RFC: a reference with a scheme needs slashes after it (`http:g` is refused); an empty one
    /// gives this URL without its fragment. A relative reference is percent-encoded where it needs it whatever the
    /// options, spaces after its first `?` as `+`. The fragment is the reference's or none: this URL's isn't inherited
    /// (RFC 9110 §10.2.2 would).
    ///
    /// - Throws: ``HTTPURLError``.
    func resolving(_ reference: RawSpan, options: Options = []) throws(HTTPURLError) -> HTTPURL {
        guard reference.byteCount <= Self.maximumByteCount, bytes.byteCount <= Self.maximumByteCount else { throw .tooLong }
        if Self.schemeByteCount(reference, needsSlash: false) > 0 {
            return try HTTPURL(parsing: reference, defaultScheme: nil, options: options)
        }
        if reference.byteCount >= 2, reference.byte(at: 0) == 0x2F, reference.byte(at: 1) == 0x2F {
            let rest = try Self.afterSlashes(reference)
            return try Self.build(scheme, rest, hasScheme: true, isRelative: true, options.subtracting(.pathAsIs))
        }
        return resolvingPath(reference, options)
    }

    /// The same with internationalized names, as ``init(parsing:defaultScheme:options:asciiHost:)`` has them.
    func resolving(_ reference: RawSpan, options: Options = [], asciiHost: (RawSpan) -> [UInt8]?) throws(HTTPURLError) -> HTTPURL {
        do throws(HTTPURLError) {
            return try resolving(reference, options: options)
        } catch {
            guard error == .internationalizedHost else { throw error }
            // (Bound first: without optimization, Swift 6.4 releases the unfinished result of a throwing call whose span is taken in the same expression.)
            let reference = try Self.converting(reference, needsSlash: false, asciiHost)
            return try resolving(reference.span.bytes, options: options)
        }
    }
}

extension HTTPURL {
    /// The bytes that end an authority: `/`, `?`, `#`.
    @inline(__always)
    static func endsAuthority(_ lanes: ByteLanes) -> ByteMatches {
        lanes.matching(0x2F) | lanes.matching(0x3F) | lanes.matching(0x23)
    }

    /// What a host can hold (as curl): letters, digits, `-`, `.`, `_`, `~`.
    @inline(__always)
    static var hostCharacters: ASCIISet { ASCIISet(columns: 0xA8_F8_F8_F8_F8_F8_F8_F8_F8_F8_F0_50_50_54_D4_70) }

    /// The length of the scheme `text` starts with, or 0: a letter and up to 39 letters, digits, `+`, `-`, `.`, then `:`,
    /// and then a slash if `needsSlash` (otherwise `host:80` would have one).
    static func schemeByteCount(_ text: RawSpan, needsSlash: Bool) -> Int {
        let count = text.byteCount
        guard count > 0, text.byte(at: 0).isASCIILetter else { return 0 }
        var end = 1
        while end < count, end < 40, case let byte = text.byte(at: end),
              byte.isASCIILetter || byte.isASCIIDigit || byte == 0x2B || byte == 0x2D || byte == 0x2E {
            end &+= 1
        }
        guard end < count, text.byte(at: end) == 0x3A, !needsSlash || end &+ 1 < count && text.byte(at: end &+ 1) == 0x2F else { return 0 }
        return end
    }

    /// `text` after the one to three slashes it starts with.
    @_lifetime(copy text)
    static func afterSlashes(_ text: RawSpan) throws(HTTPURLError) -> RawSpan {
        var slashes = 0
        while slashes < text.byteCount, slashes < 4, text.byte(at: slashes) == 0x2F {
            slashes &+= 1
        }
        guard 1...3 ~= slashes else { throw .invalidSlashes }
        return text.extracting(droppingFirst: slashes)
    }

    /// `text`, which was refused for its host alone, with what `asciiHost` makes of that in the host's place. (Apart from how others are read: they pay
    /// nothing for it.)
    static func converting(_ text: RawSpan, needsSlash: Bool, _ asciiHost: (RawSpan) -> [UInt8]?) throws(HTTPURLError) -> [UInt8] {
        // The authority, as `normalizing` and `build` find it, and the host in it, as `writeAuthority` does.
        let schemeCount = schemeByteCount(text, needsSlash: needsSlash)
        var rest = schemeCount > 0 ? text.extracting(droppingFirst: schemeCount &+ 1) : text
        if rest.byteCount > 0, rest.byte(at: 0) == 0x2F { rest = try afterSlashes(rest) }
        let authority = rest.extracting(first: rest.firstByteOffset(where: endsAuthority) ?? rest.byteCount)
        let userInfoCount = authority.firstByteOffset(where: { $0.matching(0x40) }).map { $0 &+ 1 } ?? 0
        let hostAndPort = authority.extracting(droppingFirst: userInfoCount), start = text.byteCount &- rest.byteCount &+ userInfoCount
        let host = hostAndPort.extracting(first: hostAndPort.firstByteOffset(where: { $0.matching(0x3A) }) ?? hostAndPort.byteCount)
        let name = [UInt8](alignedByteCapacity: host.byteCount) { writer in
            fitting { () throws(BytesError) in try HTTPPercentEncoding.decodeLeniently(host, to: &writer) }
        }
        guard let ascii = asciiHost(name.span.bytes) else { throw .internationalizedHost }
        // (Nothing that would end the host, or be decoded again.)
        guard !ascii.isEmpty else { throw .invalidHost }
        try checkName(ascii.span.bytes)
        return [UInt8](copying: text.extracting(first: start)) + ascii + [UInt8](copying: text.extracting(droppingFirst: start &+ host.byteCount))
    }

    /// Whether `text` has a control character, DEL, or (unless the options allow it) a space.
    static func hasForbiddenByte(_ text: RawSpan, _ options: Options) -> Bool {
        options.contains(.allowsSpaces)
            ? text.containsByte(where: { $0.asciiControl })
            : text.containsByte(where: { $0.matching(in: 0x00...0x20) | $0.matching(0x7F) })
    }

    /// A URL from what follows the slashes: the authority, path, query, and fragment.
    static func build(
        _ scheme: Scheme, _ text: RawSpan, hasScheme: Bool, isRelative: Bool, _ options: Options
    ) throws(HTTPURLError) -> HTTPURL {
        let authorityEnd = text.firstByteOffset(where: endsAuthority) ?? text.byteCount
        guard authorityEnd > 0 else { throw .emptyHost }
        let tail = Tail(text.extracting(droppingFirst: authorityEnd), encodes: isRelative || options.contains(.percentEncodes),
                        isRelative: isRelative)
        var layout = Layout()
        layout.scheme = scheme
        // `https://`, and what normalizing a host can add: at most 45 bytes (an IPv6 address) and a zone's `%25`.
        let capacity = 8 &+ authorityEnd &+ 48 &+ tail.maximumByteCount
        var storage = try [UInt8](alignedByteCapacity: capacity) { writer throws(HTTPURLError) in
            try writeAuthority(text.extracting(first: authorityEnd), hasScheme: hasScheme, options, &layout, to: &writer)
            try tail.check(options)
            fitting { () throws(BytesError) in
                if tail.path.byteCount == 0 { try writer.write(0x2F as UInt8) }
                try tail.write(options, &layout, to: &writer)
            }
        }
        finish(&storage, &layout, keepsDots: options.contains(.pathAsIs))
        return HTTPURL(storage: storage, layout: layout)
    }

    /// This URL with `reference`, a path, query, or fragment, in place of what it replaces.
    func resolvingPath(_ reference: RawSpan, _ options: Options) -> HTTPURL {
        let tail = Tail(reference, encodes: true, isRelative: true)
        // What stays of this URL: its path to `kept` (all of it, none, or through its last `/`), and its query.
        let start = Int(layout.pathStart)
        var kept = Int(layout.pathEnd), keptQueryEnd = tail.query == nil ? Int(layout.queryEnd) : kept
        if tail.path.byteCount > 0 {
            if tail.path.byte(at: 0) == 0x2F {
                kept = start
            } else {
                while bytes.byte(at: kept &- 1) != 0x2F {
                    kept &-= 1
                }
            }
            keptQueryEnd = kept
        }
        let keptPath = bytes.extracting(start..<kept), keptQuery = bytes.extracting(kept..<keptQueryEnd)

        // An empty reference leaves what's kept as it is. Any other gives a URL parsed anew: encoded if the options say
        // so, its dot segments removed.
        let encodes = options.contains(.percentEncodes) && reference.byteCount > 0
        var layout = layout
        var capacity = start &+ tail.maximumByteCount &+ keptPath.byteCount &+ keptQuery.byteCount
        if encodes { capacity = start &+ tail.maximumByteCount &+ 3 &* (keptPath.byteCount &+ keptQuery.byteCount) }
        var storage = [UInt8](alignedByteCapacity: capacity) { writer in
            Self.fitting { () throws(BytesError) in
                try writer.write(bytes.extracting(first: start))
                try Self.write(keptPath, encoding: encodes, spacesAsPlus: false, to: &writer)
                guard keptQuery.byteCount > 0 else { return try tail.write(options, &layout, to: &writer) }
                layout.pathEnd = UInt32(writer.byteCount)
                if keptQuery.byteCount > 1 || !options.contains(.dropsEmptyParts) {
                    try Self.write(keptQuery, encoding: encodes, spacesAsPlus: true, to: &writer)
                }
                layout.queryEnd = UInt32(writer.byteCount)
                try tail.writeFragment(options, to: &writer)
            }
        }
        Self.finish(&storage, &layout, keepsDots: reference.byteCount == 0)
        return HTTPURL(storage: storage, layout: layout)
    }

    /// Runs `body`, whose writes fit: the capacities above are upper bounds.
    @inline(__always)
    static func fitting(_ body: () throws(BytesError) -> Void) {
        do throws(BytesError) { try body() } catch { preconditionFailure("A URL longer than its upper bound") }
    }

    static func write(
        _ bytes: RawSpan, encoding: Bool, spacesAsPlus: Bool, to writer: inout AlignedBytesWriter
    ) throws(BytesError) {
        guard encoding else { return try writer.write(bytes) }
        try HTTPPercentEncoding.normalize(bytes, spacesAsPlus: spacesAsPlus, to: &writer)
    }

    /// A path, query, and fragment, as they came.
    struct Tail: ~Escapable {
        let path: RawSpan
        let query: RawSpan?
        let fragment: RawSpan?
        /// Whether they're percent-encoded or must already be.
        let encodes: Bool
        /// Where in the fragment spaces turn into `+`: curl encodes a relative reference in one pass, as a query from its
        /// first `?`, wherever that is.
        let fragmentPlusStart: Int
        /// The most bytes `write` writes, a `/` for an empty path included.
        let maximumByteCount: Int

        @_lifetime(copy text)
        init(_ text: RawSpan, encodes: Bool, isRelative: Bool) {
            let end = text.firstByteOffset(where: { $0.matching(0x23) }) ?? text.byteCount
            let target = text.extracting(first: end)
            let mark = target.firstByteOffset(where: { $0.matching(0x3F) })
            path = target.extracting(first: mark ?? end)
            query = if let mark { target.extracting(droppingFirst: mark &+ 1) } else { nil }
            self.encodes = encodes
            maximumByteCount = 1 &+ (encodes ? HTTPPercentEncoding.normalizedByteCount(text) : text.byteCount)
            guard end < text.byteCount else {
                fragment = nil
                fragmentPlusStart = 0
                return
            }
            let fragment = text.extracting(droppingFirst: end &+ 1)
            self.fragment = fragment
            fragmentPlusStart = if !isRelative {
                fragment.byteCount
            } else if mark != nil {
                0
            } else {
                fragment.firstByteOffset(where: { $0.matching(0x3F) }) ?? fragment.byteCount
            }
        }

        /// Refuses bytes no part can have, unless they'll be encoded. The last part first, as curl.
        func check(_ options: Options) throws(HTTPURLError) {
            guard !encodes else { return }
            if let fragment, hasForbiddenByte(fragment, options) { throw .invalidFragment }
            if let query, hasForbiddenByte(query, options) { throw .invalidQuery }
            if hasForbiddenByte(path, options) { throw .invalidPath }
        }

        func write(_ options: Options, _ layout: inout Layout, to writer: inout AlignedBytesWriter) throws(BytesError) {
            try HTTPURL.write(path, encoding: encodes, spacesAsPlus: false, to: &writer)
            layout.pathEnd = UInt32(writer.byteCount)
            if let query, query.byteCount > 0 || !options.contains(.dropsEmptyParts) {
                try writer.write(0x3F as UInt8)
                try HTTPURL.write(query, encoding: encodes, spacesAsPlus: true, to: &writer)
            }
            layout.queryEnd = UInt32(writer.byteCount)
            try writeFragment(options, to: &writer)
        }

        func writeFragment(_ options: Options, to writer: inout AlignedBytesWriter) throws(BytesError) {
            guard let fragment, fragment.byteCount > 0 || !options.contains(.dropsEmptyParts) else { return }
            try writer.write(0x23 as UInt8)
            try HTTPURL.write(fragment.extracting(first: fragmentPlusStart), encoding: encodes, spacesAsPlus: false, to: &writer)
            try HTTPURL.write(
                fragment.extracting(droppingFirst: fragmentPlusStart), encoding: encodes, spacesAsPlus: true, to: &writer
            )
        }
    }

    // MARK: The authority

    /// Writes `scheme://` and the normalized authority, and lays out both.
    static func writeAuthority(
        _ authority: RawSpan, hasScheme: Bool, _ options: Options, _ layout: inout Layout, to writer: inout AlignedBytesWriter
    ) throws(HTTPURLError) {
        let scheme = layout.scheme
        fitting { () throws(BytesError) in
            try writer.write(scheme.name)
            try writer.write("://")
        }
        layout.userEnd = UInt32(writer.byteCount)
        var hostAndPort = authority
        // The first `@`: another is then in the host, and refused.
        if let at = authority.firstByteOffset(where: { $0.matching(0x40) }) {
            let userInfo = authority.extracting(first: at)
            let colon = userInfo.firstByteOffset(where: { $0.matching(0x3A) })
            guard !hasForbiddenByte(userInfo.extracting(first: colon ?? at), options) else { throw .invalidUser }
            if let colon, hasForbiddenByte(userInfo.extracting(droppingFirst: colon), options) { throw .invalidPassword }
            layout.hasPassword = colon != nil
            layout.userEnd = UInt32(writer.byteCount &+ (colon ?? at))
            fitting { () throws(BytesError) in try writer.write(authority.extracting(first: at &+ 1)) }
            hostAndPort = authority.extracting(droppingFirst: at &+ 1)
        }
        layout.authorityHostStart = UInt32(writer.byteCount)
        guard hostAndPort.byteCount > 0 else { throw .emptyHost }

        // The host ends at the bracket, or the first colon.
        let isLiteral = hostAndPort.byte(at: 0) == 0x5B
        var hostEnd = hostAndPort.byteCount
        if isLiteral {
            guard let bracket = hostAndPort.firstByteOffset(where: { $0.matching(0x5D) }) else { throw .invalidIPv6 }
            hostEnd = bracket &+ 1
        } else if let colon = hostAndPort.firstByteOffset(where: { $0.matching(0x3A) }) {
            hostEnd = colon
            guard colon > 0 else { throw .emptyHost }
        }
        let port = try parsePort(hostAndPort.extracting(droppingFirst: hostEnd), hasScheme: hasScheme)
        let host = hostAndPort.extracting(first: hostEnd)
        if isLiteral {
            try writeIPv6(host, &layout, to: &writer)
        } else {
            try writeName(host, &layout, to: &writer)
        }
        layout.authorityHostEnd = UInt32(writer.byteCount)
        if let port {
            layout.port = port
            fitting { () throws(BytesError) in
                try writer.write(0x3A as UInt8)
                try writer.write(asciiDecimal: Int(port))
            }
        } else {
            layout.port = scheme.defaultPort
        }
        layout.pathStart = UInt32(writer.byteCount)
    }

    /// The port in `text`, what follows a host: `nil` for nothing, or for a colon alone if there's a scheme (without one,
    /// `foo:` looks too much like a scheme itself).
    static func parsePort(_ text: RawSpan, hasScheme: Bool) throws(HTTPURLError) -> UInt16? {
        let count = text.byteCount
        guard count > 0 else { return nil }
        guard text.byte(at: 0) == 0x3A else { throw .invalidPort }
        guard count > 1 else {
            guard hasScheme else { throw .invalidPort }
            return nil
        }
        guard let (number, end) = FieldGrammar.saturatingNumber(text, from: 1) else {
            throw text.byte(at: 1) == 0x5C ? .backslash : .invalidPort
        }
        guard let port = UInt16(exactly: number) else { throw .invalidPort }
        guard end == count else { throw text.byte(at: end) == 0x5C ? .backslash : .invalidPort }
        return port
    }

    /// Writes a name, decoded, or an IPv4 address in any form as four octets.
    static func writeName(_ text: RawSpan, _ layout: inout Layout, to writer: inout AlignedBytesWriter) throws(HTTPURLError) {
        let position = writer.position, start = writer.byteCount
        layout.hostStart = UInt32(start)
        fitting { () throws(BytesError) in try HTTPPercentEncoding.decodeLeniently(text, to: &writer) }
        if let address = HTTPHost.looseIPv4Address(writer.writtenBytes.extracting(droppingFirst: start)) {
            layout.hostKind = .ipv4
            writer.rewind(to: position)
            fitting { () throws(BytesError) in try writer.write(IPAddress(ipv4: address)) }
        } else {
            try checkName(writer.writtenBytes.extracting(droppingFirst: start))
        }
        layout.hostEnd = UInt32(writer.byteCount)
    }

    /// Checks a decoded name's characters, and that it isn't a dot and doesn't end with two.
    static func checkName(_ name: RawSpan) throws(HTTPURLError) {
        let count = name.byteCount
        if name.byte(at: count &- 1) == 0x2E, count == 1 || name.byte(at: count &- 2) == 0x2E { throw .invalidHost }
        guard name.containsByte(where: { $0.notMatching(hostCharacters) }) else { return }
        for offset in 0..<count where name.byte(at: offset) < 0x80 && !hostCharacters.contains(name.byte(at: offset)) {
            throw .invalidHost
        }
        throw .internationalizedHost
    }

    /// Writes `text`, `[address]` or `[address%zone]` (or `%25zone`), with the address in its canonical form.
    static func writeIPv6(_ text: RawSpan, _ layout: inout Layout, to writer: inout AlignedBytesWriter) throws(HTTPURLError) {
        // An address is at most 45 characters and a zone 15: what doesn't fit isn't one.
        var decoded = InlineArray<64, UInt8>(repeating: 0)
        var span = decoded.mutableSpan
        var decoder = AlignedBytesWriter(&span)
        do throws(BytesError) { try HTTPPercentEncoding.decodeLeniently(text, to: &decoder) } catch { throw .invalidIPv6 }
        let literal = decoder.writtenBytes
        guard !literal.containsByte(where: { $0.matching(in: 0x00...0x1F) }) else { throw .invalidHost }
        let inside = literal.extracting(1..<literal.byteCount &- 1)
        let insideCount = inside.byteCount // Read here: `??` and `||` take closures, which can't capture the view.
        let percent = inside.firstByteOffset(where: { $0.matching(0x25) })
        guard let address = IPAddress(ipv6: inside.extracting(first: percent ?? insideCount)) else { throw .invalidIPv6 }
        // Empty without a zone; a `%` needs one.
        let zone = inside.extracting(droppingFirst: percent.map { $0 &+ 1 } ?? insideCount)
        let zoneCount = zone.byteCount
        guard percent == nil || 1...15 ~= zoneCount,
              !zone.containsByte(where: { $0.notMatching(hostCharacters) }) else { throw .invalidIPv6 }
        layout.hostKind = .ipv6
        layout.hostStart = UInt32(writer.byteCount &+ 1)
        // Not `fitting`: a closure can't capture a view of a local buffer.
        do throws(BytesError) {
            try writer.write(0x5B as UInt8)
            try writer.write(address)
            layout.hostEnd = UInt32(writer.byteCount)
            if zoneCount > 0 {
                try writer.write("%25")
                layout.zoneStart = UInt32(writer.byteCount)
                try writer.write(zone)
            }
            try writer.write(0x5D as UInt8)
        } catch {
            preconditionFailure("A URL longer than its upper bound")
        }
    }

    // MARK: Dot segments

    /// Removes the path's dot segments and notes whether it needs encoding when it's sent.
    static func finish(_ storage: inout [UInt8], _ layout: inout Layout, keepsDots: Bool) {
        let start = Int(layout.pathStart), end = Int(layout.pathEnd)
        if !keepsDots, storage.span.bytes.extracting(start..<end).containsByte(where: { $0.matching(0x2E) | $0.matching(0x25) }) {
            var bytes = storage.mutableSpan
            let newEnd = removeDotSegments(&bytes, start, end)
            if newEnd < end {
                // What follows the path moves up to it.
                let removed = end &- newEnd
                for offset in end..<bytes.count {
                    bytes[offset &- removed] = bytes[offset]
                }
                storage.removeLast(removed)
                layout.pathEnd = UInt32(newEnd)
                layout.queryEnd &-= UInt32(removed)
            }
        }
        layout.pathIsNormalized = HTTPPercentEncoding.isNormalized(storage.span.bytes.extracting(start..<Int(layout.pathEnd)))
    }

    /// RFC 3986 §5.2.4 in place, for the path from `start` (a `/`) to `end`; `%2e` is a dot. Returns the new end.
    static func removeDotSegments(_ bytes: inout MutableSpan<UInt8>, _ start: Int, _ end: Int) -> Int {
        var read = start, write = start
        while read < end {
            // A segment with the `/` before it.
            var segmentEnd = read &+ 1
            while segmentEnd < end, bytes[segmentEnd] != 0x2F {
                segmentEnd &+= 1
            }
            let dots = dotCount(bytes, read &+ 1, segmentEnd)
            if dots == 0 {
                if write == read {
                    write = segmentEnd
                } else {
                    for offset in read..<segmentEnd {
                        bytes[write] = bytes[offset]
                        write &+= 1
                    }
                }
            } else {
                if dots == 2, write > start {
                    repeat { write &-= 1 } while bytes[write] != 0x2F
                }
                if segmentEnd == end {
                    bytes[write] = 0x2F
                    write &+= 1
                }
            }
            read = segmentEnd
        }
        return write
    }

    /// 1 or 2 if the segment is that many dots, each `.`, `%2e`, or `%2E`; else 0.
    static func dotCount(_ bytes: borrowing MutableSpan<UInt8>, _ start: Int, _ end: Int) -> Int {
        var position = start, dots = 0
        while position < end {
            if bytes[position] == 0x2E {
                position &+= 1
            } else if end &- position >= 3, bytes[position] == 0x25, bytes[position &+ 1] == 0x32, bytes[position &+ 2] | 0x20 == 0x65 {
                position &+= 3
            } else {
                return 0
            }
            dots &+= 1
            guard dots <= 2 else { return 0 }
        }
        return dots
    }
}
