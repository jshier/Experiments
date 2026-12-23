internal import Bytes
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
    var host: [UInt8], port: UInt16, unixSocketPath: [UInt8]
    /// With TLS, the name the server proved to be: a connection made for one name isn't used for another, even at the same address.
    /// `nil` without.
    var securedName: [UInt8]?
    /// The proxy a tunnel leads through, `host:port`; empty for none.
    var tunnel: [UInt8] = []
    /// How the server was judged: a connection made with `-k`, or by other roots, isn't one to a server that has been checked.
    var verifies = true
    var rootFiles: [[UInt8]] = []
    /// The versions of TLS it might have had.
    var minimumVersion = SecureVersion.tls1_2, maximumVersion = SecureVersion.tls1_3
    /// Over QUIC.
    var isHTTP3 = false
}

/// A connected socket and the bytes received on it that nobody has used yet.
///
/// The socket blocks: a command that waits for one thing at a time needs no readiness calls, so a small request is
/// `socket`, `connect`, `send`, `recv`. It's made non-blocking, and waited for with `poll`, only when there's a deadline, two
/// addresses to race, or a body to send while a response may already be coming.
@safe
final class Connection {
    let descriptor: Int32
    private(set) var isNonblocking: Bool
    /// Received and unused: the response's next bytes.
    var received: ByteBuffer
    /// Whom it leads to.
    let route: Route

    /// TLS, once there is any.
    var tls: SecureState?
    /// HTTP/2, when it's what the connection speaks.
    var http2: HTTP2State?
    /// HTTP/3, when the socket is QUIC's.
    var http3: HTTP3State?

    /// The buffer's size at first: a small response, head and body, in one read and one allocation malloc keeps at hand.
    static let initialCapacity = 16 << 10

    init(descriptor: Int32, isNonblocking: Bool, route: Route) {
        self.route = route
        self.descriptor = descriptor
        self.isNonblocking = isNonblocking
        received = ByteBuffer(capacity: Self.initialCapacity)
    }

    deinit {
        http3?.session.finish()
        close(descriptor)
    }

    func makeNonblocking() {
        guard !isNonblocking else { return }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        isNonblocking = true
    }

    /// For requests sent in more than one call: small segments leave at once, which Nagle's algorithm would hold back until
    /// the first is acknowledged, and `sendfile` to a server that left fails instead of ending the process with `SIGPIPE`
    /// (`send` has a flag for that).
    func prepareToUpload() {
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        // Unsafe: `setsockopt` reads the option's value. Safe: it's told the value's own size. (A Unix socket refuses the first,
        // which costs nothing.)
        _ = unsafe setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, size)
        _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
    }

    /// Whether the connection is there and silent, as one between requests must be: a byte that comes before the next request
    /// is sent answers something else, and an end is an end.
    var isQuiet: Bool {
        guard received.isEmpty else { return false }
        if tls != nil { return isQuietSecurely }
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
        return try receive(until: deadline) { receiveAvailable() }
    }

    /// The next ciphertext, into ``SecureState/encrypted``.
    func receiveEncrypted(until deadline: Deadline) throws(SocketFailure) -> Int {
        try receive(until: deadline) { receiveEncryptedAvailable(0) }
    }

    @inline(__always)
    private func receive(until deadline: Deadline, _ receive: () -> Int) throws(SocketFailure) -> Int {
        while true {
            let count = receive()
            if count >= 0 { return count }
            switch errno {
            case EINTR: continue
            case EAGAIN:
                guard waitUntilReady(descriptor, for: Int16(POLLIN), deadline) != 0 else { throw .timedOut }
            case let error: throw .system(error)
            }
        }
    }

    /// One `recv` into a buffer's free space; -1 with `errno`.
    private func receiveAvailable() -> Int { Self.receive(from: descriptor, into: &received, 0) }
    /// What there is, without waiting; -1 with `EAGAIN` when there's nothing.
    func receiveNow() -> Int { Self.receive(from: descriptor, into: &received, MSG_DONTWAIT) }
    func receiveEncryptedAvailable(_ flags: Int32) -> Int { Self.receive(from: descriptor, into: &tls!.encrypted, flags) }

    private static func receive(from descriptor: Int32, into buffer: inout ByteBuffer, _ flags: Int32) -> Int {
        var result = 0
        buffer.withFreeCapacity { span, written in
            // Unsafe: `recv` writes at most the span's size into it. Safe: that's the size it's given.
            result = span.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress!, $0.count, flags) }
            written = Swift.max(result, 0)
        }
        return result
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
            case EAGAIN:
                guard waitUntilReady(descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw .timedOut }
            case let error: throw .system(error)
            }
        }
    }

    /// One `sendmsg` of `head` and `body` past their first `offset` bytes; -1 with `errno`. No `SIGPIPE` (macOS has
    /// `MSG_NOSIGNAL`), so no option to set.
    func sendPlainly(_ head: RawSpan, _ body: RawSpan, from offset: Int) -> Int {
        let headStart = Swift.min(offset, head.byteCount)
        let head = head.extracting(droppingFirst: headStart)
        let body = body.extracting(droppingFirst: offset &- headStart)
        let descriptor = descriptor
        guard body.byteCount > 0 else {
            // Unsafe: `send` reads the span. Safe: it's given the span's size.
            return head.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_NOSIGNAL) }
        }
        return head.withUnsafeBytes { head in
            body.withUnsafeBytes { body in
                var vectors = (
                    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: head.baseAddress), iov_len: head.count),
                    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: body.baseAddress), iov_len: body.count)
                )
                // Unsafe: `sendmsg` reads both spans through the vectors. Safe: each has its span's size, there are two,
                // and all of it is alive inside these closures. It never writes through them.
                return withUnsafeMutablePointer(to: &vectors) { vectors in
                    unsafe vectors.withMemoryRebound(to: iovec.self, capacity: 2) { vectors in
                        var message = unsafe msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectors, msg_iovlen: 2,
                                                    msg_control: nil, msg_controllen: 0, msg_flags: 0)
                        return unsafe sendmsg(descriptor, &message, MSG_NOSIGNAL)
                    }
                }
            }
        }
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
        if result == 0 || length > 0 { return Int(length) }
        return -1
    }
}

// MARK: - Connecting

extension Connection {
    /// Why no address could be connected to.
    enum ConnectFailure: Error {
        case timedOut
        case system(Int32)
    }

    /// Connects to the first of `addresses` that answers.
    ///
    /// One address, without a deadline, is a blocking `connect`. Several are raced as RFC 8305 says, whatever their families: the
    /// families in turn, IPv6 first, each a while after the one before or as soon as that fails. A dead address costs that while,
    /// not the minute the system would take.
    static func connect(to addresses: [SocketAddress], for route: Route, options: ConnectionOptions, deadline: Deadline) throws(ConnectFailure) -> Connection {
        if deadline.isNone, addresses.count == 1 {
            let address = addresses[0]
            let descriptor = try open(address, options)
            let result = unsafe address.withAddress { unsafe Darwin.connect(descriptor, $0, $1) }
            if result == 0 || errno == EINTR && finishConnecting(descriptor) == 0 {
                return Connection(descriptor: descriptor, isNonblocking: false, route: route)
            }
            let error = errno
            close(descriptor)
            throw .system(error)
        }
        return try race(addresses, for: route, options: options, deadline: deadline)
    }

    private static func open(_ address: SocketAddress, _ options: ConnectionOptions) throws(ConnectFailure) -> Int32 {
        let descriptor = socket(address.family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .system(errno) }
        // Keepalive probes, as curl sends them: a server that vanished ends the transfer. Not to this machine, whose
        // kernel says so itself.
        if options.keepaliveSeconds > 0, address.family != AF_UNIX, !address.isLoopback {
            var on: Int32 = 1, seconds = options.keepaliveSeconds
            let size = socklen_t(MemoryLayout<Int32>.size)
            // Unsafe: `setsockopt` reads each value. Safe: it's told their size. A refusal only means no probes.
            _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_KEEPALIVE, &on, size)
            _ = unsafe setsockopt(descriptor, IPPROTO_TCP, TCP_KEEPALIVE, &seconds, size)
            _ = unsafe setsockopt(descriptor, IPPROTO_TCP, TCP_KEEPINTVL, &seconds, size)
        }
        return descriptor
    }

    /// A connection under way, once its socket is writable (or an interrupted `connect` went on without us): 0, or its error.
    private static func finishConnecting(_ descriptor: Int32) -> Int32 {
        _ = waitUntilReady(descriptor, for: Int16(POLLOUT), .none)
        return connectionError(descriptor)
    }

    private static func connectionError(_ descriptor: Int32) -> Int32 {
        var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        // Unsafe: `getsockopt` writes the value. Safe: it's told its size.
        guard unsafe getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { return errno }
        errno = error
        return error
    }

    /// Attempts under way at once, at most (curl's six).
    private static let maximumAttemptCount = 6

    private static func race(_ addresses: [SocketAddress], for route: Route, options: ConnectionOptions, deadline: Deadline) throws(ConnectFailure) -> Connection {
        // The families in turn, starting with the resolver's choice.
        let first = addresses.first?.family ?? AF_INET
        var lanes = [addresses.filter { $0.family == first }[...], addresses.filter { $0.family != first }[...]], waiting: [SocketAddress] = []
        while !lanes[0].isEmpty || !lanes[1].isEmpty {
            for lane in 0..<2 { if let address = lanes[lane].popFirst() { waiting.append(address) } }
        }
        var next = waiting.makeIterator(), hasMore = true
        var attempts: [Int32] = []
        defer { for descriptor in attempts { close(descriptor) } }
        var last = ECONNREFUSED, nextStart = Deadline(time: 0)

        /// The winner. It blocks again unless there's a deadline: then a response costs no `poll`.
        func won(_ descriptor: Int32) -> Connection {
            if deadline.isNone { _ = fcntl(descriptor, F_SETFL, 0) }
            return Connection(descriptor: descriptor, isNonblocking: !deadline.isNone, route: route)
        }

        while true {
            while hasMore, attempts.isEmpty || attempts.count < Self.maximumAttemptCount && now() >= nextStart.time {
                guard let address = next.next() else {
                    hasMore = false
                    break
                }
                let descriptor = try open(address, options)
                _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
                let result = unsafe address.withAddress { unsafe Darwin.connect(descriptor, $0, $1) }
                if result == 0 { return won(descriptor) }
                if errno == EINPROGRESS || errno == EINTR {
                    attempts.append(descriptor)
                    nextStart = Deadline(after: Swift.max(options.happyEyeballsDelay, 1), from: now())
                } else {
                    last = errno
                    close(descriptor)
                }
            }
            guard !attempts.isEmpty else { throw .system(last) }
            var entries = attempts.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
            let wait = hasMore && attempts.count < Self.maximumAttemptCount ? deadline.earlier(nextStart) : deadline
            // Unsafe: `poll` reads and writes the entries. Safe: it's given their count.
            let ready = entries.withUnsafeMutableBufferPointer { unsafe poll($0.baseAddress!, nfds_t($0.count), wait.pollTimeout) }
            if ready < 0, errno != EINTR { throw .system(errno) }
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            for entry in entries where ready > 0 && entry.revents != 0 {
                attempts.removeAll { $0 == entry.fd }
                let error = connectionError(entry.fd)
                if error == 0 { return won(entry.fd) }
                last = error
                close(entry.fd)
                // The next one needn't wait.
                nextStart = Deadline(time: 0)
            }
        }
    }
}
