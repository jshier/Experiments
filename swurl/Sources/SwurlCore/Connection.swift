internal import Bytes
internal import BytesSockets
internal import BytesTLS
internal import Darwin

/// Why a socket call failed. The transfer, which knows what was going on, makes the sentence.
enum SocketFailure: Error {
    /// The deadline passed.
    case timedOut
    /// The system's error.
    case system(Int32)
    /// What was to be sent couldn't be read (0: it got shorter).
    case source(Int32)
    /// TLS failed.
    case tls(TLSClientError)
    /// Something with a sentence of its own.
    case transfer(TransferError)
}

/// Whom a connection leads to: what makes it usable for another request.
struct Route: Equatable {
    var host: [UInt8], port: UInt16
    /// What else the user said of where it leads: this machine's end, what the other is told of who's asking, a socket in place of an address.
    var way: ConnectionOptions.Way
    /// With TLS, the name the server proved to be: a connection made for one name isn't used for another, even at the same address.
    /// `nil` without.
    var securedName: [UInt8]?
    /// The proxy a tunnel leads through, `host:port`; empty for none.
    var tunnel: [UInt8] = []
    /// Who opened the tunnel, and what else the proxy was told: another user's isn't one to use.
    var tunnelCredentials: Credentials?, tunnelFields: [UInt8] = []
    /// It's a proxy that's asked for other servers' URLs.
    var isProxy = false
    /// How an `https` proxy was judged and told who's there, as ``tls`` for the server.
    var proxyTLS: TLSOptions?
    /// The SOCKS proxy it goes through first, if any, and as whom.
    var socks: SocksRoute?
    /// With TLS, how it was secured and the server judged: a connection made with `-k`, or by other roots, isn't one to a server
    /// that has been checked.
    var tls: Shared<TLSOptions>?
    /// Over QUIC.
    var isHTTP3 = false
    /// HTTP/2 without TLS or a word before (`--http2-prior-knowledge`): what's spoken on it for as long as it lives.
    var assumesHTTP2 = false

    /// How TLS is to be with its server.
    ///
    /// - Precondition: It has TLS.
    var security: TLSOptions {
        guard let tls else { preconditionFailure("There's no TLS on this route") }
        return tls.wrappedValue
    }

    /// Whether both lead to one server, whatever is on the way: the end of a tunnel counts, not the proxy.
    func hasSameEnd(as other: Route) -> Bool { tunnel == other.tunnel && (!tunnel.isEmpty || host == other.host && port == other.port) }
}

/// A connected socket and the bytes received on it that nobody has used yet.
///
/// The socket blocks: a command that waits for one thing at a time needs no readiness calls, so a small request is
/// `socket`, `connect`, `send`, `recv`. It's made non-blocking, and waited for with `poll`, only when there's a deadline, two
/// addresses to race, or a body to send while a response may already be coming.
@safe
package final class Connection {
    let descriptor: Int32
    private(set) var isNonblocking: Bool
    /// Received and unused: the response's next bytes.
    var received: ByteBuffer
    /// Whom it leads to.
    let route: Route

    /// What else was asked of it when it was made (`-4`, `-6`, `--ip-tos`). Apart from ``route``, which sessions, sockets, and a host's limits go by: to those it's all the same.
    let terms: ConnectionOptions.Terms
    /// Whether the server, or the proxy, was shown by Negotiate who's asking. Some take that for the connection's and everything that comes on it, so nothing does that isn't to be asked in the user's name.
    var isNegotiated = (server: false, proxy: false)

    /// Which of its client's it is, from 0.
    var number = 0

    /// TLS, once there is any.
    var tls: SecureState?
    /// The TLS around that, with an `https` proxy there's a tunnel through (SecureProxy.swift).
    var proxyTLS: SecureState?
    /// The stream of that proxy's HTTP/2 connection that everything goes through (ProxyTunnel.swift).
    var tunnel: ProxyTunnel?
    /// The stream of ``http3`` that everything goes through, a WebSocket's.
    var http3Tunnel: HTTP3Tunnel?
    /// The session its server was asked to go on with, and where the tickets it gives go.
    var offeredSession: ResumedSession?, sessionKeeper: SessionKeeper?
    /// Where its socket goes if it ends well, a QUIC connection's: `nil` closes it. Whoever gives the connection up clears it; whoever has an event queue watch its socket ends that first.
    var socketKeeper: SocketKeeper?
    /// Its part of a socket that others have, too, and whether its server hasn't answered there.
    let line: SocketLine?
    var hasGoneSilent = false
    /// Whether its socket is new, was another connection's, or is others' as well.
    var socketUse = DatagramSocketUse.own
    /// What QUIC was doing when TCP won, until TLS is up: by then a server that's to be heard has been.
    var witness: Client.QUICWitness?
    /// Whether its TLS handshake waits for the first request, to take it along.
    var isDeferred = false
    /// By when that must be done, besides the transfer.
    var setupDeadline = Deadline.none
    /// By when a server must have answered early data over QUIC, or another way is tried.
    var earlyPatience = UInt64.max
    /// What the TLS handshake failed with.
    var securingFailure: TLSClientError?
    /// Whether ``received`` has some of the answer to early data that no receiving has told of.
    var hasEarlyAnswer = false
    /// HTTP/2, when it's what the connection speaks.
    var http2: HTTP2State?
    /// HTTP/3, when the socket is QUIC's.
    var http3: HTTP3State?
    /// Whether it carries many requests at once, each on a stream.
    var isMultiplexed: Bool { http2 != nil || http3 != nil }

    /// How many bytes the socket was given, whatever was in them (ParallelSilence.swift compares it with what has arrived). Not over QUIC.
    var sentByteCount = 0

    /// The buffer's size at first: a small response, head and body, in one read and one allocation malloc keeps at hand.
    static let initialCapacity = 16 << 10

    init(descriptor: Int32, isNonblocking: Bool, route: Route, terms: ConnectionOptions.Terms, line: SocketLine? = nil) {
        self.route = route
        self.terms = terms
        self.line = line
        self.descriptor = descriptor
        self.isNonblocking = isNonblocking
        received = ByteBuffer(capacity: Self.initialCapacity)
    }

    deinit {
        if let session = http3?.session {
            session.finish()
            hasGoneSilent = session.hasGoneSilent
            if session.leavesSocket, let socketKeeper { return socketKeeper.keep(KeptSocket(descriptor: descriptor, roundTrip: session.roundTrip)) }
        }
        if let line { return line.leave(hasGoneSilent: hasGoneSilent) }
        close(descriptor)
    }

    /// Ends every wait for it, from any thread: whoever waits, or will, is told that it's over.
    func shutDown() { if let line { line.cancel() } else { shutdown(descriptor, SHUT_RDWR) } }

    func makeNonblocking() {
        guard !isNonblocking else { return }
        SocketOptions.setNonblocking(descriptor, true)
        isNonblocking = true
    }

    /// For requests sent in more than one call: small segments leave at once, which Nagle's algorithm would hold back until
    /// the first is acknowledged, and `sendfile` to a server that left fails instead of ending the process with `SIGPIPE`
    /// (`send` has a flag for that).
    ///
    /// - Parameter byteCount: The body's size, if it's known.
    func prepareToUpload(of byteCount: Int?) {
        // (A Unix socket refuses the first, which costs nothing.)
        SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true)
        prepareToSealUpload(of: byteCount)
    }

    /// What `send` is told besides `MSG_NOSIGNAL`: `MSG_DONTWAIT`, for a socket whose receives wait and whose sends don't.
    var sendFlags: Int32 = 0
    /// Whether what's sent and received is the socket's: no TLS, no tunnel through a proxy's HTTP/2.
    var isPlain: Bool { tls == nil && proxyTLS == nil && tunnel == nil && http3Tunnel == nil }

    /// Whether the connection is there and silent, as one between requests must be: a byte that comes before the next request
    /// is sent answers something else, and an end is an end.
    var isQuiet: Bool {
        guard received.isEmpty else { return false }
        if tls != nil { return isQuietSecurely }
        if tunnel != nil { return receiveNow() < 0 && errno == EAGAIN }
        var byte: UInt8 = 0
        // Unsafe: `recv` writes at most one byte. Safe: it's given one. It looks without taking or waiting.
        return unsafe recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == EAGAIN
    }

    // MARK: Receiving

    /// Receives what there is, waiting for the first byte until `deadline`.
    ///
    /// - Returns: The bytes added to ``received``; 0 when the other end has finished sending.
    func receive(until deadline: Deadline) throws(SocketFailure) -> Int {
        if tls != nil { return try receiveSecure(until: deadline) }
        if tunnel != nil { return try receiveByTunnel(until: deadline) }
        if http3Tunnel != nil { return try receive(until: deadline) { receiveNow() } }
        return try receive(until: deadline) { receiveAvailable() }
    }

    /// The next ciphertext, into ``SecureState/encrypted``.
    func receiveEncrypted(until deadline: Deadline) throws(SocketFailure) -> Int {
        // (What the proxy's TLS holds already, the socket says nothing of.)
        if let proxyTLS {
            let count = receiveThroughProxy(proxyTLS)
            if count >= 0 { return count }
            guard errno == EAGAIN || errno == EINTR else { throw .system(errno) }
        }
        return try receive(until: deadline) { receiveEncryptedAvailable(0) }
    }

    @inline(__always)
    func receive(until deadline: Deadline, _ receive: () -> Int) throws(SocketFailure) -> Int {
        while true {
            // (A socket that blocks, while a connection is being set up.)
            if !isNonblocking, !deadline.isNone, waitUntilReady(descriptor, for: Int16(POLLIN), deadline) == 0 { throw .timedOut }
            let count = receive()
            if count >= 0 { return count }
            switch errno {
            case EINTR: continue
            case EAGAIN:
                guard waitForInput(until: deadline) else { throw .timedOut }
            case let error: throw .system(error)
            }
        }
    }

    /// One `recv` into a buffer's free space; -1 with `errno`.
    private func receiveAvailable() -> Int {
        received.ensureRoom(Self.initialCapacity)
        return received.receive(from: descriptor)
    }

    /// What there is, without waiting; -1 with `EAGAIN` when there's nothing.
    func receiveNow() -> Int {
        if tunnel != nil || http3Tunnel != nil { received.ensureRoom(Self.initialCapacity) }
        if let tunnel, let proxyTLS { return receiveThroughTunnel(tunnel, proxyTLS, into: &received) }
        if let http3Tunnel { return http3Tunnel.receive(into: &received) }
        received.ensureRoom(Self.initialCapacity)
        return received.receive(from: descriptor, MSG_DONTWAIT)
    }

    func receiveEncryptedAvailable(_ flags: Int32) -> Int {
        if let proxyTLS { return receiveThroughProxy(proxyTLS) }
        let count = tls!.receive(from: descriptor, flags)
        if count > 0 { tls!.receivedByteCount &+= count }
        return count
    }

    // MARK: Sending

    /// Sends all of `head` and then `body`, in one call if the socket takes them.
    func send(_ head: RawSpan, _ body: RawSpan, until deadline: Deadline) throws(SocketFailure) {
        if tls != nil { return try sendSecure(head, body, until: deadline) }
        var sent = 0
        let total = head.byteCount &+ body.byteCount
        while sent < total {
            let count = sendPlainly(head, body, from: sent)
            if count >= 0 {
                sent &+= count
                continue
            }
            switch errno {
            case EINTR: continue
            case EAGAIN: try waitForRoom(until: deadline)
            case let error: throw .system(error)
            }
        }
        if tunnel != nil { try finishSendingByTunnel(until: deadline) }
    }

    /// One `sendmsg` of `head` and `body` past their first `offset` bytes; -1 with `errno`. No `SIGPIPE` (macOS has
    /// `MSG_NOSIGNAL`), so no option to set.
    func sendPlainly(_ head: RawSpan, _ body: RawSpan, from offset: Int) -> Int {
        let headStart = Swift.min(offset, head.byteCount)
        let head = head.extracting(droppingFirst: headStart)
        let body = body.extracting(droppingFirst: offset &- headStart)
        if let tunnel, let proxyTLS { return sendThroughTunnel(tunnel, proxyTLS, head, body) }
        if let http3Tunnel { return http3Tunnel.send(head, body) }
        let count = SocketCalls.send(head, body, to: descriptor, sendFlags)
        if count > 0 { sentByteCount &+= count }
        return count
    }

    /// Sends some of both without waiting, by TLS if there is any; -1 with `errno`.
    func sendAvailable(_ head: RawSpan, _ body: RawSpan) throws(SocketFailure) -> Int {
        tls == nil ? sendPlainly(head, body, from: 0) : try sendAvailableSecurely(head, body)
    }

    /// As `sendAvailable`, for one of several pieces: TLS seals pieces together, and what it has sealed goes when there's a batch, or
    /// with `pushSealed()`.
    func sendGathered(_ head: RawSpan, _ body: RawSpan) throws(SocketFailure) -> Int {
        tls == nil ? sendPlainly(head, body, from: 0) : try sealGathered(head, body)
    }

    /// One `sendfile` of up to `count` bytes of `file` from `offset`: the kernel's own copy, nothing read into the process.
    ///
    /// - Returns: The bytes sent (0 at the file's end), or -1 with `errno`; a partly sent stretch is its size.
    func sendFile(_ file: Int32, from offset: Int, count: Int) -> Int {
        var length = off_t(count)
        // Unsafe: `sendfile` reads and writes the length. Safe: it's a local of the type it takes.
        let result = unsafe Darwin.sendfile(file, descriptor, off_t(offset), &length, nil, 0)
        if result == 0 || length > 0 {
            sentByteCount &+= Int(length)
            return Int(length)
        }
        return -1
    }
}

// MARK: - Connecting

extension Connection {
    /// Why no address could be connected to.
    enum ConnectFailure: Error {
        case timedOut
        /// An `errno`, or ``bindingError``.
        case system(Int32)
    }

    /// No system error: the connection's own end can't be what was asked for.
    static let bindingError: Int32 = -1

    /// Connects to the first of `addresses` that answers.
    ///
    /// One address, without a deadline, is a blocking `connect`. Several are raced as RFC 8305 says, whatever their families: the
    /// families in turn, IPv6 first, each a while after the one before or as soon as that fails. A dead address costs that while,
    /// not the minute the system would take.
    ///
    /// - Parameter abort: Ends it from another thread, whatever it waits for.
    static func connect(
        to addresses: [SocketAddress], for route: Route, options: ConnectionOptions, deadline: Deadline, abort: HandshakeAbort? = nil
    ) throws(ConnectFailure) -> Connection {
        if deadline.isNone, addresses.count == 1, abort == nil {
            let address = addresses[0]
            let descriptor = try open(address, options)
            if address.connect(descriptor) || errno == EINTR && finishConnecting(descriptor) == 0 {
                return Connection(descriptor: descriptor, isNonblocking: false, route: route, terms: options.terms)
            }
            let error = errno
            close(descriptor)
            throw .system(error)
        }
        return try race(addresses, for: route, options: options, deadline: deadline, abort: abort)
    }

    static func open(_ address: SocketAddress, _ options: ConnectionOptions) throws(ConnectFailure) -> Int32 {
        guard let descriptor = Descriptors.openSocket(address.family, SOCK_STREAM) else { throw .system(errno) }
        // Keepalive probes, as curl sends them: a server that vanished ends the transfer. Not to this machine, whose
        // kernel says so itself.
        if options.keepaliveSeconds > 0, address.family != AF_UNIX, !address.isLoopback {
            // A refusal only means no probes.
            SocketOptions.set(descriptor, SOL_SOCKET, SO_KEEPALIVE, true)
            SocketOptions.set(descriptor, IPPROTO_TCP, TCP_KEEPALIVE, options.keepaliveSeconds)
            SocketOptions.set(descriptor, IPPROTO_TCP, TCP_KEEPINTVL, options.keepaliveSeconds)
            if options.keepaliveCount > 0 { SocketOptions.set(descriptor, IPPROTO_TCP, TCP_KEEPCNT, options.keepaliveCount) }
        }
        options.setTrafficClass(descriptor, address.family)
        if let localEnd = options.localEnd, address.family != AF_UNIX, !localEnd.bind(descriptor, to: address) {
            close(descriptor)
            throw .system(bindingError)
        }
        return descriptor
    }

    /// A connection under way, once its socket is writable (or an interrupted `connect` went on without us): 0, or its error.
    private static func finishConnecting(_ descriptor: Int32) -> Int32 {
        _ = waitUntilReady(descriptor, for: Int16(POLLOUT), .none)
        return connectionError(descriptor)
    }

    static func connectionError(_ descriptor: Int32) -> Int32 {
        let error = SocketOptions.takeError(descriptor)
        errno = error
        return error
    }

    private static func race(
        _ addresses: [SocketAddress], for route: Route, options: ConnectionOptions, deadline: Deadline, abort: HandshakeAbort?
    ) throws(ConnectFailure) -> Connection {
        var race = ConnectionRace(to: addresses, options: options)
        while true {
            if let abort, abort.isAborted { throw .system(ECANCELED) }
            try race.advance(at: now())
            if race.isConnected { return race.takeConnection(for: route, deadline: deadline) }
            guard !race.isOver else { throw .system(race.lastError) }
            var entries = race.attempts.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
            if let abort { entries.append(abort.pollEntry) }
            // Unsafe: `poll` reads and writes the entries. Safe: it's given their count.
            let ready = entries.withUnsafeMutableBufferPointer {
                unsafe poll($0.baseAddress!, nfds_t($0.count), deadline.earlier(Deadline(time: race.wakeTime)).pollTimeout)
            }
            if ready < 0, errno != EINTR { throw .system(errno) }
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            if ready > 0 { race.take(entries) }
        }
    }
}
