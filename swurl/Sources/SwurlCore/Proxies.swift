internal import Bytes
public import HTTPBytes

/// A proxy (`-x`, `--socks5`, `http_proxy`).
public struct ProxyOptions: Sendable {
    /// What it speaks.
    public enum Kind: Sendable {
        case http
        /// `--proxy1.0`: a `CONNECT` says HTTP/1.0.
        case http1_0
        /// Through TLS with the proxy itself: HTTP/1.1, or HTTP/2 if ``ProxyOptions/tls`` offers that and the proxy chooses it (`--proxy-http2`).
        case https
        /// The name is resolved here (IPv4 only), or by the proxy.
        case socks4, socks4a
        /// The same with IPv6 and passwords: `socks5://`, `socks5h://`.
        case socks5, socks5Hostname

        public var isSocks: Bool { self != .http && self != .http1_0 && self != .https }
    }

    /// Where it is, written as an `http` URL whatever it speaks. A name and password in the one it's made with aren't kept here:
    /// ``Credentials/init(in:)`` reads them.
    public private(set) var url: HTTPURL
    public var kind = Kind.http
    /// `-p`: a tunnel for `http` URLs too.
    public var tunnels = false
    /// `--proxy-header`: for the proxy alone. (The request's own never go to it when there's a tunnel.)
    public var headers: [CustomHeader] = [] {
        didSet { headersHaveCredentials = CustomHeader.haveCredentials(headers) }
    }

    /// As ``RequestOptions/headersHaveCredentials``.
    private(set) var headersHaveCredentials = false
    public var credentials: Credentials?
    /// As ``RequestOptions/schemes``.
    public var schemes: AuthenticationSchemes
    /// As ``RequestOptions/negotiation``.
    public var negotiation = NegotiationOptions()
    /// How an `https` proxy is judged, and told who's there: nothing of the server's.
    public var tls = TLSOptions()

    public init(url: consuming HTTPURL, credentials: Credentials? = nil, schemes: AuthenticationSchemes = .basic) {
        url.removeUserInfo()
        self.url = url
        self.credentials = credentials
        self.schemes = schemes
    }
}

extension ProxyOptions {
    /// Who Negotiate is for, if it may be used.
    var negotiationTarget: NegotiationTarget? { schemes.contains(.negotiate) ? NegotiationTarget(negotiation, url) : nil }

    /// Whether there's anything to tell it of who's asking.
    var asksWhoIsThere: Bool { credentials != nil || schemes.contains(.negotiate) }

    /// As ``RequestOptions/header(_:)``.
    func header(_ name: StaticString) -> CustomHeader? { CustomHeader.first(name, in: headers) }
}

/// Which proxy a URL goes through. Asked for every hop: a redirect can lead to a host that's reached directly, or from one.
public struct ProxySettings: Sendable {
    /// For `http` URLs, and for `https` ones.
    public var plain: ProxyOptions?, secure: ProxyOptions?
    /// `--preproxy`: a SOCKS proxy the other one is reached through, or every server if there's no other.
    public var first: ProxyOptions?
    /// `no_proxy`'s entries, separated by commas or spaces: names (and everything under them), addresses, `address/bits`, or `*`.
    public var bypassed: [UInt8] = []

    public init() {}

    /// The SOCKS proxy on the way to `url`, and the HTTP proxy after it.
    func proxies(for url: borrowing HTTPURL) -> (socks: ProxyOptions?, http: ProxyOptions?) {
        let proxy = url.scheme == .https ? secure : plain
        guard proxy != nil || first != nil, !bypasses([UInt8](copying: url.host)) else { return (nil, nil) }
        if let proxy, proxy.kind.isSocks { return (proxy, nil) }
        return (first, proxy)
    }

    private func bypasses(_ host: [UInt8]) -> Bool {
        for entry in bypassed.split(whereSeparator: { $0 == UInt8(ascii: ",") || $0.isASCIIBlank }) {
            var name = Array(entry)
            if name == [UInt8(ascii: "*")] { return true }
            if let matches = Self.block(name, contains: host) {
                if matches { return true }
                continue
            }
            if name.first == UInt8(ascii: ".") { name.removeFirst() }
            name = [UInt8](copying: HTTPHost.withoutBrackets(name.span.bytes))
            guard !name.isEmpty, name.count <= host.count,
                  host.span.bytes.extracting(droppingFirst: host.count - name.count).equalsIgnoringASCIICase(name.span.bytes) else { continue }
            if name.count == host.count || host[host.count - name.count - 1] == UInt8(ascii: ".") { return true }
        }
        return false
    }

    /// Whether `host` is in the block `text` writes as `address/bits`; `nil` if `text` isn't one.
    private static func block(_ text: [UInt8], contains host: [UInt8]) -> Bool? {
        guard let slash = text.lastIndex(of: UInt8(ascii: "/")), let bits = HTTPToken.decimal(text.span.bytes.extracting(droppingFirst: slash + 1)) else { return nil }
        let network = [UInt8](copying: HTTPHost.withoutBrackets(text.span.bytes.extracting(0..<slash)))
        guard let block = IPAddress(parsing: network.span.bytes) else { return nil }
        guard bits <= block.bitWidth, let address = IPAddress(parsing: host.span.bytes) else { return false }
        return address.isInBlock(block, prefixLength: bits)
    }
}

extension Authentication {
    /// Has a proxy be told who's asking.
    ///
    /// - Parameter isSameAsBefore: Whether it's the proxy that was told last, if any was: another knows nothing of its nonce.
    func ask(_ proxy: ProxyOptions, isSameAsBefore: Bool) {
        self.proxy.wanted = proxy.schemes
        self.proxy.isOverridden = proxy.header("Proxy-Authorization") != nil
        self.proxy.change(credentials: proxy.credentials, bearer: nil, target: proxy.negotiationTarget, isSameOrigin: isSameAsBefore)
    }
}
