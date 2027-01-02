internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import HTTPBytes

/// Where a transfer goes: its URL, then wherever each response leads, with the request that changes on the way. No I/O: ``Client`` follows it one
/// request at a time, and ``ParallelClient`` many side by side.
///
/// (Noncopyable: a copy would retain all of the options' arrays, a twentieth of the instructions of a small request on a kept connection.)
struct TransferCourse: ~Copyable {
    private var first: HTTPURL
    private let hasCustomAuthorization: Bool
    /// `.netrc`'s text, once read.
    private var netrc: SecretBytes?
    /// The URL to ask for next.
    private(set) var current: HTTPURL
    /// What the user chose, for the whole transfer.
    let options: TransferOptions
    /// What's decided for the request to ``current``.
    private(set) var hop: Hop
    var writer: RequestHeadWriter
    private(set) var deadline = Deadline.none

    /// - Parameter supplied: The body's source as an earlier try has it, which is the transfer's already.
    init(_ url: HTTPURL, _ options: TransferOptions, supplied: SuppliedBody? = nil) {
        hasCustomAuthorization = options.request.header("Authorization") != nil
        writer = RequestHeadWriter(options: options.$request, kind: options.request.kind, body: options.request.body)
        writer.referer = options.request.referer
        if case let .source(source, _) = options.request.body { writer.supplied = supplied ?? SuppliedBody(source, byteCount: options.request.body.byteCount) }
        if options.isWebSocket || options.pacing.isActive {
            var options = options
            if options.isWebSocket { writer = Self.askForWebSocket(in: &options, insteadOf: writer) }
            // The same places see to both.
            if options.pacing.isActive { options.reportsProgress = true }
            self.options = options
        } else {
            self.options = options
        }
        hop = Hop(beforeAll: self.options)
        first = url
        current = url
    }

    /// Has a WebSocket asked for: by HTTP/1.1, whatever was chosen, and with nothing that would be about a response's body. What's to be sent goes out once it's there.
    ///
    /// - Returns: What writes that request.
    private static func askForWebSocket(in options: inout TransferOptions, insteadOf writer: RequestHeadWriter) -> RequestHeadWriter {
        var request = options.request, messages = RequestBody.none
        if request.kind == .put { messages = request.body }
        if case .source = messages {
            messages = .none
            writer.supplied?.end()
        }
        if request.kind != .head { request.commandKind = .get }
        (request.version, request.body, request.condition) = (.http1_1, .none, [])
        (request.acceptsCompression, request.acceptsTransferCompression) = (false, false)
        options.request = request
        (options.http3, options.assumesHTTP2, options.tls.offersHTTP2, options.sendsEarlyData) = (.never, false, false, false)
        // (Both are about `https`, and a WebSocket is followed nowhere.)
        (options.strictHosts, options.alternatives, options.redirects.follows) = (nil, nil, false)
        var asking = RequestHeadWriter(options: options.$request, kind: request.kind, body: .none)
        asking.referer = request.referer
        asking.webSocket = WebSocketExchange(sending: messages)
        return asking
    }

    /// Before the first request.
    ///
    /// - Parameter time: Since when its time counts, if that's not from now on.
    mutating func begin(_ info: inout TransferInfo, since time: UInt64? = nil) throws(TransferError) {
        info.begun = now()
        info.started = time ?? info.begun
        deadline = .limit(options.connection.transferTimeout, from: info.started)
        if let strictHosts = options.strictHosts {
            first = strictHosts.secured(first)
            current = first
        }
        try check(current, options.schemes)
        try chooseCredentials(isSameOrigin: true)
    }

    /// Refuses what the user doesn't want asked for.
    private func check(_ url: borrowing HTTPURL, _ schemes: URLSchemes, isRedirect: Bool = false) throws(TransferError) {
        if options.refusesUserInfo, url.user != nil { throw TransferError(.loginDenied, "URL rejected: Credentials was passed in the URL when prohibited") }
        guard schemes.allows(url.scheme, isWebSocket: options.isWebSocket) else {
            throw TransferError(.unsupportedProtocol, "Protocol \"\(URLSchemes.name(url.scheme, isWebSocket: options.isWebSocket))\" is disabled\(isRedirect ? " (in redirect)" : "")")
        }
    }

    /// Who asks ``current``: whom the user named, if it's the origin that's for, or else the URL's own, or `.netrc`'s.
    private mutating func chooseCredentials(isSameOrigin: Bool) throws(TransferError) {
        let isTrusted = writer.trust.sendsSecrets, bearer = isTrusted ? options.request.bearer : nil
        var credentials = isTrusted ? options.request.credentials : nil
        if credentials == nil {
            credentials = Credentials(in: current)
            if let netrc = options.request.netrc, bearer == nil, let found = try lookUp(credentials, netrc) { credentials = found }
        }
        writer.signature = nil
        if let signing = options.request.signing, let credentials, !(isTrusted && hasCustomAuthorization) {
            guard !options.keepsPath else { throw TransferError(.badArgument, "Cannot use sigv4 authentication with path-as-is flag") }
            writer.signature = try AWSSignature(signing, credentials: credentials, host: current.host)
        }
        // (Never to another origin, whoever else may have credentials: a token is the user's, and may be theirs to act with.)
        let target = options.request.schemes.contains(.negotiate) && writer.trust.isFirstOrigin ? NegotiationTarget(options.request.negotiation, current) : nil
        let isAsked = credentials != nil || bearer != nil || target != nil
        guard isAsked || writer.authentication != nil else { return }
        let authentication = writer.authentication ?? Authentication()
        authentication.server.wanted = options.request.schemes
        authentication.server.change(credentials: credentials, bearer: bearer, target: target, isSameOrigin: isSameOrigin)
        // (A header of the user's goes where their credentials do.)
        authentication.server.isOverridden = isTrusted && hasCustomAuthorization
        writer.authentication = authentication
    }

    /// `.netrc`'s credentials for ``current``; `nil` for those there are already.
    private mutating func lookUp(_ own: Credentials?, _ options: NetrcOptions) throws(TransferError) -> Credentials? {
        // (What a URL says is only completed, if the file is optional.)
        if options.isOptional, let own, !own.user.isEmpty, own.password.byteCount > 0 { return nil }
        let found: Credentials?
        do throws(Netrc.Failure) {
            if netrc == nil { netrc = try Netrc.read(options.path) }
            found = try Netrc.credentials(for: current.host, user: own?.user, in: netrc!)
        } catch {
            if options.isOptional { return nil }
            throw TransferError(.readError, ".netrc error: \(error == .syntax ? "syntax error" : "no such file")")
        }
        return found
    }

    /// Before the request to ``current``.
    mutating func beginHop(_ info: inout TransferInfo) {
        info.requestStarted = now()
        let previous = hop.$proxy
        hop = Hop(to: current, options, authentication: writer.authentication)
        if !hop.$proxy.isNone || !previous.isNone { chooseProxyCredentials(after: previous.wrappedValue) }
        if options.alternatives != nil { writer.alternative = hop.alternative }
        info.resetCounts()
        info.isSessionResumed = false
        info.redirectURL.removeAll(keepingCapacity: true)
    }

    /// Who asks the proxy of the hop at hand, if it has one.
    ///
    /// - Parameter previous: The proxy of the hop before, if that had one: another knows nothing of its nonce.
    @inline(never) private mutating func chooseProxyCredentials(after previous: ProxyOptions?) {
        writer.proxy = hop.proxy
        guard let proxy = hop.proxy, proxy.asksWhoIsThere || writer.authentication != nil else { return }
        let authentication = writer.authentication ?? Authentication()
        authentication.ask(proxy, isSameAsBefore: previous.map { $0.url.hasSameOrigin(as: proxy.url) } ?? true)
        writer.authentication = authentication
        hop.authentication = authentication
    }

    /// Makes the request to ``current``, and waits for its response.
    mutating func exchange(
        by client: Client, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) { try client.exchange(current, options, hop, &writer, deadline: deadline, handler: &handler, info: &info) }

    /// Gets the request to ``current`` ready to go out on `connection`: its head in `client`'s ``Client/head``, and `reader` for its response.
    mutating func prepareRequest(
        on connection: Connection, isReused: Bool, _ client: Client, _ reader: inout ResponseReader, handler: inout some TransferObserver & ~Copyable,
        info: inout TransferInfo
    ) throws(TransferError) -> RequestFraming {
        if options.wantsDetails { client.describe(current, options, writer.kind, &info) }
        var expectations = client.expectations(of: current, options, writer, &reader)
        expectations.isReused = isReused
        let framing = try client.prepareRequest(current, options, hop, &writer, on: connection, &expectations, handler: &handler, info: &info)
        reader.reset(expectations)
        return framing
    }

    /// Whether it's held to a speed, by leaving its connection alone for a while: no other's may be on it.
    var isAlone: Bool { options.pacing.holdsBack }

    /// Whether requests to ``current`` may turn out to share one connection.
    var mayBeShared: Bool { (hop.wantsHTTP3 || !isAlone) && hop.mayShareConnection(to: current, options) }

    /// Whether a connection will do for the request to ``current``.
    ///
    /// - Parameter route: ``route``, or `nil` when the hop ``Hop/isDirect``.
    func isServed(by connection: Connection, _ route: Route?) -> Bool { hop.isServed(by: connection, to: current, options, route) }

    /// Where a connection for ``current`` is to lead: over QUIC, if that's wanted, though TCP may turn out to be what there is.
    var route: Route { hop.route(to: current, options) }

    /// Goes on from a response.
    ///
    /// - Parameters:
    ///   - location: The response's `Location`, or empty.
    ///   - consumedStream: Whether some of the request's body came from a source that can't be read again.
    /// - Returns: Whether another request follows, to ``current``.
    mutating func follow(
        _ location: [UInt8], consumedStream: Bool, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> Bool {
        if let authentication = writer.authentication, authentication.asksAgain { return try askAgain(consumedStream: consumedStream, handler: &handler, info: &info) }
        guard info.status / 100 == 3, !location.isEmpty else { return false }
        var next: HTTPURL
        do {
            next = try current.resolving(location.span.bytes, options: options.keepsPath ? [.redirect, .pathAsIs] : .redirect, asciiHost: InternationalName.ascii)
        } catch {
            guard options.redirects.follows else { return false }
            // Schemes curl knows and doesn't follow a redirect to.
            if error == .unsupportedScheme, let scheme = HTTPURL.scheme(of: location.span.bytes), scheme.equalsIgnoringASCIICase("file") {
                throw TransferError(.unsupportedProtocol, "Protocol \"file\" is disabled (in redirect)")
            }
            if error == .internationalizedHost { throw .rejectedURL(error) }
            throw TransferError(error == .unsupportedScheme ? .unsupportedProtocol : .malformedURL,
                                "The redirect target URL could not be parsed: \(error.curlDescription)")
        }
        if options.wantsDetails { info.redirectURL.append(copying: next.bytes) }
        guard options.redirects.follows else { return false }
        if let strictHosts = options.strictHosts { next = strictHosts.secured(next) }
        guard options.redirects.maximumCount < 0 || info.redirectCount < options.redirects.maximumCount else {
            throw TransferError(.tooManyRedirects, "Maximum (\(options.redirects.maximumCount)) redirects followed")
        }
        info.redirectCount &+= 1
        handler.willFollow(next)
        changeRequest(after: info.status)
        try writer.checkBodyIsWhole(consumedStream: consumedStream)
        // Secrets go to the origin they were given for, however the chain got there. Where none do, a URL's own are used:
        // a `Location`'s, or those of the URL before that a relative one goes on from.
        writer.trust.isFirstOrigin = next.hasSameOrigin(as: first)
        writer.trust.sendsSecrets = writer.trust.isFirstOrigin || options.redirects.trustsEveryHost
        refer(from: current, &info)
        try check(next, options.schemes, isRedirect: true)
        try check(next, options.redirectSchemes, isRedirect: true)
        let isSameOrigin = next.hasSameOrigin(as: current)
        current = next
        try chooseCredentials(isSameOrigin: isSameOrigin)
        return true
    }

    /// The same request again, with what the server wanted to know. It counts as a redirect, as curl has it.
    private mutating func askAgain(
        consumedStream: Bool, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> Bool {
        guard options.redirects.maximumCount < 0 || info.redirectCount < options.redirects.maximumCount else {
            throw TransferError(.tooManyRedirects, "Maximum (\(options.redirects.maximumCount)) redirects followed")
        }
        info.redirectCount &+= 1
        handler.willFollow(current)
        try writer.checkBodyIsWhole(consumedStream: consumedStream)
        refer(from: current, &info)
        return true
    }

    /// `;auto`: the next request says which URL it comes from.
    private mutating func refer(from url: borrowing HTTPURL, _ info: inout TransferInfo) {
        guard options.request.refersAutomatically else { return }
        writer.referer = Self.referer(url)
        info.referer = writer.referer
    }

    /// How a redirect's status changes the request (curl's rules, which are the browsers'): 301 and 302 turn a POST into a
    /// GET, 303 anything but HEAD, 307 and 308 nothing.
    private mutating func changeRequest(after status: Int) {
        let becomesGet = switch status {
        case 301: writer.kind == .post && !options.redirects.keepsPost301
        case 302: writer.kind == .post && !options.redirects.keepsPost302
        case 303: !(writer.kind == .post && options.redirects.keepsPost303)
        default: false
        }
        guard becomesGet else { return }
        // (Another method than these four is what the request is, not another word for it.)
        if options.redirects.dropsCustomMethod || writer.kind == .other { writer.options.customMethod = nil }
        guard writer.kind != .head else { return }
        writer.kind = .get
        writer.body = .none
        writer.supplied?.end()
    }

    /// `url` as a `Referer`: without credentials and fragment.
    private static func referer(_ url: borrowing HTTPURL) -> [UInt8] {
        var bytes = (try? [UInt8](alignedByteCapacity: url.byteCountWithoutUserInfo, writing: { writer throws(BytesError) in try url.writeWithoutUserInfo(to: &writer) })) ?? []
        if let fragment = url.fragment { bytes.removeLast(fragment.byteCount &+ 1) }
        return bytes
    }
}
