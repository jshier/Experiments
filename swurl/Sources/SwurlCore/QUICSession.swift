internal import Bytes
internal import BytesQUIC
internal import BytesTLS
internal import Darwin

/// A QUIC connection on a UDP socket: datagrams in and out, and the time.
///
/// The socket is connected, so that the kernel drops datagrams from anyone else and tells of a port nobody listens on.
@safe
final class QUICSession {
    let descriptor: Int32
    var quic: QUICClientConnection
    private var incoming: ByteBuffer
    private var outgoing: ByteBuffer
    /// A datagram the socket had no room for.
    private var isUnsent = false
    /// The socket's error, which the system tells once: kept until everything that came before it is used.
    private var refusal: SocketFailure?
    /// When a datagram last came, or a ping was last sent for want of one.
    private var lastSign: UInt64

    /// Datagrams taken in one go before what they bring is looked at and answered.
    private static let batchCount = 64
    /// Room for any datagram: the loopback interface's are larger than Ethernet's.
    private static let incomingByteCount = 65527
    /// The most macOS sends in one unless told otherwise (`net.inet.udp.maxdgram`).
    private static let loopbackDatagramByteCount = 9216
    /// However soon the server says it gives up.
    private static let shortestPingInterval: UInt64 = 200_000_000
    /// What the kernel holds for a reader that's busy: a round trip's worth of a fast transfer.
    private static let socketBufferByteCount: Int32 = 4 << 20

    /// - Parameter descriptor: A socket ``open(_:)`` made, which stays the caller's to close.
    /// - Parameter isLoopback: Whether it leads to this machine, whose datagrams needn't fit Ethernet's.
    init(descriptor: Int32, isLoopback: Bool, _ configuration: TLSClientConfiguration) {
        self.descriptor = descriptor
        var settings = QUICConfiguration()
        settings.receiveDatagramByteCount = Self.incomingByteCount
        // (QUIC finds out what the path carries, up to this.)
        if isLoopback { settings.maximumDatagramByteCount = Self.loopbackDatagramByteCount }
        lastSign = now()
        quic = QUICClientConnection(configuration, settings, now: lastSign)
        incoming = ByteBuffer(capacity: Self.incomingByteCount, compactingBelow: Self.incomingByteCount)
        outgoing = ByteBuffer(capacity: settings.maximumDatagramByteCount, compactingBelow: settings.maximumDatagramByteCount)
    }

    /// A socket to `address`, or `nil` with `errno`.
    static func open(_ address: SocketAddress) -> Int32? {
        let descriptor = socket(address.family, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        var size = socketBufferByteCount
        // Unsafe: `setsockopt` reads the value. Safe: it's told its size. Less is what a refusal leaves.
        _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        guard unsafe address.withAddress({ unsafe Darwin.connect(descriptor, $0, $1) }) == 0 else {
            let error = errno
            Darwin.close(descriptor)
            errno = error
            return nil
        }
        return descriptor
    }

    /// Sends every datagram there is to send, until the socket is full.
    func sendDatagrams() throws(SocketFailure) {
        while true {
            if !isUnsent {
                outgoing.removeAll()
                let time = now()
                outgoing.withFreeCapacity { span, written in written = quic.nextDatagram(into: &span, now: time) }
                guard !outgoing.isEmpty else { return }
            }
            let sent = Self.send(outgoing, to: descriptor)
            isUnsent = false
            if sent >= 0 { continue }
            switch errno {
            case EINTR: isUnsent = true
            case EAGAIN:
                // Waited for along with the next receive.
                isUnsent = true
                return
            // Dropped on the way out, like any other a network drops: QUIC makes up for it, and slows down.
            case ENOBUFS, EMSGSIZE: continue
            case let error: throw .system(error)
            }
        }
    }

    private static func send(_ buffer: borrowing ByteBuffer, to descriptor: Int32) -> Int {
        // Unsafe: `send` reads the datagram. Safe: it's given its size.
        buffer.unread.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_NOSIGNAL) }
    }

    /// Sends what waits, takes the datagrams that have come, and, if there were none, waits for some, a timer, or `source`.
    ///
    /// - Parameters:
    ///   - limit: When to stop waiting.
    ///   - source: Another descriptor to wait for, or -1.
    ///   - waits: `false` only looks.
    /// - Returns: Whether `source` has something.
    func step(until limit: Deadline, source: Int32 = -1, waits: Bool = true) throws(SocketFailure) -> Bool {
        // A server that's gone refuses what's sent, but what it sent before may be here.
        do { try sendDatagrams() } catch { refusal = error }
        let hasTaken = try receiveDatagrams() > 0
        if let refusal, !hasTaken { throw refusal }
        let keepalive = keepaliveTime
        var isSourceReady = false
        if source >= 0 || waits && !hasTaken {
            let wake = Deadline(time: Swift.min(quic.nextTimeout ?? .max, keepalive)).earlier(limit)
            var entries = (
                pollfd(fd: descriptor, events: Int16(POLLIN) | (isUnsent ? Int16(POLLOUT) : 0), revents: 0),
                pollfd(fd: source, events: Int16(POLLIN), revents: 0)
            )
            // Unsafe: two entries of one type next to each other, seen as the array `poll` takes. Safe: the count is 2, and a
            // negative descriptor is skipped.
            let count = withUnsafeMutableBytes(of: &entries) {
                unsafe poll($0.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, hasTaken || !waits ? 0 : wake.pollTimeout)
            }
            if count > 0 {
                isSourceReady = entries.1.revents != 0
                if entries.0.revents != 0 { _ = try receiveDatagrams() }
            }
        }
        let time = now()
        if let timeout = quic.nextTimeout, time >= timeout { quic.timeout(now: time) }
        if time >= keepaliveTime {
            quic.ping()
            lastSign = time
        }
        return isSourceReady
    }

    /// When to ask a silent server for a sign of life: at half the time after which either end gives a silent connection up. A server
    /// may take longer than that to answer.
    private var keepaliveTime: UInt64 {
        guard quic.isEstablished, quic.idleTimeout < .max / 2 else { return .max }
        return lastSign &+ Swift.max(quic.idleTimeout / 2, Self.shortestPingInterval)
    }

    /// Says goodbye, as far as one call can: nobody waits for an answer.
    func finish() {
        // (One that's over by this side's doing still has to say so.)
        if quic.error == nil { quic.close(code: 0x100, now: now()) } // H3_NO_ERROR
        try? sendDatagrams()
    }

    /// - Returns: How many datagrams were taken.
    private func receiveDatagrams() throws(SocketFailure) -> Int {
        var taken = 0
        while taken < Self.batchCount {
            incoming.removeAll()
            let descriptor = descriptor
            var count = 0
            incoming.withFreeCapacity { span, written in
                // Unsafe: `recv` writes at most the span's size into it. Safe: that's the size it's given.
                count = span.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress!, $0.count, MSG_DONTWAIT) }
                written = Swift.max(count, 0)
            }
            if count < 0 {
                switch errno {
                case EINTR: continue
                case EAGAIN: return taken
                case let error:
                    // A server that ends right after its last word refuses what's sent to it from then on: the word comes first.
                    guard taken == 0 else {
                        refusal = .system(error)
                        return taken
                    }
                    throw .system(error)
                }
            }
            taken &+= 1
            let time = now()
            lastSign = time
            incoming.withMutableUnread { quic.receive(&$0, now: time) }
        }
        return taken
    }
}
