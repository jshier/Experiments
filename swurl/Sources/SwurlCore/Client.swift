internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTP1
internal import HTTP2
public import HTTPBytes

/// When HTTP/3 is used.
public enum HTTP3Use: Sendable {
    case never
    /// If the server answers; else what TCP brings.
    case preferred
    case only
}

/// Everything a transfer follows but its URL: what the user chose, which stays as it is from the first request to the last. (What's decided for each of them is its `Hop`.)
public struct TransferOptions: Sendable {
    @Shared public var request = RequestOptions()
    @Shared public var connection = ConnectionOptions()
    public var redirects = RedirectOptions()
    @Shared public var tls = TLSOptions()
    /// `--tls-earlydata`: a request that only asks for something may go along with the handshake of a session gone on with, where it saves a round trip and
    /// can be recorded and sent again by others.
    public var sendsEarlyData = false
    @SharedOptional public var proxies: ProxySettings? = nil
    /// `--raw`.
    public var keepsFraming = false
    /// `--http2-prior-knowledge`: HTTP/2 to servers without TLS, unasked.
    public var assumesHTTP2 = false
    /// `--http3`, `--http3-only`: whether https servers are asked over QUIC, and whether only so.
    public var http3 = HTTP3Use.never
    /// What a connection that's for a WebTransport session has QUIC and HTTP/3 offer.
    @SharedOptional var webTransport: WebTransportConnectionOptions? = nil
    /// The URL, an `http:` or `https:` one here, was a `ws:` or `wss:` one (RFC 6455 §3): a WebSocket is asked for, by HTTP/1.1 and on a connection of its own. The messages that come are the
    /// response's body, one after the other, until the server closes; a body of the request's (of a ``RequestKind/put``; not a ``RequestBody/source(_:byteCount:)``) goes out as messages, one for each
    /// read. (For a program that talks with a server: ``WebSocketClient``.)
    public var isWebSocket = false
    /// `--ignore-content-length`.
    public var ignoresLength = false
    /// `--http0.9`.
    public var acceptsHeadless = false
    /// `--max-filesize`, or `.max`.
    public var maximumBodyByteCount = Int.max
    /// `--path-as-is`.
    public var keepsPath = false
    /// `-w`: whether the parts of ``TransferInfo`` that are text are wanted (the URL, the method, the content type, the head's
    /// lines).
    public var wantsDetails = false
    /// Whether a handler is given the text of a head that came as fields, over HTTP/2 or HTTP/3: written out for it as curl shows it. Without, that's
    /// empty, unless ``wantsDetails`` asks for it too. (A head over HTTP/1.1 is text, and given as it came.)
    public var wantsHeadText = true
    /// `--proto`, and `--proto-redir` for where redirects lead.
    public var schemes = URLSchemes(), redirectSchemes = URLSchemes()
    /// `--disallow-username-in-url`.
    public var refusesUserInfo = false
    /// Whether the client's cookies (``Client/jar``) go with its requests, and those of its responses are kept: not for a command of several that asked for none.
    public var usesCookies = true
    /// `--hsts`.
    public var strictHosts: StrictHosts?
    /// `--alt-svc`; and whether one may lead to HTTP/3, though ``http3`` says nothing of it: the user chose no version.
    public var alternatives: AlternativeServices?
    public var acceptsAlternativeHTTP3 = false
    /// Whether the connection's addresses are (two system calls).
    public var wantsAddresses = false
    /// Whether ``TransferInfo/certificates`` are, and ``TransferObserver/didReceiveCertificates(_:)`` is called. (A copy of them for each new connection, and with `-k`
    /// a check of its own.)
    public var wantsCertificates = false
    /// Whether the handler's ``TransferObserver/progress(_:)`` is called, once a second when nothing arrives.
    public var reportsProgress = false
    /// Shown a body as it's sent (`--trace`).
    public var sentBody: any SentBodyObserver?
    /// `--limit-rate`, `-Y`, `-y`.
    public var pacing = PacingOptions()
    /// How fast a server is taken to be at least, in bytes a millisecond (``ReceiveBatching``): for tests, whose unoptimized code never sees a fast one.
    package var assumedReceiveRate = 0
    /// Whether a compressed body is given as it's sent, though it was asked for: who gets it decodes it.
    var keepsContentCoding = false

    public init() {}
}

/// Sees the bodies of requests.
public protocol SentBodyObserver: AnyObject, Sendable {
    /// Some of one, about to be sent. (The framing of a chunked body is with it; HTTP/2's and HTTP/3's isn't.)
    func willSendBody(_ bytes: RawSpan)
}

/// What a command shows while a transfer runs (`-v`, the progress meter). Every method does nothing unless implemented.
public protocol TransferObserver: ~Copyable {
    /// A name was resolved and its first address is about to be tried.
    mutating func willConnect(to host: RawSpan, port: UInt16)
    /// A connection is there: a new one, or one used before.
    mutating func didConnect(_ info: TransferInfo, isReused: Bool)
    /// The proxy answered a `CONNECT` with this head.
    mutating func didOpenTunnel(_ head: RawSpan)
    /// TLS is up: its version, suite, and protocol, for people.
    mutating func didSecure(_ summary: String)
    /// What the server, or the proxy, showed of itself, if ``TransferOptions/wantsCertificates`` asked for it: after ``didSecure(_:)``, or without it if the handshake failed by that.
    mutating func didReceiveCertificates(_ certificates: ServerCertificates)
    /// The request's head, about to be sent.
    mutating func willSend(_ head: RawSpan)
    /// The request was sent, body included.
    mutating func didSend(_ info: TransferInfo)
    /// Bytes came or went, or a second passed.
    mutating func progress(_ info: TransferInfo) throws(TransferError)
    /// Another request follows, to `url`.
    mutating func willFollow(_ url: borrowing HTTPURL)
    /// The exchange is over; whether its connection is kept.
    mutating func didFinish(_ info: TransferInfo, keepsConnection: Bool)
}

public extension TransferObserver where Self: ~Copyable {
    mutating func willConnect(to _: RawSpan, port _: UInt16) {}
    mutating func didConnect(_: TransferInfo, isReused _: Bool) {}
    mutating func didOpenTunnel(_: RawSpan) {}
    mutating func didSecure(_: String) {}
    mutating func didReceiveCertificates(_: ServerCertificates) {}
    mutating func willSend(_: RawSpan) {}
    mutating func didSend(_: TransferInfo) {}
    mutating func progress(_: TransferInfo) throws(TransferError) {}
    mutating func willFollow(_: borrowing HTTPURL) {}
    mutating func didFinish(_: TransferInfo, keepsConnection _: Bool) {}
}

/// Makes requests one after the other, keeping connections for the next. For one thread at a time.
///
/// A class, for the compiler: as a `~Copyable` structure holding the reader, its longer methods kept the move checker busy for minutes
/// (Swift 6.4.4).
public final class Client {
    /// Connections nothing is using, the last used at the end: at most curl's five.
    private var idle: [Connection] = []
    /// What those had for their bytes: the next request's connection has it, whichever that is.
    private var spares = SpareBuffers()
    /// Whether the connection being made is for a request that may go along with its handshake.
    var maySendEarly = false
    /// When the time to connect is up, for a request whose first connection came to nothing with the request along: the next has what that one left.
    var retryDeadline = Deadline.none
    /// What the other end of the connection being made showed of itself, until somebody is told (``showCertificates(of:_:handler:info:)``).
    private var certificates: ServerCertificates?
    /// Ends the handshakes of a connection that's being made, from another thread.
    var abort: HandshakeAbort?
    /// ``ParallelLimits/bodyWindow`` of the client that it makes connections for.
    var bodyWindow = 0
    var head: [UInt8] = []
    var reader = ResponseReader()
    /// The sessions, roots, and certificates it has for its connections.
    public let context: ConnectionContext
    /// The client's own certificate, where ``context`` keeps none.
    lazy var ownIdentities = IdentityTable()
    /// How many connections it has made, or tried to.
    var connectionCount = 0
    /// For `--doh-url`, once there's a name to look up.
    /// (A helper's has its owner's, which all helpers share; any other makes its own.)
    var names: SecureNameService?
    private var ownNames: SecureNameService?
    /// The last request's body came from a source that can't be read again, and some of it was.
    var consumedStream = false
    /// The body of the transfer under way, if a ``BodySource`` has it.
    var supplied: SuppliedBody?
    /// What holds the request to its speed, when there's something to.
    var pacing: Pacing?
    /// `-b FILE`, `-c`: the cookies servers set, `nil` when nobody asked for them.
    public var jar: CookieJar?
    /// `--hsts`, and `--alt-svc`.
    public var strictHosts: StrictHosts?, alternatives: AlternativeServices?
    private static let maximumIdleCount = 5
    /// How often a request is sent again when kept connections turn out to be dead (curl's five).
    static let maximumResendCount = 5
    /// A body up to this size goes out with its head in one blocking call: any socket takes it whole (macOS's send buffer
    /// is 128 KiB), so waiting for the call can't mean waiting for the server to read.
    static let inlineBodyByteCount = 64 << 10
    /// The receive buffer once a body proves large. (128 KiB to 2 MiB took the same time and cycles for 1 GB.)
    static let largeBufferByteCount = 256 << 10

    /// - Parameter context: What it has in common with others, who may be on other threads. Nothing, unless it's said.
    public init(context: ConnectionContext = ConnectionContext()) { self.context = context }

    // (Its thread would stay a while, and the connection to the server with it.)
    deinit { ownNames?.close() }

    /// Which of the client's connections a new one is, from 0.
    func takeConnectionNumber() -> Int {
        defer { connectionCount &+= 1 }
        return connectionCount
    }

    /// Closes the connections nothing is using: the next requests make new ones, with the sessions of the old.
    public func closeIdleConnections() {
        // (Looking whether each could be used takes what has come since its last answer: a session's ticket, with some servers.)
        for connection in idle { _ = connection.isReadyForAnotherRequest }
        idle = []
    }

    // MARK: A transfer

    /// Requests `url` and whatever it redirects to, giving the responses to `handler`.
    ///
    /// - Parameter info: What happened, up to date whether or not it throws.
    public func perform(
        _ url: HTTPURL, _ options: TransferOptions, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) { _ = try transfer(url, options, handler: &handler, info: &info) }

    /// Does that, and gives the URL that was last requested.
    func transfer(
        _ url: HTTPURL, _ options: TransferOptions, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> HTTPURL {
        var course = TransferCourse(url, options)
        supplied = course.writer.supplied
        defer {
            supplied?.end()
            supplied = nil
        }
        do throws(TransferError) {
            try course.begin(&info)
            try supplied?.attach(to: nil)
            repeat {
                course.beginHop(&info)
                pacing = options.pacing.isActive ? Pacing(options.pacing, started: info.requestStarted) : nil
                try course.exchange(by: self, handler: &handler, info: &info)
            } while try course.follow(reader.location, consumedStream: consumedStream, handler: &handler, info: &info)
        } catch { throw error.sent(info.mayHaveArrived) }
        return course.current
    }

    // MARK: One request and its response

    func exchange(
        _ url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, _ writer: inout RequestHeadWriter, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) {
        var expectations = expectations(of: url, options, writer, &reader)
        // (They're the transfer's, and go with it.)
        defer { if writer.authentication != nil { reader.authentication = nil } }
        writer.omitsExpect = false
        consumedStream = false
        retryDeadline = .none
        if options.wantsDetails { describe(url, options, writer.kind, &info) }
        var resends = 0, mayBeEarly = options.sendsEarlyData && Self.isSafe(options.request, writer.kind)
        while true {
            // (Once: whatever becomes of it, the next try waits for the handshake.)
            maySendEarly = mayBeEarly
            defer { maySendEarly = false }
            mayBeEarly = false
            let (connection, isReused) = try takeConnection(url, options, hop, deadline: deadline, handler: &handler, info: &info)
            expectations.isReused = isReused
            // (Whoever answers has read it. What comes next may never be a request with credentials.)
            defer { if writer.hasCredentials { clearHead(on: connection) } }
            let framing = try prepareRequest(url, options, hop, &writer, on: connection, &expectations, handler: &handler, info: &info)
            let body = writer.sentBody(framing)
            reader.reset(expectations)
            let end: ExchangeEnd
            do {
                if let http3 = connection.http3 {
                    try runHTTP3(http3, connection, url, body, options, deadline: deadline, handler: &handler, info: &info)
                    end = .complete
                } else if connection.http2 != nil {
                    try runHTTP2(connection, url, body, options, deadline: deadline, handler: &handler, info: &info)
                    end = .complete
                } else if let webSocket = writer.webSocket {
                    try runWebSocket(webSocket, connection, options, deadline: deadline, handler: &handler, info: &info)
                    end = .complete
                } else {
                    end = try run(connection, body, framing, options, deadline: deadline, handler: &handler, info: &info)
                }
            } catch {
                if case .unprocessed = error { info.wasLeftUndone() }
                retryDeadline = connection.setupDeadline
                connection.socketKeeper = nil
                // (Cookies that came before the failure are kept all the same.)
                if reader.finalStatus > 0 { storeCookies(reader.cookies, from: url, options, hop, writer.trust) }
                try resend(after: error, options, writer, on: isReused ? .kept : .new, consumedStream: consumedStream, &resends, reader, info)
                continue
            }
            info.ended = now()
            storeCookies(reader.cookies, from: url, options, hop, writer.trust)
            switch end {
            case .complete:
                let keeps = reader.isPersistent && !connection.isSpent
                if reader.isTooEarly {
                    // RFC 8470 §5.2: 425, the same again after the handshake.
                    if keeps { keep(connection) }
                    try writer.checkBodyIsWhole(consumedStream: consumedStream)
                    continue
                }
                handler.didFinish(info, keepsConnection: keeps)
                if keeps { keep(connection) }
                return
            case .refusedExpectation:
                // 417: the same again without `Expect`.
                try writer.checkBodyIsWhole(consumedStream: consumedStream)
                writer.omitsExpect = true
                if reader.isPersistent, connection.received.isEmpty { keep(connection) }
            }
        }
    }

    /// What a request's response is read with, but for what its connection decides; `reader` is told who learns from it.
    func expectations(
        of url: borrowing HTTPURL, _ options: TransferOptions, _ writer: borrowing RequestHeadWriter, _ reader: inout ResponseReader
    ) -> ResponseReader.Expectations {
        var expectations = ResponseReader.Expectations()
        expectations.isHead = writer.kind == .head
        expectations.followsRedirects = options.redirects.follows
        if !options.keepsFraming {
            if options.request.acceptsCompression, !options.keepsContentCoding { expectations.decodes.insert(.content) }
            if options.request.acceptsTransferCompression { expectations.decodes.insert(.transfer) }
        }
        expectations.keepsFraming = options.keepsFraming
        expectations.ignoresLength = options.ignoresLength
        expectations.acceptsHeadless = options.acceptsHeadless
        expectations.maximumBodyByteCount = options.maximumBodyByteCount
        expectations.keepsDetails = options.wantsDetails
        expectations.keepsHeadText = options.wantsHeadText || options.wantsDetails
        expectations.keepsCookies = jar != nil && options.usesCookies
        if let authentication = writer.authentication {
            expectations.authenticates = true
            reader.authentication = authentication
        }
        if let strictHosts = options.strictHosts, url.scheme == .https {
            expectations.learnsStrictHosts = true
            reader.strictHosts = strictHosts
            reader.strictHost = [UInt8](copying: url.host)
        }
        if let alternatives = options.alternatives, url.scheme == .https {
            expectations.learnsAlternatives = true
            reader.alternatives = alternatives
            reader.strictHost = [UInt8](copying: url.host)
            reader.port = url.port
        }
        expectations.sendsBody = writer.kind.hasBody(writer.body)
        return expectations
    }

    /// Writes the head of a request that's to go out on `connection` into ``head``.
    func prepareRequest(
        _ url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, _ writer: inout RequestHeadWriter, on connection: Connection,
        _ expectations: inout ResponseReader.Expectations, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> RequestFraming {
        chooseCookies(for: url, options, hop, &writer)
        writer.streamVersion = connection.http3 != nil ? .http3 : connection.http2 != nil ? .http2 : nil
        let framing = writer.write(url, to: &head)
        if let authentication = writer.authentication {
            if let failure = authentication.takeFailure() { handler.didSecure(failure) }
            if authentication.server.sendsToken { connection.isNegotiated.server = true }
            if authentication.proxy.sendsToken { connection.isNegotiated.proxy = true }
        }
        // (If chunks were the user's idea, they go.)
        guard !framing.isChunked || options.request.version != .http1_0 || options.request.header("Transfer-Encoding") != nil else {
            throw TransferError(.uploadFailed, "Chunky upload is not supported by HTTP 1.0")
        }
        if expectations.learnsAlternatives { expectations.version = connection.http3 != nil ? .http3 : connection.http2 != nil ? .http2 : .http1 }
        expectations.dropsRefusedExpectation = framing.expectsContinue && writer.streamVersion == nil
        info.requestByteCount &+= head.count
        // (Also for a request that's made again: what a refused one's answer had doesn't count.)
        info.resetCounts()
        info.readyToSend = now()
        // (A copy of the reference: a span can't borrow the property.)
        let head = head
        handler.willSend(head.span.bytes)
        info.openTryCount &+= 1
        return framing
    }

    /// Clears ``head``, which had credentials in it, and what `connection` has of it.
    func clearHead(on connection: Connection) {
        secureZero(&head)
        // (A server without TLS behind the proxy's: its request was framed as it is.)
        if let tunnel = connection.tunnel, connection.tls == nil { tunnel.frames.eraseFreeCapacity() }
    }

    /// What a connection had carried when a request went out on it.
    enum ConnectionUse {
        case new
        /// Other requests, none of them answered yet (streams that start together on a new connection).
        case shared
        /// A request and its response: it was kept, and the server may have been closing it.
        case kept
    }

    /// Returns if a request that failed is to be made again, on another connection; throws what to say if not. The one place that decides it, for every
    /// protocol, one at a time and with `-Z`: the exchanges only say what happened.
    ///
    /// What the server says it did nothing with is made again. So is, on a connection that wasn't new, what was lost before anything of an answer (an interim
    /// head is something, HTTP/2's settings aren't): any request on a kept connection that broke, as curl does it, and only one that can be done twice where
    /// curl makes none again (a clean end of HTTP/2 or HTTP/3) or one of several (streams on a new connection). Its body must be there to be sent again.
    ///
    /// - Parameter consumedStream: Whether some of its body came from a source that can't be read again.
    func resend(
        after error: ExchangeFailure, _ options: TransferOptions, _ writer: borrowing RequestHeadWriter, on use: ConnectionUse, consumedStream: Bool, _ resends: inout Int,
        _ reader: borrowing ResponseReader, _ info: TransferInfo
    ) throws(TransferError) {
        if case .unprocessed = error, resends < Self.maximumResendCount, writer.hasWholeBody(consumedStream: consumedStream) {
            resends &+= 1
            return
        }
        let isRepeated = switch error {
        case let .socket(failure): failure.isDisconnection && (use == .kept || Self.isIdempotent(options.request.customMethod, writer.kind))
        case .lost: use == .kept || Self.isIdempotent(options.request.customMethod, writer.kind)
        case .closed: Self.isIdempotent(options.request.customMethod, writer.kind)
        case .transfer, .unprocessed: false
        }
        guard use != .new, isRepeated, !reader.hasBegun, resends < Self.maximumResendCount else { throw error.transferError(info, reader) }
        try writer.checkBodyIsWhole(consumedStream: consumedStream)
        resends &+= 1
    }

    /// Whether doing it twice is the same as doing it once (RFC 9110 §9.2.2).
    private static func isIdempotent(_ method: [UInt8]?, _ kind: RequestKind) -> Bool {
        guard let method else { return kind != .post && kind != .other }
        let names: [StaticString] = ["GET", "HEAD", "PUT", "DELETE", "OPTIONS", "TRACE"]
        return names.contains { method.span.bytes.bytesEqual($0.bytes) }
    }

    /// The host cookies are matched with: the one a custom `Host` names, on the origin it's for.
    private static func cookieHost(_ url: borrowing HTTPURL, _ options: TransferOptions, _ trust: HopTrust) -> [UInt8] {
        guard trust.isFirstOrigin, let custom = options.request.header("host"), custom.kind == .field else { return [UInt8](copying: url.host) }
        let value = custom.line.span.bytes.extracting(droppingFirst: custom.nameByteCount &+ 1)
        guard let host = try? HTTPHost(parsing: value.trimmingASCIIBlanks()) else { return [UInt8](copying: url.host) }
        return [UInt8](copying: host.host)
    }

    private func chooseCookies(for url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, _ writer: inout RequestHeadWriter) {
        let given = writer.trust.sendsSecrets && options.request.header("cookie") == nil ? options.request.cookies : []
        guard options.usesCookies, let jar else {
            writer.cookies = given
            return
        }
        writer.cookies.removeAll(keepingCapacity: true)
        let host = Self.cookieHost(url, options, writer.trust)
        jar.write(for: host.span.bytes, path: url.path, isSecure: url.scheme == .https, isProxied: hop.isProxied, now: Int(Timestamp.now.seconds), appending: given, to: &writer.cookies)
    }

    func storeCookies(_ cookies: [[UInt8]], from url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, _ trust: HopTrust) {
        guard options.usesCookies, jar != nil, !cookies.isEmpty else { return }
        let host = Self.cookieHost(url, options, trust), unixTime = Int(Timestamp.now.seconds)
        jar!.beginResponse()
        for cookie in cookies {
            jar!.receive(setCookie: cookie.span.bytes, host: host.span.bytes, path: url.path, isSecure: url.scheme == .https, isProxied: hop.isProxied, now: unixTime)
        }
    }

    /// What `-w` can ask for and nothing else needs.
    func describe(_ url: borrowing HTTPURL, _ options: TransferOptions, _ kind: RequestKind, _ info: inout TransferInfo) {
        info.effectiveURL.removeAll(keepingCapacity: true)
        // Without credentials, as curl shows it. Can't throw: exactly the room it needs.
        try! info.effectiveURL.append(alignedByteCapacity: url.byteCountWithoutUserInfo) { writer throws(BytesError) in try url.writeWithoutUserInfo(to: &writer) }
        // (`ws` for `http`, as it was given.)
        if options.isWebSocket { info.effectiveURL.replaceSubrange(..<4, with: "ws".utf8) }
        info.method.removeAll(keepingCapacity: true)
        if let method = options.request.customMethod {
            info.method.append(contentsOf: method)
        } else {
            info.method.append(copying: RequestHeadWriter.method(options.request, kind).bytes)
        }
    }

    private enum ExchangeEnd { case complete, refusedExpectation }

    enum ExchangeFailure: Error {
        case transfer(TransferError)
        /// The server did nothing with the request, and says so: it can be made again. (What to say if it can't.)
        case unprocessed(TransferError)
        /// The connection broke before any answer: what to say if the request isn't made again.
        case lost(TransferError)
        /// The server ended a connection of streams in good order, without a word on the request, which it may have acted on.
        case closed(TransferError)
        /// The socket failed.
        case socket(SocketFailure)

        func transferError(_ info: TransferInfo, _ reader: borrowing ResponseReader) -> TransferError {
            switch self {
            case let .transfer(error), let .unprocessed(error), let .lost(error), let .closed(error): return error
            case .socket(.timedOut):
                let elapsed = (now() &- info.started) / 1_000_000
                let total = info.expectedDownload > 0 && reader.finalStatus > 0 ? " out of \(info.expectedDownload)" : ""
                return TransferError(.timedOut, "Operation timed out after \(elapsed) milliseconds with \(info.downloaded)\(total) bytes received")
            case let .socket(.transfer(error)): return error
            case let .socket(.tls(failure)):
                return switch failure {
                case .truncated: TransferError(.receiveError, "SSL_read: unexpected eof while reading")
                case let .peerAlert(alert): TransferError(.receiveError, "SSL_read: \(alert.sentence)")
                case let .failed(failure): TransferError(.receiveError, "SSL_read: \(failure)")
                case .unsupportedServerVersion: failure.connectError()
                }
            case let .socket(.source(code)):
                return TransferError(.readError, code == 0 ? "The file being sent got shorter" : "Failed to open/read local data from file/application: \(String(systemError: code))", systemError: code)
            case .socket(.system(0)): return .emptyReply
            // (Only a tunnel's frames fail so.)
            case .socket(.system(EPROTO)): return .brokenHTTP2
            case let .socket(.system(code)):
                return code == EPIPE
                    ? TransferError(.sendError, "Send failure: \(String(systemError: code))", systemError: code)
                    : TransferError(.receiveError, "Recv failure: \(String(systemError: code))", systemError: code)
            }
        }
    }

    private func run(
        _ connection: Connection, _ body: RequestBody, _ framing: RequestFraming, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> ExchangeEnd {
        if !deadline.isNone || options.reportsProgress { connection.makeNonblocking() }
        switch body {
        case .none:
            info.expectedUpload = 0
            // (A copy of the reference: a span can't borrow the property.)
            let head = head
            let isSent = connection.isDeferred ? try secureDeferred(connection, sending: head.span.bytes, options, deadline: deadline, handler: &handler, info: &info) : false
            if !isSent { try send(connection, RawSpan(), deadline) }
        case let .bytes(bytes) where !framing.isChunked && !framing.expectsContinue && bytes.count <= Self.inlineBodyByteCount:
            info.expectedUpload = bytes.count
            options.sentBody?.willSendBody(bytes.span.bytes)
            try send(connection, bytes.span.bytes, deadline)
            info.uploaded = bytes.count
        default:
            info.expectedUpload = body.byteCount ?? -1
            if try upload(connection, body, framing, options, deadline: deadline, handler: &handler, info: &info) { return .refusedExpectation }
        }
        info.sent = now()
        handler.didSend(info)
        while !reader.isDone {
            _ = try receive(connection, options, deadline, handler: &handler, info: &info)
        }
        return .complete
    }

    func send(_ connection: Connection, _ body: RawSpan, _ deadline: Deadline) throws(ExchangeFailure) {
        // (A copy of the reference: a span can't borrow the property.)
        let head = head
        do { try connection.send(head.span.bytes, body, until: deadline) } catch { throw .socket(error) }
    }

    /// Receives once, showing whoever watches every second that nothing comes, too.
    ///
    /// - Returns: How many bytes came, 0 at the connection's end.
    func receiveBytes(
        _ connection: Connection, _ options: TransferOptions, _ deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: TransferInfo
    ) throws(ExchangeFailure) -> Int {
        while true {
            // Someone watching is shown every second that nothing comes, too.
            let wait = options.reportsProgress ? deadline.earlier(Deadline(after: 1_000_000_000, from: now())) : deadline
            if pacing == nil { connection.gather(expecting: info.stillExpected, assumedRate: options.assumedReceiveRate, until: wait) }
            do { return try connection.receive(until: wait) } catch {
                guard case .timedOut = error, options.reportsProgress, deadline.isNone || now() < deadline.time else {
                    throw .socket(error)
                }
                try watch(info, deadline, handler: &handler)
            }
        }
    }

    /// Receives once and gives the reader what came.
    ///
    /// - Returns: `false` at the connection's end, which was fine.
    private func receive(
        _ connection: Connection, _ options: TransferOptions, _ deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> Bool {
        let room = connection.received.availableCapacity
        let count = try receiveBytes(connection, options, deadline, handler: &handler, info: info)
        do throws(TransferError) {
            guard count > 0 else {
                if !reader.hasBegun { throw .emptyReply }
                try reader.finish(handler: &handler, info: info)
                return false
            }
            try reader.process(&connection.received, handler: &handler, info: &info)
        } catch {
            // An end before any answer is what a dead connection looks like.
            if error.code == .gotNothing { throw .socket(.system(0)) }
            throw .transfer(error)
        }
        if options.reportsProgress { try watch(info, deadline, handler: &handler) }
        try prepareToReceiveMore(connection, count, of: room, deadline)
        return true
    }

    /// Between two receives.
    func prepareToReceiveMore(_ connection: Connection, _ count: Int, of room: Int, _ deadline: Deadline) throws(ExchangeFailure) {
        // The deadline holds while bytes keep coming, too: only waiting looks at it otherwise.
        if !deadline.isNone, !reader.isDone, now() >= deadline.time { throw .socket(.timedOut) }
        // A full read says there's more where that came from: fewer, larger ones.
        // (What's read in one go isn't held to a speed.)
        if count == room, pacing == nil, connection.received.capacity < Self.largeBufferByteCount, !reader.isDone {
            connection.received.reserveCapacity(Self.largeBufferByteCount)
        }
    }

    // MARK: Sending a body

    /// Sends the request piece by piece, reading what the server says meanwhile.
    ///
    /// - Returns: Whether the server refused the `Expect` (417): the request must be made again without it.
    private func upload(
        _ connection: Connection, _ body: RequestBody, _ framing: RequestFraming, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> Bool {
        connection.makeNonblocking()
        connection.prepareToUpload(of: body.byteCount)
        defer { connection.finishSealingUpload() }
        var upload = Upload(head: head.span.bytes, body: body, isChunked: framing.isChunked, isHeadSecret: framing.hasCredentials, supplied: supplied, observer: options.sentBody)
        /// What sending failed with. The server may have said why before it stopped reading, so the response is read first.
        var failure: SocketFailure?
        var mayRead = true
        do throws(SocketFailure) {
            if framing.expectsContinue {
                while case let step = try upload.sendHead(on: connection), step != .done {
                    if step == .blocked { try connection.waitForRoom(until: deadline) }
                }
            }
        } catch { failure = error }
        if framing.expectsContinue, failure == nil {
            let patience = deadline.earlier(.limit(options.request.expectTimeout, from: now()))
            while !reader.continues, reader.finalStatus == 0, mayRead, connection.hasWholeRecord || waitUntilReady(connection.descriptor, for: Int16(POLLIN), patience) != 0 {
                // (A readable socket isn't an answer yet, and whoever says things of no use all the time has no more patience than others.)
                guard connection.hasArrived() else {
                    if now() >= patience.time { break }
                    continue
                }
                mayRead = try receive(connection, options, deadline, handler: &handler, info: &info)
            }
            if reader.finalStatus == 417 {
                while !reader.isDone { _ = try receive(connection, options, deadline, handler: &handler, info: &info) }
                return true
            }
        }
        defer {
            consumedStream = upload.consumedStream
            supplied?.didStop(answeredWith: reader.finalStatus, options, authenticates: reader.expectations.authenticates)
        }
        sending: while failure == nil {
            // An answer that isn't a success, before the body is out: it isn't wanted.
            if reader.finalStatus >= 300 { break }
            let step: Upload.Step
            do { step = try upload.send(on: connection) } catch {
                failure = error
                break
            }
            info.uploaded = upload.bodyByteCount
            switch step {
            case .done:
                reader.didSendBody()
                return false
            case .progress:
                if !deadline.isNone, now() >= deadline.time {
                    failure = .timedOut
                    break sending
                }
                if options.reportsProgress { try watch(info, deadline, handler: &handler) }
            case .blocked, .needsSource:
                let watched = mayRead && !reader.isDone ? Int16(POLLIN) : 0
                let events = waitForUpload(connection, source: step == .needsSource ? upload.descriptorToWaitFor() : -1, watched, options, deadline)
                guard events.any else {
                    if !deadline.isNone, now() >= deadline.time {
                        failure = .timedOut
                        break sending
                    }
                    try watch(info, deadline, handler: &handler)
                    continue
                }
                if events.source {
                    do { try upload.readSource() } catch {
                        failure = error
                        break sending
                    }
                }
                if events.readable, watched != 0, connection.hasArrived() { mayRead = try receive(connection, options, deadline, handler: &handler, info: &info) }
            }
        }
        reader.abandonConnection()
        if failure == nil, reader.finalStatus == 417, framing.expectsContinue {
            // Refused after the wait was over and the body on its way: the same as before it.
            while !reader.isDone { _ = try receive(connection, options, deadline, handler: &handler, info: &info) }
            return true
        }
        if let failure {
            switch failure {
            case .timedOut, .source, .tls, .transfer: throw .socket(failure)
            case .system: break
            }
            while !reader.isDone {
                do { _ = try receive(connection, options, deadline, handler: &handler, info: &info) } catch {
                    // Nothing said why: the failure to send is the reason.
                    guard reader.hasBegun else { throw .socket(failure) }
                    throw error
                }
            }
            // An error's answer explains the rest that wasn't sent. A success doesn't: the server can't have all of it.
            if reader.finalStatus < 300 { throw .socket(failure) }
        }
        return false
    }

    /// Waits until the socket can take more or has something to say, or the body's source has more.
    func waitForUpload(
        _ connection: Connection, source: Int32, _ watched: Int16, isBlocked: Bool? = nil, _ options: TransferOptions, _ deadline: Deadline
    )
        -> (any: Bool, source: Bool, readable: Bool) {
        // A record that's here already.
        if watched != 0, connection.hasWholeRecord || connection.tunnel?.hasUnread ?? false { return (true, false, true) }
        let limit = options.reportsProgress ? deadline.earlier(Deadline(after: 1_000_000_000, from: now())) : deadline
        // (A window goes by what comes, not by the socket's room.)
        let wantsWindow = (isBlocked ?? (source < 0)) && connection.isWaitingForWindow
        let events = wantsWindow ? Int16(POLLIN) | (connection.isProxyWaiting ? Int16(POLLOUT) : 0) : watched | (isBlocked ?? (source < 0) ? Int16(POLLOUT) : 0)
        var entries = (
            pollfd(fd: connection.descriptor, events: events, revents: 0),
            pollfd(fd: source, events: Int16(POLLIN), revents: 0)
        )
        // Unsafe: two entries of one type next to each other, seen as the array `poll` takes. Safe: the count is 2, and a
        // negative descriptor is skipped.
        let count = withUnsafeMutableBytes(of: &entries) {
            unsafe poll($0.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, limit.pollTimeout)
        }
        guard count > 0 else { return (false, false, false) }
        if wantsWindow { connection.receiveWindow() }
        // A source `poll` can't watch (`POLLNVAL`) is read, and says itself what's wrong.
        return (true, entries.1.revents != 0, entries.0.revents & Int16(POLLIN | POLLHUP | POLLERR) != 0)
    }

    // MARK: Connections

    /// `host:port`, whatever the port.
    static func authority(_ host: [UInt8], _ port: UInt16) -> [UInt8] {
        let isV6 = host.contains(UInt8(ascii: ":"))
        var authority = (isV6 ? [UInt8(ascii: "[")] : []) + host + (isV6 ? [UInt8(ascii: "]")] : [])
        authority.append(UInt8(ascii: ":"))
        authority.append(asciiDecimal: Int(port))
        return authority
    }

    /// A kept connection that leads where `url` does, the last used first.
    private func idleIndex(for url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop) -> Int? {
        guard !idle.isEmpty else { return nil }
        let route = hop.isDirect ? nil : hop.route(to: url, options)
        for index in idle.indices.reversed() where hop.isServed(by: idle[index], to: url, options, route) { return index }
        return nil
    }

    private func keep(_ connection: Connection) {
        if idle.count == Self.maximumIdleCount { idle.removeFirst() }
        connection.finishReceiving()
        // The last one has its buffers until another is kept: the next request is most often for its server, and would only take them back.
        idle.last?.giveMemory(to: &spares)
        // (Or for the server of the one before.)
        if idle.count > 1 { idle[idle.count - 2].releaseMemory() }
        idle.append(connection)
    }

    private func takeConnection(
        _ url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> (Connection, isReused: Bool) {
        while let index = idleIndex(for: url, options, hop) {
            let connection = idle.remove(at: index)
            connection.takeMemory(from: &spares)
            guard connection.isReadyForAnotherRequest else { continue }
            info.resolved = now()
            info.connected = info.resolved
            info.isConnectionReused = true
            Self.describeEnds(of: connection, options, hop, &info)
            handler.didConnect(info, isReused: true)
            return (connection, true)
        }
        return try (makeConnection(to: url, options, hop, deadline: deadline, handler: &handler, info: &info), false)
    }

    /// A new connection that leads where `url` does, ready for a request.
    func makeConnection(
        to url: borrowing HTTPURL, _ options: TransferOptions, _ hop: borrowing Hop, deadline: Deadline, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> Connection {
        if hop.http3 == .only, !hop.wantsHTTP3 {
            throw url.scheme == .https ? TransferError(.couldNotConnect, "HTTP/3 isn't supported through a proxy or a Unix socket")
                : TransferError(.malformedURL, "HTTP/3 requested for non-HTTPS URL")
        }
        let route = hop.plainRoute(to: url, options)
        info.usesProxy = hop.isProxied
        info.connectionNumber = takeConnectionNumber()
        let connectDeadline = deadline.earlier(.limit(options.connection.connectTimeout, from: now())).earlier(retryDeadline)
        // Whom a connection is made to: the server, or the first proxy on the way.
        let addresses: [SocketAddress], firstHost = route.socks?.host ?? route.host, firstPort = route.socks?.port ?? route.port
        let unixSocketPath = route.socks?.unixSocketPath ?? route.way.unixSocketPath
        if !unixSocketPath.isEmpty {
            guard let address = SocketAddress(path: unixSocketPath) else {
                throw TransferError(.couldNotConnect, "Unix socket path too long: '\(String(decoding: unixSocketPath, as: UTF8.self))'")
            }
            addresses = [address]
        } else {
            do {
                addresses = try resolve(firstHost, firstPort, options, deadline: connectDeadline)
            } catch {
                let name = String(decoding: firstHost, as: UTF8.self)
                throw switch error {
                case .timedOut: TransferError(.timedOut, "Resolving timed out after \((now() &- info.started) / 1_000_000) milliseconds")
                case .notFound:
                    hop.isProxied ? TransferError(.couldNotResolveProxy, "Could not resolve proxy: \(name)")
                        : TransferError(.couldNotResolveHost, "Could not resolve host: \(name)")
                }
            }
        }
        info.resolved = now()
        handler.willConnect(to: firstHost.span.bytes, port: firstPort)
        var made: Connection
        if hop.wantsHTTP3 {
            guard hop.tls.maximumVersion == .tls1_3 else { throw TransferError(.tlsConnectError, "QUIC needs at least TLS version 1.3") }
            var http3Route = route
            http3Route.isHTTP3 = true
            let isOnlyWay = hop.http3 == .only
            let early = maySendEarly && (isOnlyWay || !context.blockedDatagrams.contains(http3Route)) ? try connectEarlyHTTP3(to: addresses, for: http3Route, options, isOnlyWay: isOnlyWay, deadline: connectDeadline) : nil
            do {
                if let early { made = early } else { made = try connectHTTP3(to: addresses, for: http3Route, orByTCP: isOnlyWay ? nil : route, options, deadline: connectDeadline) }
            } catch {
                showCertificates(options, handler: &handler, info: &info)
                switch error {
                case let .untrusted(reason), let .transfer(reason): throw reason
                case .timedOut: throw connectError(.timedOut, url, route, hop, deadline, info)
                case let .system(code): throw connectError(.system(code), url, route, hop, deadline, info)
                }
            }
            // (If TCP was faster, TLS' handshake is still to come.)
            guard abort?.begin(made) ?? true else { throw .cancelled }
        } else {
            made = try connect(to: addresses, url, route, options, hop, deadline: connectDeadline, handler: &handler, info: &info)
        }
        info.connected = now()
        if hop.wantsHTTP3 { didConnect(made, options, hop, handler: &handler, info: &info) }
        if made.http3 != nil {
            if let offered = made.offeredSession { handler.didSecure(offered.note) }
            // (A handshake that waits for the request says how it went then.)
            if made.isDeferred { return made }
            // (One handshake was both.)
            info.secured = info.connected
            if made.isResumed { info.didResumeSession() }
            handler.didSecure(made.tlsSummary)
            showCertificates(of: made, options, handler: &handler, info: &info)
            return made
        }
        if !route.tunnel.isEmpty {
            // (A proxy that hangs up after saying what it wants to know is asked again on another connection.)
            var tries = 0
            while try !(Self.opensTunnelStream(on: made, hop.proxy!)
                ? openTunnelStream(on: made, route, options, hop, tries: &tries, deadline: Self.setupDeadline(connectDeadline), handler: &handler)
                : openTunnel(on: made, route, options, hop, tries: &tries, deadline: Self.setupDeadline(connectDeadline), handler: &handler, info: &info)) {
                made = try connect(to: addresses, url, route, options, hop, deadline: connectDeadline, handler: &handler, info: &info)
            }
        }
        if let announcement = route.way.announcement { try announce(announcement, on: made, deadline: connectDeadline) }
        if route.securedName != nil {
            if made.tls != nil { made.enterProxy() }
            do throws(TransferError) { try secure(made, [UInt8](copying: url.host), route.security, for: options, resumes: true, deadline: Self.setupDeadline(connectDeadline)) } catch {
                showCertificates(options, handler: &handler, info: &info)
                throw error
            }
            if let offered = made.offeredSession { handler.didSecure(offered.note) }
            // (A handshake that waits for the request says how it went then.)
            if !made.isDeferred {
                info.secured = now()
                if made.isResumed { info.didResumeSession() }
                handler.didSecure(made.tlsSummary)
                showCertificates(of: made, options, handler: &handler, info: &info)
            }
        }
        if made.isHTTP2 || route.securedName == nil && options.assumesHTTP2 && !route.isProxy { made.startHTTP2(bodyWindow: bodyWindow) }
        return made
    }

    /// - Parameter family: The addresses wanted, if they're others than `options` have it.
    private func resolve(
        _ host: [UInt8], _ port: UInt16, _ options: TransferOptions, family: ConnectionOptions.Family? = nil, deadline: Deadline
    ) throws(Resolver.Failure) -> [SocketAddress] {
        var connection = options.connection
        if let family { connection.family = family }
        guard let service = connection.nameService else { return try Resolver.addresses(of: host, port: port, options: connection, deadline: deadline, lookUp: nil) }
        let names = names ?? ownNames ?? SecureNameService(context), abort = abort
        if self.names == nil { ownNames = names }
        return try Resolver.addresses(of: host, port: port, options: connection, deadline: deadline) { () throws(Resolver.Failure) in
            try names.addresses(of: host, port: port, connection.family, service, options, deadline: deadline, abort: abort)
        }
    }

    /// The addresses of who's on the other side of a SOCKS proxy, where it isn't the proxy that looks for them.
    ///
    /// - Parameter connection: The one to the proxy, which waits meanwhile: cancelling ends that again afterwards.
    private func resolve(
        _ host: [UInt8], _ port: UInt16, _ family: ConnectionOptions.Family, _ options: TransferOptions, deadline: Deadline, meanwhile connection: Connection
    ) throws(SocketFailure) -> [SocketAddress] {
        let addresses: [SocketAddress]
        do { addresses = try resolve(host, port, options, family: family, deadline: deadline) } catch {
            switch error {
            case .timedOut: throw .timedOut
            case .notFound: throw .transfer(TransferError(.couldNotResolveHost, "Could not resolve host: \(String(decoding: host, as: UTF8.self))"))
            }
        }
        guard abort?.begin(connection) ?? true else { throw .transfer(.cancelled) }
        return addresses
    }

    /// How often a proxy may want to know something else before it opens a tunnel.
    static let maximumTunnelTryCount = 10

    /// By when a proxy or TLS must be done with a new connection: 5 minutes from now, as curl has it, if the user didn't say.
    static func setupDeadline(_ deadline: Deadline) -> Deadline { deadline.isNone ? Deadline(after: 300_000_000_000, from: now()) : deadline }

    /// Connects to one of `addresses`, and through the SOCKS proxy it is, if it's one.
    private func connect(
        to addresses: [SocketAddress], _ url: borrowing HTTPURL, _ route: Route, _ options: TransferOptions, _ hop: borrowing Hop, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> Connection {
        var family = options.connection.family, mayTryOther = true
        while true {
            let made: Connection
            do { made = try Connection.connect(to: addresses, for: route, options: options.connection, deadline: deadline, abort: abort) } catch {
                if case let .system(code) = error, context.makesRoom(after: code) { continue }
                throw connectError(error, url, route, hop, deadline, info)
            }
            didConnect(made, options, hop, handler: &handler, info: &info)
            // (What comes now may take minutes: proxies' and TLS' handshakes.)
            guard abort?.begin(made) ?? true else { throw .cancelled }
            guard let socks = route.socks else {
                try secureProxy(made, options, hop, deadline: deadline, handler: &handler, info: &info)
                return made
            }
            do {
                let limit = Self.setupDeadline(deadline)
                let outcome = try made.passSocks(socks, to: route.host, port: route.port, family: family, mayTryOther: mayTryOther, deadline: limit) { family throws(SocketFailure) in
                    try resolve(route.host, route.port, family, options, deadline: limit, meanwhile: made)
                }
                if case let .tryOther(other) = outcome {
                    (family, mayTryOther) = (other, false)
                    continue
                }
            } catch {
                switch error {
                case let .transfer(reason): throw reason
                default: throw connectError(.timedOut, url, route, hop, deadline, info)
                }
            }
            try secureProxy(made, options, hop, deadline: deadline, handler: &handler, info: &info)
            return made
        }
    }

    private func didConnect(
        _ connection: Connection, _ options: TransferOptions, _ hop: borrowing Hop, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) {
        info.connectionCount &+= 1
        info.isConnectionReused = false
        connection.number = info.connectionNumber
        Self.describeEnds(of: connection, options, hop, &info)
        handler.didConnect(info, isReused: false)
    }

    static func describeEnds(of connection: Connection, _ options: TransferOptions, _ hop: borrowing Hop, _ info: inout TransferInfo) {
        info.connectionNumber = connection.number
        info.usesProxy = hop.isProxied
        guard options.wantsAddresses else { return }
        (info.remoteAddress, info.remotePort) = connection.line?.address?.described ?? SocketAddress.described(connection.descriptor, peer: true)
        (info.localAddress, info.localPort) = SocketAddress.described(connection.descriptor, peer: false)
    }

    private func connectError(
        _ error: Connection.ConnectFailure, _ url: borrowing HTTPURL, _ route: Route, _ hop: borrowing Hop, _ deadline: Deadline, _ info: TransferInfo
    ) -> TransferError {
        let elapsed = (now() &- info.started) / 1_000_000
        switch error {
        case .timedOut:
            return TransferError(.timedOut, deadline.isNone || now() < deadline.time ? "Connection timeout after \(elapsed) ms"
                : "Connection timed out after \(elapsed) milliseconds")
        case let .system(code):
            let host = String(decoding: url.host, as: UTF8.self)
            if code == Connection.bindingError {
                let target = String(decoding: hop.isProxied ? route.host : [UInt8](copying: url.host), as: UTF8.self)
                return TransferError(.interfaceFailed, "Failed to connect to \(target):\(url.port) after \(elapsed) ms: Failed binding local connection end")
            }
            var way = ""
            if let proxy = hop.socks ?? hop.proxy {
                let name = String(decoding: proxy.url.host, as: UTF8.self)
                let target = String(decoding: route.tunnel.isEmpty ? Self.authority(route.host, route.port) : route.tunnel, as: UTF8.self)
                return TransferError(code == ETIMEDOUT ? .timedOut : .couldNotConnect,
                                     "Failed to connect to \(target) over proxy \(name) after \(elapsed) ms: Could not connect to server", systemError: code)
            }
            if !route.way.unixSocketPath.isEmpty {
                way = " over unix://\(String(decoding: route.way.unixSocketPath, as: UTF8.self))"
            } else if route.port != url.port || !route.host.span.bytes.equalsIgnoringASCIICase(url.host) {
                way = " via \(String(decoding: route.host, as: UTF8.self)):\(route.port)"
            }
            return TransferError(code == ETIMEDOUT ? .timedOut : .couldNotConnect,
                                 "Failed to connect to \(host):\(url.port)\(way) after \(elapsed) ms: Could not connect to server", systemError: code)
        }
    }

    private func announce(_ announcement: ClientAnnouncement, on connection: Connection, deadline: Deadline) throws(TransferError) {
        // (What follows doesn't wait for this to be acknowledged.)
        connection.prepareToUpload(of: 0)
        do { try connection.send(announcement.line(for: connection.descriptor).span.bytes, RawSpan(), until: Self.setupDeadline(deadline)) } catch {
            throw TransferError(.sendError, "Send failure")
        }
    }

    /// The TLS handshake with an `https` proxy.
    private func secureProxy(
        _ connection: Connection, _ options: TransferOptions, _ hop: borrowing Hop, deadline: Deadline, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) {
        guard let proxy = hop.proxy, proxy.kind == .https else { return }
        // (Whether it was trusted or not.)
        defer { showCertificates(options, handler: &handler, info: &info) }
        try secure(connection, [UInt8](copying: proxy.url.host), proxy.tls, for: options, isProxy: true, deadline: Self.setupDeadline(deadline))
    }

    /// The TLS handshake with the server `name`, and the judgement of its certificate.
    ///
    /// - Parameter resumes: Whether it may go on with a session kept for the connection's route, which is the server's and not a proxy's.
    private func secure(
        _ connection: Connection, _ name: [UInt8], _ tls: TLSOptions, for options: TransferOptions, isProxy: Bool = false, resumes: Bool = false, deadline: Deadline
    ) throws(TransferError) {
        var protocols: [[UInt8]] = []
        if tls.offersProtocols {
            if tls.offersHTTP2 { protocols.append([UInt8]("h2".utf8)) }
            protocols.append([UInt8]("http/1.1".utf8))
        }
        guard tls.maximumVersion >= .tls1_2 else { throw TransferError(.tlsConnectError, "TLS connect error: no protocols available (swurl has TLS 1.2 and 1.3)") }
        guard tls.minimumVersion <= tls.maximumVersion else {
            throw TransferError(.tlsConnectError, "The oldest version of TLS accepted is newer than the newest offered")
        }
        var configuration = TLSClientConfiguration(
            serverName: String(decoding: name, as: UTF8.self), applicationProtocols: protocols, minimumVersion: tls.minimumVersion == .tls1_3 ? .tls1_3 : .tls1_2,
            maximumVersion: tls.maximumVersion == .tls1_3 ? .tls1_3 : .tls1_2
        )
        try tls.choices.apply(to: &configuration)
        configuration.serverKeyUsage = .asOpenSSL
        configuration.keyLog = context.keyLog
        configuration.identity = try identity(tls)
        configuration.requestsCertificateStatus = tls.asksStatus
        if resumes {
            connection.prepareToResume(&configuration, tls, context)
            // (Only with a protocol agreed on, as curl does it.)
            if maySendEarly, connection.proxyTLS == nil, connection.offeredSession?.applicationProtocol != nil {
                configuration.offersEarlyData = true
                if connection.startDeferred(configuration) {
                    connection.setupDeadline = deadline
                    return
                }
            }
        }
        try connection.secure(configuration, until: deadline) { chain throws(Connection.CertificateRefusal) in
            try self.verify(chain, status: connection.tls!.session.certificateStatus, host: name, tls, for: options, isProxy: isProxy)
        }
    }

    /// The client's certificate and key, read for the first connection and kept for the others, until the files are replaced.
    func identity(_ options: TLSOptions) throws(TransferError) -> TLSClientIdentity? {
        guard let certificate = options.clientCertificate else { return nil }
        return try (context.identities ?? ownIdentities).value(for: certificate) { files throws(TransferError) in try certificate.load(reading: &files) }
    }

    /// Judges a server's certificates, by roots read for the first and kept for the others, until the files are replaced.
    ///
    /// - Parameter transfer: What the connection is made for, which may want to know how that went.
    package func verify(
        _ chain: [[UInt8]], status: [UInt8]?, host: [UInt8], _ options: TLSOptions, for transfer: TransferOptions, isProxy: Bool = false
    ) throws(Connection.CertificateRefusal) {
        let isWanted = transfer.wantsCertificates
        if options.verifies {
            do throws(Connection.CertificateRefusal) {
                let path = try context.trust.verify(chain, status: status, host: host, options)
                if isWanted { certificates = ServerCertificates(chain, host: host, foundGoodBy: path, isProxy: isProxy) }
            } catch {
                // (Without either it's the roots that were no good, and nothing was found out.)
                if isWanted, let problem = error.problem { certificates = ServerCertificates(chain, host: host, refusedFor: problem, isProxy: isProxy) }
                if isWanted, let path = error.path { certificates = ServerCertificates(chain, host: host, foundGoodBy: path, isProxy: isProxy) }
                throw error
            }
        } else {
            if isWanted { certificates = ServerCertificates(unchecked: chain, host: host, isProxy: isProxy) }
            // (Nobody is trusted then, to vouch for the certificate either.)
            if options.asksStatus { try TrustedRoots.verifyStatus(status, chain, CertificateVerifier(trustStore: TrustStore())) }
        }
        try options.checkPin(chain)
    }

    /// Tells `handler` and `info` what the other end showed of itself, if that's wanted and it came to that.
    ///
    /// - Parameter connection: One that's secure now: a session that it goes on with was given for certificates, too, and nobody asked about them here.
    func showCertificates(of connection: Connection? = nil, _ options: TransferOptions, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo) {
        guard options.wantsCertificates else { return }
        if let connection, connection.isResumed, let host = connection.route.securedName {
            certificates = connection.route.security.verifies ? ServerCertificates(connection.serverChain, host: host, foundGoodBy: nil, isProxy: false, isResumed: true)
                : ServerCertificates(unchecked: connection.serverChain, host: host, isProxy: false, isResumed: true)
        }
        guard let certificates else { return }
        self.certificates = nil
        if certificates.isProxy { info.proxyCertificates = certificates } else { info.certificates = certificates }
        handler.didReceiveCertificates(certificates)
    }

    /// Asks the proxy for a way through to `route`'s server (RFC 9110 §9.3.6), again if it wants to know who's asking.
    ///
    /// - Returns: `false` if it's to be asked again on another connection.
    private func openTunnel(
        on connection: Connection, _ route: Route, _ options: TransferOptions, _ hop: borrowing Hop, tries: inout Int, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> Bool {
        tries &+= 1
        hop.authentication?.prepareTunnel(to: route.tunnel.span.bytes)
        if let failure = hop.authentication?.takeFailure() { handler.didSecure(failure) }
        let proxy = hop.proxy!
        var request: [UInt8] = []
        // (Enough for all of it: one that grew would leave the credentials where it was.)
        request.reserveCapacity(proxy.headers.reduce(256 &+ route.tunnel.count &* 2 &+ (hop.authentication?.proxy.value.count ?? 0) &+ options.request.userAgent.count) {
            $0 &+ $1.line.count &+ 4
        })
        defer { secureZero(&request) }
        request.append(contentsOf: "CONNECT ".utf8)
        request.append(contentsOf: route.tunnel)
        request.append(contentsOf: proxy.kind == .http1_0 ? " HTTP/1.0\r\n".utf8 : " HTTP/1.1\r\n".utf8)
        if proxy.header("Host") == nil {
            request.append(contentsOf: "Host: ".utf8)
            request.append(contentsOf: route.tunnel)
            request.append(contentsOf: "\r\n".utf8)
        }
        if let authorization = hop.authentication?.proxy.value, !authorization.isEmpty {
            request.append(contentsOf: "Proxy-Authorization: ".utf8)
            request.append(contentsOf: authorization)
            request.append(contentsOf: "\r\n".utf8)
        }
        if !options.request.userAgent.isEmpty, proxy.header("User-Agent") == nil {
            request.append(contentsOf: "User-Agent: ".utf8)
            request.append(contentsOf: options.request.userAgent)
            request.append(contentsOf: "\r\n".utf8)
        }
        if proxy.header("Proxy-Connection") == nil { request.append(contentsOf: "Proxy-Connection: Keep-Alive\r\n".utf8) }
        for header in proxy.headers where header.kind != .removal {
            header.append(to: &request)
            // (curl writes these fields another way than a request's: a blank after the colon.)
            if header.kind == .empty { request.replaceSubrange((request.count - 2)..., with: " \r\n".utf8) }
        }
        request.append(contentsOf: "\r\n".utf8)
        handler.willSend(request.span.bytes)
        var answer = ResponseReader(), relay = TunnelHead()
        var expectations = ResponseReader.Expectations()
        expectations.isTunnel = true
        expectations.authenticates = hop.authentication != nil
        answer.authentication = hop.authentication
        answer.reset(expectations)
        var unused = TransferInfo()
        do throws(SocketFailure) {
            try connection.send(request.span.bytes, RawSpan(), until: deadline)
            // The head is all that's wanted: a refusal's body isn't shown.
            while answer.finalStatus == 0 || hop.authentication?.asksAgain ?? false && !answer.isDone {
                if !deadline.isNone, now() >= deadline.time { throw .timedOut }
                guard try connection.receive(until: deadline) > 0 else { throw .system(0) }
                do throws(TransferError) { try answer.process(&connection.received, handler: &relay, info: &unused) } catch { throw .transfer(error) }
            }
        } catch {
            throw switch error {
            case .timedOut: TransferError.lateTunnel
            case let .transfer(reason): reason
            default: TransferError(.receiveError, "Proxy CONNECT aborted")
            }
        }
        info.connectStatus = answer.finalStatus
        info.headerByteCount &+= relay.bytes.count
        handler.didOpenTunnel(relay.bytes.span.bytes)
        // (A proxy may call every answer stale: it has had enough of them.)
        if hop.authentication?.asksAgain ?? false, tries < Self.maximumTunnelTryCount {
            guard answer.isPersistent, connection.received.isEmpty else { return false }
            return try openTunnel(on: connection, route, options, hop, tries: &tries, deadline: deadline, handler: &handler, info: &info)
        }
        guard answer.finalStatus / 100 == 2 else { throw TransferError(.couldNotConnect, "CONNECT tunnel failed, response \(answer.finalStatus)") }
        // Whatever follows the head is the server's, which hasn't been spoken to yet.
        guard connection.received.isEmpty else { throw TransferError(.receiveError, "Proxy CONNECT answered with more than a head") }
        return true
    }
}

extension SocketFailure {
    /// The other end is gone.
    var isDisconnection: Bool {
        switch self {
        case let .system(code): code == 0 || code == EPIPE || code == ECONNRESET || code == ENOTCONN
        // (TLS calls an end without its goodbye that.)
        case .tls(.truncated): true
        default: false
        }
    }
}

public extension HTTPURLError {
    /// curl's words for it (`curl_url_strerror`).
    var curlDescription: String {
        switch self {
        case .empty, .emptyHost: "No host present"
        case .tooLong: "Malformed input to a URL function"
        case .missingScheme: "No scheme part in the URL"
        case .unsupportedScheme: "Unsupported URL scheme"
        case .invalidSlashes: "Unsupported number of slashes following scheme"
        case .backslash: "Found a backslash where a forward slash was expected"
        case .invalidPort: "Port number was not a decimal number between 0 and 65535"
        case .invalidIPv6: "Bad IPv6 address"
        case .invalidHost, .internationalizedHost: "Bad hostname"
        case .invalidUser: "Bad login part"
        case .invalidPassword: "Bad login part"
        case .invalidPath: "Bad path"
        case .invalidQuery: "Bad query"
        case .invalidFragment: "Bad fragment"
        }
    }
}

/// Keeps a proxy's answer to `CONNECT`.
private struct TunnelHead: ~Copyable, ResponseHandler {
    var bytes: [UInt8] = []

    mutating func receiveHead(_: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
        self.bytes.append(copying: bytes)
        return .discard
    }

    mutating func receiveBody(_: RawSpan) throws(TransferError) {}
}
