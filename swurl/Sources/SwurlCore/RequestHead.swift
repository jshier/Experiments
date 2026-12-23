internal import Bytes
internal import BytesBase64
public import HTTPBytes

/// Which of the user's secrets and settings a hop gets: a redirect elsewhere doesn't take them along.
public struct HopTrust: Sendable {
    /// The hop goes to the origin the user named: a custom `Host` applies.
    public var isFirstOrigin = true
    /// Credentials, `Cookie`, and `-b`'s string may be sent.
    public var sendsSecrets = true
}

/// `Basic` and the credentials (RFC 7617).
func basicAuthorization(user: RawSpan, password: RawSpan) -> [UInt8] {
    var pair = [UInt8](copying: user)
    pair.append(UInt8(ascii: ":"))
    pair.append(copying: password)
    var value = [UInt8](copying: ("Basic " as StaticString).bytes)
    // Can't throw: exactly the room the characters need.
    try! value.append(alignedByteCapacity: Base64.encodedByteCount(of: pair.count)) { writer throws(BytesError) in
        try Base64.encode(pair.span.bytes, into: &writer)
    }
    return value
}

/// The credentials in a URL, decoded, as an `Authorization` value; `nil` if it has none.
func authorization(in url: borrowing HTTPURL) -> [UInt8]? {
    guard let user = url.user, user.byteCount > 0 || url.password != nil else { return nil }
    let name = RequestHeadWriter.percentDecoded(user)
    guard let password = url.password else { return basicAuthorization(user: name.span.bytes, password: RawSpan()) }
    return basicAuthorization(user: name.span.bytes, password: RequestHeadWriter.percentDecoded(password).span.bytes)
}

/// What a request head says about the body that follows it.
public struct RequestFraming: Sendable {
    /// The body is sent in chunks.
    public var isChunked = false
    /// The head has `Expect: 100-continue`.
    public var expectsContinue = false
}

/// Writes a request's head as curl does: the same fields in the same order, the user's own lines as they were given.
///
/// Bytes are appended as they are, not through `HTTP1HeadWriter`: that writer refuses what isn't a token or a field value,
/// and what the user typed (`-X`, `-H`) is sent as typed, by curl's rules.
public struct RequestHeadWriter {
    /// curl's limit for sending `Expect: 100-continue`: bodies over 1 MiB, or of unknown size.
    static let expectThreshold = 1 << 20

    public let options: RequestOptions
    public var kind: RequestKind
    public var body: RequestBody
    public var trust = HopTrust()
    public var proxy: ProxyOptions?
    /// The value of `Cookie`, or empty: the jar's and `-b`'s.
    public var cookies: [UInt8] = []
    public var referer: [UInt8] = []
    /// The value after `Authorization: ` for this hop, or empty.
    public var authorization: [UInt8] = []
    /// The head is HTTP/2's or HTTP/3's: its fields are read from what's written here, without those of a connection or of HTTP/1's framing.
    public var streamVersion: HTTPVersion?
    /// A 417 answered the first try.
    public var omitsExpect = false

    public init(options: RequestOptions, kind: RequestKind, body: RequestBody) {
        self.options = options
        self.kind = kind
        self.body = body
    }

    /// `-X`, or what the request is.
    static func method(_ options: RequestOptions, _ kind: RequestKind) -> StaticString {
        switch kind {
        case .get: "GET"
        case .head: "HEAD"
        case .post: "POST"
        case .put: "PUT"
        }
    }

    public func write(_ url: borrowing HTTPURL, to head: inout [UInt8]) -> RequestFraming {
        head.removeAll(keepingCapacity: true)
        // Enough for almost every request: one allocation.
        head.reserveCapacity(512 &+ url.bytes.byteCount &* 2)
        var framing = RequestFraming()
        let isStreamed = streamVersion != nil
        let isHTTP1_1 = options.version != .http1_0 && !isStreamed

        // The request line.
        if let method = options.customMethod { head.append(contentsOf: method) } else { append(Self.method(options, kind), to: &head) }
        append(" ", to: &head)
        if let target = options.target {
            head.append(contentsOf: target)
        } else {
            if isProxied(url) {
                append(url.scheme.name, to: &head)
                append("://", to: &head)
                appendHost(url, to: &head)
            }
            appendTarget(url, to: &head)
        }
        append(streamVersion == .http3 ? " HTTP/3\r\n" : isStreamed ? " HTTP/2\r\n" : isHTTP1_1 ? " HTTP/1.1\r\n" : " HTTP/1.0\r\n", to: &head)

        // Host. A custom one is for the origin it was given for.
        if trust.isFirstOrigin, let custom = options.header("Host") {
            if custom.kind != .removal { appendLine(custom, to: &head) }
        } else {
            append("Host: ", to: &head)
            appendHost(url, to: &head)
            append("\r\n", to: &head)
        }
        if let proxy, isProxied(url), !proxy.authorization.isEmpty { appendField("Proxy-Authorization: ", proxy.authorization, to: &head) }
        if !authorization.isEmpty { appendField("Authorization: ", authorization, to: &head) }
        if !options.range.isEmpty || options.resumeOffset > 0 { appendRange(to: &head) }
        if !options.userAgent.isEmpty, options.header("User-Agent") == nil { appendField("User-Agent: ", options.userAgent, to: &head) }
        if options.header("Accept") == nil { append("Accept: */*\r\n", to: &head) }
        if options.acceptsCompression, options.header("Accept-Encoding") == nil {
            append("Accept-Encoding: deflate, gzip, br, zstd\r\n", to: &head)
        }
        if !referer.isEmpty, options.header("Referer") == nil { appendField("Referer: ", referer, to: &head) }
        if isProxied(url), options.header("Proxy-Connection") == nil { append("Proxy-Connection: Keep-Alive\r\n", to: &head) }

        let hasBody = kind == .post || kind == .put
        if isStreamed {
            // Frames, whatever the size.
        } else if let coding = options.header("Transfer-Encoding") {
            if coding.kind == .field, hasBody {
                let value = coding.line.span.bytes.extracting(droppingFirst: coding.nameByteCount &+ 1)
                HTTPList.forEachElement(of: value) { if HTTPToken.equalsIgnoringCase($0, "chunked") { framing.isChunked = true } }
            }
        } else if hasBody, body.byteCount == nil {
            framing.isChunked = true
            append("Transfer-Encoding: chunked\r\n", to: &head)
        }
        if !cookies.isEmpty { appendField("Cookie: ", cookies, to: &head) }
        if !options.condition.isEmpty {
            head.append(contentsOf: options.condition)
            append("\r\n", to: &head)
        }
        for header in options.headers where header.kind != .removal {
            let name = header.line.span.bytes.extracting(first: header.nameByteCount)
            // Sent above, or below.
            if HTTPToken.equalsIgnoringCase(name, "host") || HTTPToken.equalsIgnoringCase(name, "connection") { continue }
            if isStreamed, HTTPToken.equalsIgnoringCase(name, "transfer-encoding") { continue }
            if !trust.sendsSecrets, HTTPToken.equalsIgnoringCase(name, "authorization") || HTTPToken.equalsIgnoringCase(name, "cookie") { continue }
            // A form's own field, with its boundary, takes this one's place.
            if kind == .post, case .multipart = body, HTTPToken.equalsIgnoringCase(name, "content-type") { continue }
            appendLine(header, to: &head)
        }
        if hasBody { appendBodyFields(&framing, isHTTP1_1: isHTTP1_1, to: &head) }
        for header in options.headers where header.kind != .removal {
            if HTTPToken.equalsIgnoringCase(header.line.span.bytes.extracting(first: header.nameByteCount), "connection") { appendLine(header, to: &head) }
        }
        append("\r\n", to: &head)
        return framing
    }

    // MARK: Parts

    /// Whether the proxy itself is asked for the URL; to https servers it's a tunnel, and they're asked as if it weren't there.
    private func isProxied(_ url: borrowing HTTPURL) -> Bool { proxy != nil && url.scheme == .http }

    private func appendBodyFields(_ framing: inout RequestFraming, isHTTP1_1: Bool, to head: inout [UInt8]) {
        if let count = body.byteCount, !framing.isChunked, options.header("Content-Length") == nil {
            append("Content-Length: ", to: &head)
            Self.appendDecimal(count, to: &head)
            append("\r\n", to: &head)
        }
        if kind == .post {
            if case let .multipart(form) = body {
                appendField("Content-Type: ", form.contentType, to: &head)
            } else if options.contentType.utf8CodeUnitCount > 0, options.header("Content-Type") == nil {
                append("Content-Type: ", to: &head)
                append(options.contentType, to: &head)
                append("\r\n", to: &head)
            }
        }
        if let custom = options.header("Expect") {
            guard custom.kind == .field else { return }
            HTTPList.forEachElement(of: custom.line.span.bytes.extracting(droppingFirst: custom.nameByteCount &+ 1)) {
                if HTTPToken.equalsIgnoringCase($0, "100-continue") { framing.expectsContinue = true }
            }
        } else if !omitsExpect, isHTTP1_1, (body.byteCount ?? .max) > Self.expectThreshold {
            append("Expect: 100-continue\r\n", to: &head)
            framing.expectsContinue = true
        }
    }

    private func appendRange(to head: inout [UInt8]) {
        switch kind {
        case .get, .head:
            guard options.header("Range") == nil else { return }
            append("Range: bytes=", to: &head)
            if options.resumeOffset > 0 {
                Self.appendDecimal(options.resumeOffset, to: &head)
                append("-", to: &head)
            } else {
                head.append(contentsOf: options.range)
            }
        case .post, .put:
            guard options.header("Content-Range") == nil, let count = body.byteCount else { return }
            append("Content-Range: bytes ", to: &head)
            head.append(contentsOf: options.range)
            append("/", to: &head)
            Self.appendDecimal(count, to: &head)
        }
        append("\r\n", to: &head)
    }

    static func percentDecoded(_ bytes: RawSpan) -> [UInt8] {
        // Never longer than what it decodes.
        (try? [UInt8](alignedByteCapacity: bytes.byteCount, writing: { writer throws(BytesError) in
            try HTTPPercentEncoding.decodeLeniently(bytes, to: &writer)
        })) ?? []
    }

    private func appendTarget(_ url: borrowing HTTPURL, to head: inout [UInt8]) {
        if let target = url.requestTarget { return head.append(copying: target) }
        // Can't throw: exactly the room it needs.
        try! head.append(alignedByteCapacity: url.requestTargetByteCount) { writer throws(BytesError) in try url.writeRequestTarget(to: &writer) }
    }

    private func appendHost(_ url: borrowing HTTPURL, to head: inout [UInt8]) {
        // Can't throw: exactly the room it needs.
        try! head.append(alignedByteCapacity: url.hostByteCount) { writer throws(BytesError) in try url.writeHost(to: &writer) }
    }

    /// A user's header: as given, or `Name:` for one that's empty on purpose.
    private func appendLine(_ header: CustomHeader, to head: inout [UInt8]) {
        if header.kind == .empty {
            head.append(copying: header.line.span.bytes.extracting(first: header.nameByteCount))
            append(":\r\n", to: &head)
        } else {
            head.append(contentsOf: header.line)
            append("\r\n", to: &head)
        }
    }

    private func appendField(_ name: StaticString, _ value: [UInt8], to head: inout [UInt8]) {
        append(name, to: &head)
        head.append(contentsOf: value)
        append("\r\n", to: &head)
    }

    @inline(__always)
    private func append(_ text: StaticString, to head: inout [UInt8]) { head.append(copying: text.bytes) }

    static func appendDecimal(_ value: Int, to bytes: inout [UInt8]) {
        var digits = InlineArray<20, UInt8>(repeating: 0), start = 20, rest = UInt(value)
        repeat {
            start &-= 1
            digits[start] = UInt8(truncatingIfNeeded: rest % 10) &+ 0x30
            rest /= 10
        } while rest > 0
        for index in start..<20 { bytes.append(digits[index]) }
    }
}

/// `Basic` and the credentials (RFC 7617), for `-u` and proxies.
public func basicAuthorization(user: [UInt8], password: [UInt8]) -> [UInt8] {
    basicAuthorization(user: user.span.bytes, password: password.span.bytes)
}

public extension HTTPURL {
    /// The credentials in the URL as the value of `Authorization` (or `Proxy-Authorization`), `nil` without any.
    var basicAuthorization: [UInt8]? { authorization(in: self) }
}

public extension RequestOptions {
    /// Whether the user gave a header of this name (in lowercase), to send or to leave out.
    func hasHeader(named name: StaticString) -> Bool { header(name) != nil }
}

public extension RequestOptions {
    /// The value the user gave a header of this name (in lowercase), or `nil`.
    func value(ofHeader name: StaticString) -> [UInt8]? {
        guard let custom = header(name), custom.kind == .field else { return nil }
        return [UInt8](copying: HTTPToken.trimmed(custom.line.span.bytes.extracting(droppingFirst: custom.nameByteCount &+ 1)))
    }
}
