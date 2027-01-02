internal import Bytes
internal import BytesBase64
internal import BytesCrypto
public import HTTPBytes

/// Which of the user's secrets and settings a hop gets: a redirect elsewhere doesn't take them along.
public struct HopTrust: Sendable {
    /// The hop goes to the origin the user named: a custom `Host` applies.
    public var isFirstOrigin = true
    /// Credentials, `Cookie`, and `-b`'s string may be sent.
    public var sendsSecrets = true
}

extension Credentials {
    /// Appends `Basic` and the credentials (RFC 7617) to `value`, which is empty.
    func appendBasicAuthorization(to value: inout [UInt8]) {
        var pair: [UInt8] = []
        pair.reserveCapacity(user.count &+ 1 &+ password.byteCount)
        defer { secureZero(&pair) }
        pair += user
        pair.append(UInt8(ascii: ":"))
        password.withBytes { pair.append(copying: $0) }
        let byteCount = Base64.encodedByteCount(of: pair.count)
        value.reserveCapacity(6 &+ byteCount)
        value.append(ascii: "Basic ")
        // Can't throw: exactly the room the characters need.
        try! value.append(alignedByteCapacity: byteCount) { writer throws(BytesError) in try Base64.encode(pair.span.bytes, into: &writer) }
    }
}

/// What a request head says about the body that follows it.
public struct RequestFraming: Sendable {
    /// The body is sent in chunks.
    public var isChunked = false
    /// The head has `Expect: 100-continue`.
    public var expectsContinue = false
    /// ``RequestHeadWriter/hasCredentials``.
    var hasCredentials = false
}

/// Writes a request's head as curl does: the same fields in the same order, the user's own lines as they were given.
///
/// Bytes are appended as they are, not through `HTTP1HeadWriter`: that writer refuses what isn't a token or a field value,
/// and what the user typed (`-X`, `-H`) is sent as typed, by curl's rules.
public struct RequestHeadWriter {
    /// curl's limit for sending `Expect: 100-continue`: bodies over 1 MiB, or of unknown size.
    static let expectThreshold = 1 << 20

    @Shared public internal(set) var options: RequestOptions
    public var kind: RequestKind
    public var body: RequestBody
    /// Whose bytes a body from a ``BodySource`` has, for all of the transfer's requests.
    var supplied: SuppliedBody?
    public var trust = HopTrust()
    public var proxy: ProxyOptions? {
        didSet {
            proxyTunnels = proxy?.tunnels ?? true
            proxyHeadersHaveCredentials = proxy?.headersHaveCredentials ?? false
        }
    }

    /// What every request asks of ``proxy``, kept beside it: a look into an optional of its size copies all of it, also when there's none.
    private var proxyTunnels = true, proxyHeadersHaveCredentials = false
    /// The value of `Cookie`, or empty: the jar's and `-b`'s.
    public var cookies: [UInt8] = []
    /// `Alt-Used`: the alternative service that's asked, `host:port`, or empty.
    var alternative: [UInt8] = []
    public var referer: [UInt8] = []
    /// Who's asking, if anyone needs to know.
    var authentication: Authentication?
    /// The WebSocket that's asked for.
    var webSocket: WebSocketExchange?
    /// Whether what's written has credentials in it, ours or in a field of the user's, so that it's cleared once it's sent, and what it was sent from too. (Cookies
    /// aren't looked at: they stay in the jar, and in HTTP/2's and HTTP/3's tables.)
    var hasCredentials: Bool {
        authentication != nil || signature != nil || options.headersHaveCredentials || proxyHeadersHaveCredentials
    }

    /// `--aws-sigv4`.
    var signature: AWSSignature?
    /// The head is HTTP/2's or HTTP/3's: its fields are read from what's written here, without those of a connection or of HTTP/1's framing.
    public var streamVersion: HTTPVersion?
    /// A 417 answered the first try.
    public var omitsExpect = false

    public init(options: RequestOptions, kind: RequestKind, body: RequestBody) { self.init(options: Shared(wrappedValue: options), kind: kind, body: body) }

    init(options: Shared<RequestOptions>, kind: RequestKind, body: RequestBody) {
        _options = options
        self.kind = kind
        self.body = body
    }

    /// Whether the body can be sent once more: a source is told to start over.
    func hasWholeBody(consumedStream: Bool) -> Bool {
        if case .source = body { return supplied!.rewind() }
        return !consumedStream || body.byteCount != nil
    }

    /// Before the request is made again: not with what's left of a body that came from a source that can't be read again, which would look like all of it.
    func checkBodyIsWhole(consumedStream: Bool) throws(TransferError) {
        if !hasWholeBody(consumedStream: consumedStream) { throw TransferError(.rewindFailed, "seek callback returned error 2") }
    }

    /// `-X`, or what the request is.
    static func method(_ options: RequestOptions, _ kind: RequestKind) -> StaticString {
        switch kind {
        case .get: "GET"
        case .head: "HEAD"
        case .post: "POST"
        case .put: "PUT"
        // (It has one of its own, which comes first.)
        case .other: "GET"
        }
    }

    public func write(_ url: borrowing HTTPURL, to head: inout [UInt8]) -> RequestFraming {
        head.removeAll(keepingCapacity: true)
        // Enough for almost every request: one allocation.
        head.reserveCapacity(512 &+ url.bytes.byteCount &* 2)
        var framing = RequestFraming()
        framing.hasCredentials = hasCredentials
        let isStreamed = streamVersion != nil
        let isProxied = isProxied(url)
        let isHTTP1_1 = options.version != .http1_0 && !isStreamed
        if let authentication {
            var target: [UInt8] = []
            appendTarget(url, to: &target)
            let method = options.customMethod ?? [UInt8](copying: Self.method(options, kind).bytes)
            authentication.prepare(method: method.span.bytes, target: target.span.bytes, reachesProxy: isProxied, hasBody: kind.hasBody(body))
        }
        // (All of it at once: a head that grew would leave the credentials where it was.)
        if framing.hasCredentials { head.reserveCapacity(512 &+ url.bytes.byteCount &* 2 &+ secretHeadByteCount(isProxied: isProxied)) }
        // (Without its body, the request only asks what the server wants to know.)
        let isProbe = authentication?.isProbe ?? false, bodyByteCount = isProbe ? 0 : body.byteCount

        // The request line.
        if let method = options.customMethod { head.append(contentsOf: method) } else { append(Self.method(options, kind), to: &head) }
        append(" ", to: &head)
        if let target = options.target {
            head.append(contentsOf: target)
        } else {
            if isProxied {
                append(url.scheme.name, to: &head)
                append("://", to: &head)
                appendHost(url, to: &head)
            }
            appendTarget(url, to: &head)
        }
        let custom = trust.isFirstOrigin ? options.header("Host") : nil
        // (Written together where they can be: nearly every request.)
        if isHTTP1_1, custom == nil {
            append(" HTTP/1.1\r\nHost: ", to: &head)
        } else {
            append(streamVersion == .http3 ? " HTTP/3\r\n" : isStreamed ? " HTTP/2\r\n" : isHTTP1_1 ? " HTTP/1.1\r\n" : " HTTP/1.0\r\n", to: &head)
            if custom == nil { append("Host: ", to: &head) }
        }

        // Host. A custom one is for the origin it was given for.
        if let custom {
            if custom.kind != .removal { appendLine(custom, to: &head) }
        } else {
            appendHost(url, to: &head)
            append("\r\n", to: &head)
        }
        if let authentication {
            if isProxied, !authentication.proxy.value.isEmpty { appendField("Proxy-Authorization: ", authentication.proxy.value, to: &head) }
            if !authentication.server.value.isEmpty { appendField("Authorization: ", authentication.server.value, to: &head) }
        }
        if let signature { head += signature.fields(for: signedSubject(url), time: Int(Timestamp.now.seconds)) }
        if !options.range.isEmpty || options.resumeOffset > 0 { appendRange(to: &head) }
        if !options.userAgent.isEmpty, options.header("User-Agent") == nil { appendField("User-Agent: ", options.userAgent, to: &head) }
        if options.header("Accept") == nil { append("Accept: */*\r\n", to: &head) }
        // (RFC 9110 §10.1.4: a `TE` is for the next server only, and `Connection` says so.)
        let asksTransfer = options.acceptsTransferCompression && !isStreamed && options.header("TE") == nil
        if asksTransfer { append("TE: gzip\r\n", to: &head) }
        if options.acceptsCompression, options.header("Accept-Encoding") == nil {
            append("Accept-Encoding: deflate, gzip, br, zstd\r\n", to: &head)
        }
        if !referer.isEmpty, options.header("Referer") == nil { appendField("Referer: ", referer, to: &head) }
        if isProxied, options.header("Proxy-Connection") == nil, proxy!.header("Proxy-Connection") == nil { append("Proxy-Connection: Keep-Alive\r\n", to: &head) }

        let hasBody = kind.hasBody(body)
        if isStreamed {
            // Frames, whatever the size.
        } else if let coding = options.header("Transfer-Encoding") {
            // (Without a body of any kind, too: the server has been told to expect chunks, so it gets the last one.)
            if coding.kind == .field {
                let value = coding.line.span.bytes.extracting(droppingFirst: coding.nameByteCount &+ 1)
                HTTPList.forEachElement(of: value) { if $0.equalsIgnoringASCIICase("chunked") { framing.isChunked = true } }
            }
        } else if hasBody, bodyByteCount == nil {
            framing.isChunked = true
            append("Transfer-Encoding: chunked\r\n", to: &head)
        }
        if webSocket != nil { appendUpgrade(to: &head) }
        if !alternative.isEmpty, options.header("Alt-Used") == nil { appendField("Alt-Used: ", alternative, to: &head) }
        if !cookies.isEmpty { appendField("Cookie: ", cookies, to: &head) }
        if !options.condition.isEmpty {
            head.append(contentsOf: options.condition)
            append("\r\n", to: &head)
        }
        // (Those for the proxy, too, when it's the one that's asked.)
        var hasConnection = false
        // (Of swurl's own fields these are only for the next on the way: `Connection` says so, once.)
        var saysHop = asksTransfer || webSocket != nil
        let isForm = if case .multipart = body { true } else { false }
        // (Asked once: nearly every request sends all of them.)
        let leavesSomeOut = isStreamed || omitsExpect || !trust.sendsSecrets || isProbe || isForm
        for header in isProxied ? options.headers + proxy!.headers : options.headers where header.kind != .removal {
            let name = header.line.span.bytes.extracting(first: header.nameByteCount)
            // Sent above, or below.
            if name.equalsIgnoringASCIICase("host") { continue }
            if name.equalsIgnoringASCIICase("connection") {
                hasConnection = true
                continue
            }
            if leavesSomeOut, isLeftOut(name, isProbe: isProbe, isForm: isForm) { continue }
            appendLine(header, to: &head)
        }
        if hasBody { appendBodyFields(&framing, bodyByteCount, isProbe: isProbe, isHTTP1_1: isHTTP1_1, to: &head) }
        for header in hasConnection ? options.headers : [] where header.kind != .removal {
            guard header.line.span.bytes.extracting(first: header.nameByteCount).equalsIgnoringASCIICase("connection") else { continue }
            guard saysHop else {
                appendLine(header, to: &head)
                continue
            }
            // (Written anew, as curl does it.)
            let value = header.line.span.bytes.extracting(droppingFirst: header.nameByteCount &+ 1).trimmingASCIIBlanks()
            append("Connection: ", to: &head)
            head.append(copying: value)
            if value.byteCount > 0 { append(", ", to: &head) }
            append(webSocket != nil ? "Upgrade\r\n" : "TE\r\n", to: &head)
            saysHop = false
        }
        if saysHop { append(webSocket != nil ? "Connection: Upgrade\r\n" : "Connection: TE\r\n", to: &head) }
        append("\r\n", to: &head)
        return framing
    }

    // MARK: Parts

    /// Whether one of the user's fields isn't for this request.
    @inline(never)
    private func isLeftOut(_ name: RawSpan, isProbe: Bool, isForm: Bool) -> Bool {
        if streamVersion != nil, name.equalsIgnoringASCIICase("transfer-encoding") { return true }
        if omitsExpect, name.equalsIgnoringASCIICase("expect") { return true }
        if !trust.sendsSecrets, name.equalsIgnoringASCIICase("authorization") || name.equalsIgnoringASCIICase("cookie") { return true }
        if isProbe, name.equalsIgnoringASCIICase("content-length") { return true }
        // A form's own field, with its boundary, takes this one's place.
        return isForm && name.equalsIgnoringASCIICase("content-type")
    }

    /// How long a head with credentials may be, past what most need.
    private func secretHeadByteCount(isProxied: Bool) -> Int {
        var count = authentication.map { $0.server.value.count &+ $0.proxy.value.count } ?? 0
        count &+= cookies.count &+ referer.count &+ alternative.count
        count &+= options.userAgent.count &+ options.range.count &+ options.condition.count &+ (options.customMethod?.count ?? 0) &+ (options.target?.count ?? 0)
        for header in options.headers { count &+= header.line.count &+ 3 }
        for header in isProxied ? proxy!.headers : [] { count &+= header.line.count &+ 3 }
        return count
    }

    /// What ``signature`` is about.
    private func signedSubject(_ url: borrowing HTTPURL) -> AWSSignature.Subject {
        var hostLine: [UInt8] = []
        // (The user's own, or none, for the origin it was given for.)
        if !trust.isFirstOrigin || options.header("Host") == nil {
            append("Host: ", to: &hostLine)
            appendHost(url, to: &hostLine)
        }
        // The path and query as they're sent, which isn't always how they were given.
        var target: [UInt8] = [], payload: [UInt8] = []
        appendTarget(url, to: &target)
        let mark = target.firstIndex(of: UInt8(ascii: "?")) ?? target.count
        if case let .bytes(bytes) = body { payload = bytes }
        let isInMemory = !kind.hasBody(body) || body.byteCount == 0 || !payload.isEmpty
        return AWSSignature.Subject(
            method: options.customMethod ?? [UInt8](copying: Self.method(options, kind).bytes), path: [UInt8](target[..<mark]),
            query: [UInt8](target[mark...].dropFirst()), hostLine: hostLine,
            headers: omitsExpect ? options.headers.filter { !$0.line.span.bytes.extracting(first: $0.nameByteCount).equalsIgnoringASCIICase("expect") } : options.headers, payload: payload, hasOtherBody: !isInMemory
        )
    }

    /// Whether the proxy itself is asked for the URL; to https servers it's a tunnel, and they're asked as if it weren't there.
    private func isProxied(_ url: borrowing HTTPURL) -> Bool { url.scheme == .http && !proxyTunnels }

    private func appendBodyFields(_ framing: inout RequestFraming, _ byteCount: Int?, isProbe: Bool, isHTTP1_1: Bool, to head: inout [UInt8]) {
        if let count = byteCount, !framing.isChunked, isProbe || options.header("Content-Length") == nil {
            append("Content-Length: ", to: &head)
            head.append(asciiDecimal: count)
            append("\r\n", to: &head)
        }
        if case let .multipart(form) = body {
            guard !isProbe else { return }
            appendField("Content-Type: ", form.contentType, to: &head)
        } else if let contentType = options.contentType, options.header("Content-Type") == nil {
            append("Content-Type: ", to: &head)
            head.append(copying: contentType.utf8Span.span.bytes)
            append("\r\n", to: &head)
        }
        // (A body that's made on the way may be small, and would wait a second for a server that says nothing.)
        let unknownByteCount = supplied == nil ? Int.max : 0
        if let custom = options.header("Expect") {
            guard custom.kind == .field, !omitsExpect else { return }
            HTTPList.forEachElement(of: custom.line.span.bytes.extracting(droppingFirst: custom.nameByteCount &+ 1)) {
                if $0.equalsIgnoringASCIICase("100-continue") { framing.expectsContinue = true }
            }
        } else if !omitsExpect, isHTTP1_1, (byteCount ?? unknownByteCount) > Self.expectThreshold {
            append("Expect: 100-continue\r\n", to: &head)
            framing.expectsContinue = true
        }
    }

    /// The handshake's own fields (RFC 6455 §4.1), but those the user gave.
    @inline(never)
    private func appendUpgrade(to head: inout [UInt8]) {
        guard let webSocket else { return }
        webSocket.begin(key: options.value(ofHeader: "Sec-WebSocket-Key"))
        if options.header("Upgrade") == nil { append("Upgrade: websocket\r\n", to: &head) }
        if options.header("Sec-WebSocket-Version") == nil { append("Sec-WebSocket-Version: 13\r\n", to: &head) }
        if options.header("Sec-WebSocket-Key") == nil { appendField("Sec-WebSocket-Key: ", webSocket.key, to: &head) }
    }

    private func appendRange(to head: inout [UInt8]) {
        switch kind {
        case .get, .head, .other:
            guard options.header("Range") == nil else { return }
            append("Range: bytes=", to: &head)
            if options.resumeOffset > 0 {
                head.append(asciiDecimal: options.resumeOffset)
                append("-", to: &head)
            } else {
                head.append(contentsOf: options.range)
            }
        case .post, .put:
            guard options.header("Content-Range") == nil, let count = body.byteCount else { return }
            append("Content-Range: bytes ", to: &head)
            head.append(contentsOf: options.range)
            append("/", to: &head)
            head.append(asciiDecimal: count)
        }
        append("\r\n", to: &head)
    }

    private func appendTarget(_ url: borrowing HTTPURL, to head: inout [UInt8]) {
        if let target = url.requestTarget { return head.append(copying: target) }
        // Can't throw: exactly the room it needs.
        try! head.append(alignedByteCapacity: url.requestTargetByteCount) { writer throws(BytesError) in try url.writeRequestTarget(to: &writer) }
    }

    private func appendHost(_ url: borrowing HTTPURL, to head: inout [UInt8]) {
        if let host = url.hostWithPort { return head.append(copying: host) }
        // Can't throw: exactly the room it needs.
        try! head.append(alignedByteCapacity: url.hostByteCount) { writer throws(BytesError) in try url.writeHost(to: &writer) }
    }

    /// A user's header: as given, or `Name:` for one that's empty on purpose.
    private func appendLine(_ header: CustomHeader, to head: inout [UInt8]) { header.append(to: &head) }

    private func appendField(_ name: StaticString, _ value: [UInt8], to head: inout [UInt8]) {
        // All in one append: room is made once. (Can't throw: exactly the room it needs.)
        try! head.append(alignedByteCapacity: name.utf8CodeUnitCount &+ value.count &+ 2) { writer throws(BytesError) in
            try writer.write(name.bytes)
            try writer.write(value.span.bytes)
            try writer.write(("\r\n" as StaticString).bytes)
        }
    }

    @inline(__always)
    private func append(_ text: StaticString, to head: inout [UInt8]) { head.append(copying: text.bytes) }
}

public extension Credentials {
    /// Those in a URL, decoded; `nil` if it has none, or neither a name nor a password in them (`http://:@host/`).
    init?(in url: borrowing HTTPURL) {
        guard let user = url.user, user.byteCount > 0 || url.password?.byteCount ?? 0 > 0 else { return nil }
        var password: [UInt8] = []
        if let encoded = url.password { password = HTTPPercentEncoding.decodedLeniently(encoded) }
        self.init(user: HTTPPercentEncoding.decodedLeniently(user), password: SecretBytes(clearing: &password))
    }
}

public extension RequestOptions {
    /// Whether the user gave a header of this name (in lowercase), to send or to leave out.
    func hasHeader(named name: StaticString) -> Bool { header(name) != nil }
}

public extension RequestOptions {
    /// The value the user gave a header of this name (in lowercase), or `nil`.
    func value(ofHeader name: StaticString) -> [UInt8]? {
        guard let custom = header(name), custom.kind == .field else { return nil }
        return [UInt8](copying: custom.line.span.bytes.extracting(droppingFirst: custom.nameByteCount &+ 1).trimmingASCIIBlanks())
    }
}
