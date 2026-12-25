internal import BytesSockets
internal import Darwin

/// TCP connections under way to a server's addresses, the first of which is wanted: as RFC 8305 says, the families in turn, starting
/// with the resolver's choice, each a while after the one before or as soon as that fails.
///
/// It never waits: whoever has it polls what it names, and tells it what came. What it still has when it goes, it closes.
struct ConnectionRace: ~Copyable {
    private let waiting: [SocketAddress]
    private var next = 0
    private let options: ConnectionOptions
    /// The sockets to poll, for `POLLOUT`: none once one has connected.
    private(set) var attempts: [Int32] = []
    private var connected: Int32 = -1
    private var nextStart: UInt64 = 0
    /// Why the last attempt that failed did.
    private(set) var lastError = ECONNREFUSED

    /// Attempts under way at once, at most (curl's six).
    private static let maximumAttemptCount = 6

    init(to addresses: [SocketAddress], options: ConnectionOptions) {
        waiting = Self.interleaved(addresses)
        self.options = options
    }

    deinit {
        for descriptor in attempts { close(descriptor) }
        if connected >= 0 { close(connected) }
    }

    /// The families in turn, each in its order.
    static func interleaved(_ addresses: [SocketAddress]) -> [SocketAddress] {
        let first = addresses.first?.family ?? AF_INET
        var lanes = [addresses.filter { $0.family == first }[...], addresses.filter { $0.family != first }[...]], result: [SocketAddress] = []
        while !lanes[0].isEmpty || !lanes[1].isEmpty {
            for lane in 0..<2 { if let address = lanes[lane].popFirst() { result.append(address) } }
        }
        return result
    }

    var isConnected: Bool { connected >= 0 }
    private var hasMore: Bool { next < waiting.count }
    /// Whether every address was tried, for nothing.
    var isOver: Bool { !isConnected && attempts.isEmpty && !hasMore }
    /// When the next address is due; `.max` for never.
    var wakeTime: UInt64 { !isConnected && hasMore && attempts.count < Self.maximumAttemptCount ? nextStart : .max }

    /// Starts what's due.
    mutating func advance(at time: UInt64) throws(Connection.ConnectFailure) {
        while !isConnected, hasMore, attempts.isEmpty || attempts.count < Self.maximumAttemptCount && time >= nextStart {
            let address = waiting[next]
            next &+= 1
            let descriptor: Int32
            do { descriptor = try Connection.open(address, options) } catch {
                // (An end of the other family may do.)
                guard case .system(Connection.bindingError) = error else { throw error }
                lastError = Connection.bindingError
                continue
            }
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            // Unsafe: `connect` reads the address. Safe: it's given its size.
            if unsafe address.withAddress({ unsafe Darwin.connect(descriptor, $0, $1) }) == 0 {
                win(descriptor)
            } else if errno == EINPROGRESS || errno == EINTR {
                attempts.append(descriptor)
                nextStart = Deadline(after: Swift.max(options.happyEyeballsDelay, 1), from: time).time
            } else {
                lastError = errno
                close(descriptor)
            }
        }
    }

    /// The others end here: a socket that's ready and that nobody takes would wake every `poll` while the winner is kept.
    private mutating func win(_ descriptor: Int32) {
        connected = descriptor
        for other in attempts { close(other) }
        attempts = []
    }

    /// Takes what `poll` said of the ``attempts``.
    mutating func take(_ entries: some Sequence<pollfd>) {
        for entry in entries where entry.revents != 0 && !isConnected {
            guard let index = attempts.firstIndex(of: entry.fd) else { continue }
            attempts.remove(at: index)
            let error = Connection.connectionError(entry.fd)
            guard error != 0 else {
                win(entry.fd)
                return
            }
            lastError = error
            close(entry.fd)
            // The next one needn't wait.
            nextStart = 0
        }
    }

    /// The winner, the caller's from here on. It blocks again unless there's a deadline: then a response costs no `poll`.
    ///
    /// - Precondition: ``isConnected``.
    mutating func takeConnection(for route: Route, deadline: Deadline) -> Connection {
        precondition(isConnected, "Nothing has connected")
        let descriptor = connected
        connected = -1
        if deadline.isNone { _ = fcntl(descriptor, F_SETFL, 0) }
        return Connection(descriptor: descriptor, isNonblocking: !deadline.isNone, route: route)
    }
}
