internal import Bytes
internal import Darwin
internal import HTTPBytes

/// How connections are made: curl's connection options.
public struct ConnectionOptions: Sendable {
    /// `-4`, `-6`.
    public enum Family: Sendable { case any, v4, v6 }

    public var family = Family.any
    /// `--connect-timeout`, in nanoseconds; 0 for the system's limit on connecting, and 5 minutes for what follows until there's a server to ask.
    public var connectTimeout: UInt64 = 0
    /// `-m`, in nanoseconds; 0 for none.
    public var transferTimeout: UInt64 = 0
    /// `--happy-eyeballs-timeout-ms`, in nanoseconds: how long IPv6 is tried alone.
    public var happyEyeballsDelay: UInt64 = 200_000_000
    /// `--resolve HOST:PORT:ADDRESS[,ADDRESS]…`: addresses used instead of asking. `*` is any host.
    public var overrides: [AddressOverride] = []
    /// `--connect-to HOST:PORT:HOST:PORT`: another server, asked for the same thing. Empty and 0 stand for any.
    public var routes: [Route] = []
    /// `--unix-socket`.
    public var unixSocketPath: [UInt8] = []
    /// Keepalive probes after this many idle seconds (`--keepalive-time`); 0 for none (`--no-keepalive`).
    public var keepaliveSeconds: Int32 = 60
    /// Probes without an answer that end a connection (`--keepalive-cnt`); 0 for the system's number.
    public var keepaliveCount: Int32 = 0
    /// `--ip-tos`: what each packet asks of the network, IPv4's type of service or IPv6's traffic class; 0 for nothing.
    public var trafficClass: Int32 = 0
    /// `--haproxy-protocol`: who's asking, said in a line before everything else.
    public var announcement: ClientAnnouncement?
    /// `--doh-url`: who's asked for names in place of the system.
    public var nameService: NameServiceOptions?
    /// `--interface`, `--local-port`; `nil` for what the system chooses.
    public var localEnd: LocalEnd?

    public struct AddressOverride: Sendable {
        public var host: [UInt8], port: UInt16, addresses: [[UInt8]]
        public init(host: [UInt8], port: UInt16, addresses: [[UInt8]]) {
            self.host = host
            self.port = port
            self.addresses = addresses
        }
    }

    public struct Route: Sendable {
        public var host: [UInt8], port: UInt16, targetHost: [UInt8], targetPort: UInt16
        public init(host: [UInt8], port: UInt16, targetHost: [UInt8], targetPort: UInt16) {
            self.host = host
            self.port = port
            self.targetHost = targetHost
            self.targetPort = targetPort
        }
    }

    public init() {}
}

enum Resolver {
    /// Why a name has no addresses.
    enum Failure: Error { case notFound, timedOut }

    /// `host`'s addresses, in the order to try them. Numeric addresses and `localhost` (always this machine, as curl
    /// holds: RFC 6761) are answered here; the rest is `getaddrinfo`'s, which blocks: with a deadline, on a thread of its own.
    ///
    /// - Parameter lookUp: Asked in place of `getaddrinfo`, if given.
    static func addresses(
        of host: [UInt8], port: UInt16, options: ConnectionOptions, deadline: Deadline, lookUp service: (() throws(Failure) -> [SocketAddress])? = nil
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
        let name = host.map(CChar.init(bitPattern:)) + [0]
        let family = switch options.family { case .any: AF_UNSPEC; case .v4: AF_INET; case .v6: AF_INET6 }
        guard let found = deadline.isNone ? lookUp(name, port: port, family: family)
            : try lookUpOnThread(name, port: port, family: family, deadline: deadline) else { throw .notFound }
        return found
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

    /// The address `host` is in a form that takes the system to read: with a zone (`fe80::1%en0`), whose number is the system's.
    static func numericAddress(_ host: borrowing [UInt8], port: UInt16) -> SocketAddress? {
        var name = host.map { CChar(bitPattern: $0) }
        name.append(0)
        return lookUp(name, port: port, family: AF_UNSPEC, flags: AI_NUMERICHOST)?.first
    }

    /// `getaddrinfo`, blocking; `nil` when it finds nothing.
    private static func lookUp(_ name: [CChar], port: UInt16, family: Int32, flags: Int32 = 0) -> [SocketAddress]? {
        // Unsafe: a structure with pointers, all nil. Safe: `getaddrinfo` reads only the fields set here.
        var hints = unsafe addrinfo()
        unsafe hints.ai_flags = flags
        unsafe hints.ai_family = family
        unsafe hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        // Unsafe: C's list of addresses, read and freed here. Safe: the name ends in a zero, and each entry's address is as
        // long as the entry says.
        guard name.withUnsafeBufferPointer({ unsafe getaddrinfo($0.baseAddress!, nil, &hints, &list) }) == 0 else { return nil }
        defer { unsafe freeaddrinfo(list) }
        var found: [SocketAddress] = []
        var next = unsafe list
        while let entry = unsafe next {
            if let address = unsafe entry.pointee.ai_addr {
                found.append(unsafe SocketAddress(address, byteCount: entry.pointee.ai_addrlen, port: port))
            }
            unsafe next = entry.pointee.ai_next
        }
        return found.isEmpty ? nil : found
    }

    /// A lookup another thread makes, which outlives the wait when that ends first.
    private final class Lookup: @unchecked Sendable {
        let name: [CChar], port: UInt16, family: Int32
        /// Written by the thread before it closes the pipe's writing end, and read only after `poll` has seen that: the pipe
        /// orders them (hence `@unchecked`; a `Mutex` would load another library on every launch).
        var result: [SocketAddress]?
        /// A pipe's ends: the thread closes the writing one when it's done, which `poll` on the other sees.
        let readEnd: Int32, writeEnd: Int32

        init?(_ name: [CChar], port: UInt16, family: Int32) {
            var ends: (Int32, Int32) = (-1, -1)
            // Unsafe: `pipe` writes two descriptors. Safe: a pair of `Int32` is that array.
            guard withUnsafeMutableBytes(of: &ends, { unsafe pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }) == 0 else { return nil }
            (readEnd, writeEnd) = ends
            self.name = name
            self.port = port
            self.family = family
        }

        deinit { close(readEnd) }
    }

    private static func lookUpOnThread(_ name: [CChar], port: UInt16, family: Int32, deadline: Deadline) throws(Failure) -> [SocketAddress]? {
        guard let lookup = Lookup(name, port: port, family: family) else { return lookUp(name, port: port, family: family) }
        var thread: pthread_t?
        // Unsafe: hands the thread a retained reference. Safe: it takes the reference back exactly once, or this does when
        // the thread wasn't made.
        let context = unsafe Unmanaged.passRetained(lookup)
        let failed = unsafe pthread_create(&thread, nil, { context in
            let lookup = unsafe Unmanaged<Lookup>.fromOpaque(context).takeRetainedValue()
            let found = Resolver.lookUp(lookup.name, port: lookup.port, family: lookup.family)
            lookup.result = found
            close(lookup.writeEnd)
            return nil
        }, context.toOpaque())
        guard failed == 0 else {
            unsafe context.release()
            close(lookup.writeEnd)
            return lookUp(name, port: port, family: family)
        }
        if let thread = unsafe thread { unsafe pthread_detach(thread) }
        guard waitUntilReady(lookup.readEnd, for: Int16(POLLIN), deadline) != 0 else { throw .timedOut }
        return lookup.result
    }
}

/// Waits for `events` on a descriptor.
///
/// - Returns: The events that came (`POLLHUP` and `POLLERR` too), 0 when the deadline passed first.
func waitUntilReady(_ descriptor: Int32, for events: Int16, _ deadline: Deadline) -> Int16 {
    var entry = pollfd(fd: descriptor, events: events, revents: 0)
    while true {
        // Unsafe: `poll` reads and writes the one entry given. Safe: its count is 1.
        let count = unsafe poll(&entry, 1, deadline.pollTimeout)
        if count > 0 { return entry.revents }
        if count == 0 || errno != EINTR { return 0 }
    }
}
