internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTPBytes

/// How connections are made: curl's connection options.
public struct ConnectionOptions: Sendable {
    /// `-4`, `-6`.
    public enum Family: Sendable {
        case any, v4, v6
    }

    /// What has a say in where a connection leads, beside the URL and the proxies: one that was made by another way isn't used, and TLS' sessions aren't gone on with. It's compared whole, as
    /// part of a `Route`, so what's added here counts.
    package struct Way: Sendable, Equatable {
        package var localEnd: LocalEnd?, announcement: ClientAnnouncement?, unixSocketPath: [UInt8] = []
    }

    /// What's asked of a connection that says nothing of where it leads: one on other terms isn't used, but its sessions are, and it counts as its host's. Compared whole, too.
    package struct Terms: Sendable, Equatable {
        package var family = Family.any, trafficClass: Int32 = 0

        /// Whether a connection that was made on `other` terms will do.
        package func areMet(by other: Self) -> Bool {
            // (curl's rule: one for the same family, or any if nothing was asked for. What it got in the end isn't looked at.)
            var wanted = self
            if wanted.family == .any { wanted.family = other.family }
            return wanted == other
        }
    }

    package var way = Way(), terms = Terms()

    public var family: Family {
        get { terms.family }
        set { terms.family = newValue }
    }

    /// `--connect-timeout`; `nil` for the system's limit on connecting, and 5 minutes for what follows until there's a server to ask.
    public var connectTimeout: Duration?
    /// `-m`; `nil` for none.
    public var transferTimeout: Duration?
    /// `--happy-eyeballs-timeout-ms`: how long IPv6 is tried alone; `nil` for until it fails.
    public var happyEyeballsDelay: Duration? = .milliseconds(200)
    /// `--resolve HOST:PORT:ADDRESS[,ADDRESS]…`: addresses used instead of asking. `*` is any host.
    public var overrides: [AddressOverride] = []
    /// `--connect-to HOST:PORT:HOST:PORT`: another server, asked for the same thing. Empty and 0 stand for any.
    public var routes: [Route] = []
    /// `--unix-socket`.
    public var unixSocketPath: [UInt8] {
        get { way.unixSocketPath }
        set { way.unixSocketPath = newValue }
    }

    /// Keepalive probes after this many idle seconds (`--keepalive-time`); 0 for none (`--no-keepalive`).
    public var keepaliveSeconds: Int32 = 60
    /// Probes without an answer that end a connection (`--keepalive-cnt`); 0 for the system's number.
    public var keepaliveCount: Int32 = 0
    /// `--ip-tos`: what each packet asks of the network, IPv4's type of service or IPv6's traffic class; 0 for nothing. A request with another has a connection of its own.
    public var trafficClass: Int32 {
        get { terms.trafficClass }
        set { terms.trafficClass = newValue }
    }

    /// Where connections over QUIC have their UDP sockets from. For a client of one server, or a few, that's best left alone: all requests share one connection, whose socket is made once,
    /// and ``DatagramSocketUse/own`` takes the least CPU for each of them. The others are for many connections, in turn or at once.
    public var datagramSockets = DatagramSocketUse.own
    /// `--haproxy-protocol`: who's asking, said in a line before everything else.
    public var announcement: ClientAnnouncement? {
        get { way.announcement }
        set { way.announcement = newValue }
    }

    /// `--doh-url`: who's asked for names in place of the system.
    public var nameService: NameServiceOptions?
    /// `--interface`, `--local-port`; `nil` for what the system chooses.
    public var localEnd: LocalEnd? {
        get { way.localEnd }
        set { way.localEnd = newValue }
    }

    public struct AddressOverride: Equatable, Sendable {
        public var host: [UInt8], port: UInt16, addresses: [[UInt8]]
        public init(host: [UInt8], port: UInt16, addresses: [[UInt8]]) {
            self.host = host
            self.port = port
            self.addresses = addresses
        }
    }

    public struct Route: Sendable {
        public var host: [UInt8], port: UInt16, targetHost: [UInt8], targetPort: UInt16
        /// (Names in any script: a URL's host is compared in its ASCII form, and so is this one's.)
        public init(host: [UInt8], port: UInt16, targetHost: [UInt8], targetPort: UInt16) {
            self.host = InternationalName.ascii(host.span.bytes) ?? host
            self.port = port
            self.targetHost = InternationalName.ascii(targetHost.span.bytes) ?? targetHost
            self.targetPort = targetPort
        }
    }

    public init() {}
}

package enum Resolver {
    /// Why a name has no addresses.
    package enum Failure: Error { case notFound, timedOut }

    /// `host`'s addresses, in the order to try them. Numeric addresses and `localhost` (always this machine, as curl
    /// holds: RFC 6761) are answered here; the rest is `getaddrinfo`'s, which blocks: with a deadline, on a thread of its own.
    ///
    /// - Parameter lookUp: Asked in place of `getaddrinfo`, if there is one: whoever has none says so, as names may not be for the system to hear (`--doh-url`).
    static func addresses(
        of host: [UInt8], port: UInt16, options: ConnectionOptions, deadline: Deadline, lookUp service: (() throws(Failure) -> [SocketAddress])?
    ) throws(Failure) -> [SocketAddress] {
        for entry in options.overrides where entry.port == port && (entry.host.span.bytes.equalsIgnoringASCIICase(host.span.bytes) || entry.host == [UInt8(ascii: "*")]) {
            let found = entry.addresses.compactMap { SocketAddress(numeric: $0, port: port) }.filter { allows($0, options.family) }
            guard !found.isEmpty else { throw .notFound }
            return found
        }
        if let address = SocketAddress(numeric: host, port: port) {
            // Of the other family than the one asked for: nothing to connect to, rather than a name that isn't known.
            return allows(address, options.family) ? [address] : []
        }
        if isLocalhost(host) {
            switch options.family {
            case .v4: return [.loopback(v6: false, port: port)]
            case .v6: return [.loopback(v6: true, port: port)]
            case .any: return [.loopback(v6: true, port: port), .loopback(v6: false, port: port)]
            }
        }
        if let service { return try service() }
        let family = switch options.family { case .any: AF_UNSPEC; case .v4: AF_INET; case .v6: AF_INET6 }
        do {
            return try NameLookup.addresses(of: host, port: port, family: family, deadline: deadline)
        } catch {
            switch error {
            case .notFound: throw .notFound
            case .timedOut: throw .timedOut
            }
        }
    }

    private static func allows(_ address: SocketAddress, _ family: ConnectionOptions.Family) -> Bool {
        switch family {
        case .any: true
        case .v4: address.family == AF_INET
        case .v6: address.family == AF_INET6
        }
    }

    /// `localhost`, `x.localhost`, either with a trailing dot.
    static func isLocalhost(_ host: [UInt8]) -> Bool {
        let name = HTTPHost.withoutTrailingDot(host.span.bytes), count = name.byteCount
        guard count >= 9, name.extracting(droppingFirst: count - 9).equalsIgnoringASCIICase("localhost") else { return false }
        return count == 9 || name.byte(at: count - 10) == UInt8(ascii: ".")
    }
}
