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
    /// The transfer's, with the proxy of the hop at hand.
    private(set) var options: TransferOptions
    var writer: RequestHeadWriter
    private(set) var deadline = Deadline.none
    /// What the user chose, which an alternative service changes for a hop.
    private let usualHTTP3: HTTP3Use, usuallyOffersHTTP2: Bool, usualRouteCount: Int

    /// - Parameter supplied: The body's source as an earlier try has it, which is the transfer's already.
    init(_ url: HTTPURL, _ options: TransferOptions, supplied: SuppliedBody? = nil) {
        hasCustomAuthorization = options.request.header("Authorization") != nil
        writer = RequestHeadWriter(options: options.$request, kind: options.request.kind, body: options.request.body)
        writer.referer = options.request.referer
        if case let .source(source, _) = options.request.body { writer.supplied = supplied ?? SuppliedBody(source, byteCount: options.request.body.byteCount) }
        self.options = options
        usualHTTP3 = options.http3
        usuallyOffersHTTP2 = options.tls.offersHTTP2
        usualRouteCount = options.connection.routes.count
        // The same places see to both.
        if options.pacing.isActive { self.options.reportsProgress = true }
        first = url
        current = url
    }

    /// Before the first request: from now on its time counts.
    mutating func begin(_ info: inout TransferInfo) throws(TransferError) {
        info.started = now()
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
        let isAllowed = url.scheme == .https ? schemes.allowsHTTPS : schemes.allowsHTTP
        guard isAllowed else {
            throw TransferError(.unsupportedProtocol, "Protocol \"\(url.scheme == .https ? "https" : "http")\" is disabled\(isRedirect ? " (in redirect)" : "")")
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
        let isAsked = credentials != nil || bearer != nil
        guard isAsked || writer.authentication != nil else { return }
        let authentication = writer.authentication ?? Authentication()
        authentication.server.wanted = options.request.schemes
        authentication.server.change(credentials: credentials, bearer: bearer, isSameOrigin: isSameOrigin)
        // (A header of the user's goes where their credentials do.)
        authentication.server.isOverridden = isTrusted && hasCustomAuthorization
        writer.authentication = authentication
        options.authentication = authentication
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

    /// Has connections made for it hold servers back (``ParallelLimits/bodyWindow``).
    mutating func setBodyWindow(_ byteCount: Int) { options.bodyWindow = byteCount }

    /// Before the request to ``current``.
    mutating func beginHop(_ info: inout TransferInfo) {
        info.requestStarted = now()
        if let proxies = options.proxies {
            let previous = options.proxy
            (options.socks, options.proxy) = proxies.proxies(for: current)
            // A server named by --connect-to is one the proxy wouldn't find: a tunnel leads there.
            if options.proxy != nil, Client.connectTo(current, options) != nil { options.proxy!.tunnels = true }
            writer.proxy = options.proxy
            if let proxy = options.proxy, proxy.credentials != nil || writer.authentication != nil {
                let authentication = writer.authentication ?? Authentication()
                authentication.proxy.wanted = proxy.schemes
                authentication.proxy.isOverridden = proxy.header("Proxy-Authorization") != nil
                // (Another proxy knows nothing of this one's nonce.)
                authentication.proxy.change(credentials: proxy.credentials, bearer: nil, isSameOrigin: previous.map { $0.url.hasSameOrigin(as: proxy.url) } ?? true)
                writer.authentication = authentication
                options.authentication = authentication
            }
        }
        if let alternatives = options.alternatives { chooseAlternative(alternatives) }
        info.downloaded = 0
        info.uploaded = 0
        info.redirectURL.removeAll(keepingCapacity: true)
    }

    /// Has ``current``'s host asked where it last said it can be, if it did.
    ///
    /// What's only another version at the same place is tried beside the usual ones; another place is where the connection goes, as with
    /// `--connect-to`, and to nothing else.
    private mutating func chooseAlternative(_ alternatives: AlternativeServices) {
        options.http3 = usualHTTP3
        options.tls.offersHTTP2 = usuallyOffersHTTP2
        options.connection.routes.removeLast(options.connection.routes.count - usualRouteCount)
        writer.alternative = []
        guard current.scheme == .https, Client.connectTo(current, options) == nil else { return }
        var usual: [AlternativeServices.Version] = usualHTTP3 == .only ? [] : usuallyOffersHTTP2 ? [.http2, .http1] : [.http1]
        if usualHTTP3 != .never { usual.insert(.http3, at: 0) }
        let mayUseHTTP3 = usualHTTP3 != .never || options.acceptsAlternativeHTTP3
        let allowed = mayUseHTTP3 && options.proxy == nil && options.socks == nil ? usual + [.http3] : usual.filter { $0 != .http3 }
        guard let service = alternatives.alternative(to: current.host, current.port, from: usual, allowing: allowed) else { return }
        if service.port == current.port, service.host.span.bytes.equalsIgnoringASCIICase(current.host) {
            if service.version == .http3, usualHTTP3 == .never { options.http3 = .preferred }
            return
        }
        let host = [UInt8](copying: current.host)
        options.connection.routes.append(.init(host: host, port: current.port, targetHost: service.host, targetPort: service.port))
        writer.alternative = service.host + [UInt8](":\(service.port)".utf8)
        options.http3 = service.version == .http3 ? .only : .never
        options.tls.offersHTTP2 = service.version == .http2
    }

    /// Makes the request to ``current``, and waits for its response.
    mutating func exchange(
        by client: Client, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) { try client.exchange(current, options, &writer, deadline: deadline, handler: &handler, info: &info) }

    /// Gets the request to ``current`` ready to go out on `connection`: its head in `client`'s ``Client/head``, and `reader` for its response.
    mutating func prepareRequest(
        on connection: Connection, isReused: Bool, _ client: Client, _ reader: inout ResponseReader, handler: inout some TransferObserver & ~Copyable,
        info: inout TransferInfo
    ) throws(TransferError) -> RequestFraming {
        if options.wantsDetails { client.describe(current, options, writer.kind, &info) }
        var expectations = client.expectations(of: current, options, writer, &reader)
        expectations.isReused = isReused
        let framing = try client.prepareRequest(current, options, &writer, on: connection, &expectations, handler: &handler, info: &info)
        reader.reset(expectations)
        return framing
    }

    /// Whether nothing but the URL has a say in where it leads (no proxy, no `--connect-to`, no zone).
    var isDirect: Bool { options.proxy == nil && options.socks == nil && options.connection.routes.isEmpty && current.zoneID == nil }

    /// Whether it's held to a speed, by leaving its connection alone for a while: no other's may be on it.
    var isAlone: Bool { options.pacing.maximumDownloadRate > 0 || options.pacing.maximumUploadRate > 0 }

    /// Whether requests to ``current`` may turn out to share one connection.
    var mayBeShared: Bool {
        guard !Client.wantsHTTP3(current, options) else { return true }
        guard !isAlone else { return false }
        return current.scheme == .https ? options.tls.offersProtocols && options.tls.offersHTTP2 : options.assumesHTTP2 && (options.proxy?.tunnels ?? true) || options.proxy.map { $0.kind == .https && $0.tls.offersHTTP2 && !$0.tunnels } ?? false
    }

    /// Whether a connection leads to ``current``, over QUIC only if that's wanted.
    ///
    /// - Parameter route: ``route``, or `nil` when it ``isDirect``.
    func isServed(by connection: Route, _ route: Route?) -> Bool {
        guard var route else { return Client.leadsDirectly(connection, to: current, options, wantsHTTP3: Client.wantsHTTP3(current, options)) }
        guard connection.isHTTP3 || options.http3 != .only else { return false }
        // (One that HTTP/3 fell back from will do.)
        if route.isHTTP3 { route.isHTTP3 = connection.isHTTP3 }
        return connection == route
    }

    /// Where a connection for ``current`` is to lead: over QUIC, if that's wanted, though TCP may turn out to be what there is.
    var route: Route {
        var route = Client.route(to: current, options)
        route.isHTTP3 = Client.wantsHTTP3(current, options)
        return route
    }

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
            next = try current.resolving(location.span.bytes, options: options.keepsPath ? [.redirect, .pathAsIs] : .redirect)
        } catch {
            guard options.redirects.follows else { return false }
            // Schemes curl knows and doesn't follow a redirect to.
            if error == .unsupportedScheme, let scheme = HTTPURL.scheme(of: location.span.bytes), scheme.equalsIgnoringASCIICase("file") {
                throw TransferError(.unsupportedProtocol, "Protocol \"file\" is disabled (in redirect)")
            }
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
        if options.request.refersAutomatically { writer.referer = Self.referer(current) }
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
        if options.request.refersAutomatically { writer.referer = Self.referer(current) }
        return true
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
        if options.redirects.dropsCustomMethod { writer.options.customMethod = nil }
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
