internal import Bytes
internal import HTTPBytes

/// What's decided for one request of a transfer: which proxies are on its way, which versions may be spoken, and where its connection leads. Each request has its own, made from what the user
/// chose: a redirect may lead to where all of it is different, and nothing has to be put back first.
///
/// What the user chose, ``TransferOptions``, stays as it is for the whole transfer. Whoever needs to know one of these is given the hop too, and doesn't look there.
///
/// (Noncopyable: copies that nobody asked for cost a small request on a kept connection some 600 instructions. Its members have no usual values, so that the compiler asks for a new one
/// wherever a hop is made, and in the copy.)
struct Hop: ~Copyable {
    /// The proxy its server is asked through, if any; and the SOCKS proxy before that, or alone.
    @SharedOptional private(set) var proxy: ProxyOptions?
    @SharedOptional private(set) var socks: ProxyOptions?
    /// Whether there's any: then `localhost` isn't this machine, and nothing goes over QUIC.
    private(set) var isProxied: Bool
    /// Who's asking: a proxy may have to know before there's a way through it. (The transfer's, and its next hop's too: what a server or a proxy wanted to know isn't forgotten.)
    var authentication: Authentication?
    /// How TLS is to be with the server, which is the user's own object unless an alternative service says what's offered.
    @Shared private(set) var tls: TLSOptions
    private(set) var http3: HTTP3Use
    /// Whether its server is asked over QUIC. (Not through a proxy, which would have to pass datagrams on.)
    private(set) var wantsHTTP3: Bool
    /// Where its connection leads instead of to the URL's server, if it does: by `--connect-to`, or to an alternative service.
    private(set) var target: ConnectionOptions.Route?
    /// `Alt-Used`: that alternative service, `host:port`; empty for none.
    private(set) var alternative: [UInt8]
    /// Whether nothing but the URL has a say in where it leads (no proxy, no ``target``, no zone): its ``Route`` needn't be made to find a connection for it.
    private(set) var isDirect: Bool

    /// Before a transfer's first request, when nothing has been decided.
    init(beforeAll options: borrowing TransferOptions) {
        _tls = options.$tls
        http3 = options.http3
        (isProxied, authentication, wantsHTTP3, alternative, isDirect) = (false, nil, false, [], true)
    }

    /// The same once more, for whoever makes its connection on another thread.
    init(copying other: borrowing Hop) {
        _proxy = other.$proxy
        _socks = other.$socks
        _tls = other.$tls
        (isProxied, authentication, http3, wantsHTTP3, target) = (other.isProxied, other.authentication, other.http3, other.wantsHTTP3, other.target)
        (alternative, isDirect) = (other.alternative, other.isDirect)
    }

    /// Decides it all for a request to `url`.
    ///
    /// - Parameter authentication: The transfer's, if it has one.
    init(to url: borrowing HTTPURL, _ options: borrowing TransferOptions, authentication: Authentication?) {
        _tls = options.$tls
        http3 = options.http3
        (isProxied, self.authentication, wantsHTTP3, alternative, isDirect) = (false, authentication, false, [], false)
        target = Self.connectTo(url, options)
        if !options.$proxies.isNone { chooseProxies(options.proxies!, for: url, isWebSocket: options.isWebSocket) }
        if let alternatives = options.alternatives, url.scheme == .https, target == nil { chooseAlternative(alternatives, to: url, mayBeHTTP3: options.acceptsAlternativeHTTP3) }
        isDirect = !isProxied && target == nil && url.zoneID == nil
        // (QUIC has TLS 1.3 only: kept from it, another protocol's connection is tried, unless there's to be none.)
        wantsHTTP3 = http3 != .never && !isProxied && url.scheme == .https && options.connection.way.unixSocketPath.isEmpty && (tls.maximumVersion == .tls1_3 || http3 == .only)
    }

    /// Where `--connect-to` leads instead of to `url`'s server, if anywhere.
    private static func connectTo(_ url: borrowing HTTPURL, _ options: borrowing TransferOptions) -> ConnectionOptions.Route? {
        for route in options.connection.routes where route.port == 0 || route.port == url.port {
            if route.host.isEmpty || route.host.span.bytes.equalsIgnoringASCIICase(url.host) { return route }
        }
        return nil
    }

    @inline(never) private mutating func chooseProxies(_ proxies: ProxySettings, for url: borrowing HTTPURL, isWebSocket: Bool) {
        var (socks, proxy) = proxies.proxies(for: url)
        // A server named by --connect-to is one the proxy wouldn't find: a tunnel leads there.
        // (And so is a WebSocket's: what comes after its head are no requests.)
        if isWebSocket || target != nil { proxy?.tunnels = true }
        isProxied = proxy != nil || socks != nil
        (self.socks, self.proxy) = (socks, proxy)
    }

    /// Has `url`'s host asked where it last said it can be, if it did.
    ///
    /// What's only another version at the same place is tried beside the usual ones; another place is where the connection goes, as with
    /// `--connect-to`, and to nothing else.
    private mutating func chooseAlternative(_ alternatives: AlternativeServices, to url: borrowing HTTPURL, mayBeHTTP3: Bool) {
        var usual: [AlternativeServices.Version] = http3 == .only ? [] : tls.offersHTTP2 ? [.http2, .http1] : [.http1]
        if http3 != .never { usual.insert(.http3, at: 0) }
        let allowed = (http3 != .never || mayBeHTTP3) && !isProxied ? usual + [.http3] : usual.filter { $0 != .http3 }
        guard let service = alternatives.alternative(to: url.host, url.port, from: usual, allowing: allowed) else { return }
        if service.port == url.port, service.host.span.bytes.equalsIgnoringASCIICase(url.host) {
            if service.version == .http3, http3 == .never { http3 = .preferred }
            return
        }
        target = .init(host: [UInt8](copying: url.host), port: url.port, targetHost: service.host, targetPort: service.port)
        alternative = service.host + [UInt8](":\(service.port)".utf8)
        http3 = service.version == .http3 ? .only : .never
        // (A change makes another object of it.)
        if tls.offersHTTP2 != (service.version == .http2) { tls.offersHTTP2.toggle() }
    }
}

// MARK: - Which connections will do

extension Hop {
    /// Whether requests to `url` may turn out to share one connection.
    func mayShareConnection(to url: borrowing HTTPURL, _ options: borrowing TransferOptions) -> Bool {
        if wantsHTTP3 { return true }
        if url.scheme == .https { return tls.offersProtocols && tls.offersHTTP2 }
        guard let proxy else { return options.assumesHTTP2 }
        return options.assumesHTTP2 && proxy.tunnels || proxy.kind == .https && proxy.tls.offersHTTP2 && !proxy.tunnels
    }

    /// Where a connection for `url` is to lead: over QUIC, if that's wanted, though TCP may turn out to be what there is.
    func route(to url: borrowing HTTPURL, _ options: borrowing TransferOptions) -> Route {
        var route = plainRoute(to: url, options)
        route.isHTTP3 = wantsHTTP3
        return route
    }

    /// The same over TCP, whatever is wanted.
    func plainRoute(to url: borrowing HTTPURL, _ options: borrowing TransferOptions) -> Route {
        var host = [UInt8](copying: url.host), port = url.port, way = options.connection.way
        let securedName = url.scheme == .https ? host : nil
        if let zone = url.zoneID {
            host.append(UInt8(ascii: "%"))
            host.append(copying: zone)
        }
        if let target {
            if !target.targetHost.isEmpty { host = target.targetHost }
            if target.targetPort != 0 { port = target.targetPort }
        }
        // (A socket's path is the server's, in place of an address; a proxy has its own.)
        if isProxied { way.unixSocketPath = [] }
        var route = Route(host: host, port: port, way: way, securedName: securedName, socks: socks.map(SocksRoute.init), tls: securedName == nil ? nil : $tls,
                          assumesHTTP2: securedName == nil && options.assumesHTTP2)
        guard let proxy else { return route }
        // Through a proxy: any `http` URL on one connection, a tunnel for each `https` server.
        if securedName != nil || proxy.tunnels {
            route.tunnel = Client.authority(host, port)
            route.tunnelCredentials = proxy.credentials
            for header in proxy.headers { header.append(to: &route.tunnelFields) }
            // (Who's asking isn't said in any field given here.)
            if proxy.schemes.contains(.negotiate) { route.tunnelFields.append(ascii: "Proxy-Authorization: Negotiate") }
        } else {
            route.isProxy = true
        }
        (route.host, route.port) = ([UInt8](copying: proxy.url.host), proxy.url.port)
        if proxy.kind == .https { route.proxyTLS = proxy.tls }
        return route
    }

    /// Whether `connection` will do for a request to `url`: over QUIC only if that's wanted.
    ///
    /// - Parameter route: ``route(to:_:)``, or `nil` when it ``isDirect``.
    func isServed(by connection: Connection, to url: borrowing HTTPURL, _ options: borrowing TransferOptions, _ route: Route?) -> Bool {
        guard !options.isWebSocket, options.connection.terms.areMet(by: connection.terms), !connection.isNegotiated.server || authentication?.server.target != nil,
              !connection.isNegotiated.proxy || authentication?.proxy.target != nil else { return false }
        let made = connection.route
        guard made.isHTTP3 ? wantsHTTP3 : http3 != .only else { return false }
        if isDirect { return isLedTo(by: made, url, options) }
        guard var route else { preconditionFailure("The route isn't the URL's, and nobody has made it") }
        // (One that HTTP/3 fell back from will do.)
        route.isHTTP3 = made.isHTTP3
        return made == route
    }

    /// The same of its route where this one ``isDirect``, without making that.
    private func isLedTo(by route: Route, _ url: borrowing HTTPURL, _ options: borrowing TransferOptions) -> Bool {
        guard route.port == url.port, route.socks == nil, !route.isProxy, (route.securedName != nil) == (url.scheme == .https), route.tunnel.isEmpty, route.way == options.connection.way,
              route.host.span.bytes.equalsIgnoringASCIICase(url.host) else { return false }
        // With TLS, one made for this name (another may live at the same address), and judged as this one would be.
        guard let name = route.securedName else { return route.assumesHTTP2 == options.assumesHTTP2 }
        return name.span.bytes.equalsIgnoringASCIICase(url.host) && route.tls == $tls
    }
}
