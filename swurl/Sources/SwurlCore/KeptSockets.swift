internal import BytesSockets
internal import Darwin

// A UDP socket of its own costs a short connection more than all the rest of it (RESULTS.md, "A socket kept for the next connection"). So a QUIC connection that has ended well leaves its own to the next one to the same server.
//
// The client's connection ID is empty: the two addresses are all that says which connection a datagram is for. That's safe with the new connection's keys, which nothing of the old
// one's opens; but servers and what's on the way there may still think of the old one, so the first packets may get no answer: ``ProtocolRace`` tries again on a new socket then.

/// A socket whose connection is over.
struct KeptSocket {
    let descriptor: Int32
    /// How long the server took to answer, in nanoseconds: the next one isn't given up on before that.
    let roundTrip: UInt64
}

/// The sockets of QUIC connections that are over, for a few seconds: few, and each for the next connection that leads the same way to the same server.
///
/// Nothing runs by itself: one whose time is over is closed when the store is next used, or ends.
final class SocketStore: @unchecked Sendable {
    /// What has to be the same.
    struct Key {
        /// (With the server's name, and how it was judged: by one port a server can tell that two connections are one client's, so names have a port in common only if they have sessions in common.)
        let route: Route
        let address: SocketAddress
        /// What was asked of the socket that isn't the same for all of them.
        let trafficClass: Int32

        func isSame(as other: Key) -> Bool {
            trafficClass == other.trafficClass && address.isSame(as: other.address) && address.port == other.address.port && route == other.route
        }
    }

    static let maximumCount = 4
    /// How long one may be used, in nanoseconds: the network is likely to be the same still.
    static let lifetime: UInt64 = 5_000_000_000

    // (`@unchecked`: what changes is only used with the lock.)
    private let lock = ThreadLock()
    /// The oldest first.
    private var sockets: [(key: Key, socket: KeptSocket, keptAt: UInt64)] = []
    private let time: @Sendable () -> UInt64

    /// - Parameter time: One that goes on while the machine sleeps, which wakes up somewhere else.
    init(time: @escaping @Sendable () -> UInt64) { self.time = time }

    deinit { for kept in sockets { close(kept.socket.descriptor) } }

    /// The newest that fits, and has nothing in it.
    func take(for key: Key) -> KeptSocket? {
        while true {
            let (taken, old) = withLock { store in
                let old = store.removeOld()
                return (store.sockets.lastIndex { $0.key.isSame(as: key) }.map { store.sockets.remove(at: $0).socket }, old)
            }
            for descriptor in old { close(descriptor) }
            guard let taken else { return nil }
            if Self.isEmpty(taken.descriptor) { return taken }
            close(taken.descriptor)
        }
    }

    /// Whether nothing has come since its connection ended, no error either. If something has, the server may not know of the end: it would go on sending.
    private static func isEmpty(_ descriptor: Int32) -> Bool {
        var byte: UInt8 = 0
        while true {
            // Unsafe: `recv` writes at most one byte. Safe: it's given one. (0 is one that was shut down, or a datagram without a byte.)
            let count = unsafe recv(descriptor, &byte, 1, MSG_DONTWAIT)
            if count >= 0 { return false }
            if errno != EINTR { return errno == EAGAIN }
        }
    }

    /// Takes over a socket, which nobody else uses or watches any more.
    func keep(_ socket: KeptSocket, for key: Key) {
        let old = withLock { store in
            var old = store.removeOld()
            if store.sockets.count == Self.maximumCount { old.append(store.sockets.removeFirst().socket.descriptor) }
            store.sockets.append((key, socket, store.time()))
            return old
        }
        for descriptor in old { close(descriptor) }
    }

    func closeOld() { for descriptor in withLock({ $0.removeOld() }) { close(descriptor) } }

    /// - Returns: Whether there were any.
    @discardableResult
    func closeAll() -> Bool {
        let all = withLock { store in
            defer { store.sockets = [] }
            return store.sockets
        }
        for kept in all { close(kept.socket.descriptor) }
        return !all.isEmpty
    }

    var count: Int { withLock(\.sockets.count) }

    // (Closing takes long: never with the lock.)
    private func withLock<Value>(_ body: (SocketStore) -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    private func removeOld() -> [Int32] {
        guard !sockets.isEmpty else { return [] }
        let time = time()
        let old = sockets.filter { time < $0.keptAt || time - $0.keptAt >= Self.lifetime }.map(\.socket.descriptor)
        if !old.isEmpty { sockets.removeAll { old.contains($0.socket.descriptor) } }
        return old
    }
}

/// A connection's way to leave its socket to the next one. (An object: most connections have none, and needn't have the room.)
final class SocketKeeper: Sendable {
    let store: SocketStore, key: SocketStore.Key

    init(store: SocketStore, key: SocketStore.Key) { (self.store, self.key) = (store, key) }

    func take() -> KeptSocket? { store.take(for: key) }
    func keep(_ socket: KeptSocket) { store.keep(socket, for: key) }
}

private extension Route {
    /// Whether connections may have a socket one after another: the system chose this end of it, and they're linked by sessions anyway. Not if anybody proves who they are.
    var sharesSockets: Bool { isHTTP3 && localEnd == nil && !hasSecrets && !isProxy && tunnel.isEmpty && socks == nil && tls?.wrappedValue.resumesSessions ?? false }
}

extension ConnectionContext {
    /// How a QUIC connection on `route` to `address` gets an earlier one's socket, and leaves its own; `nil` if it's to have one for itself.
    func socketKeeper(for route: Route, to address: SocketAddress, _ options: ConnectionOptions) -> SocketKeeper? {
        guard route.sharesSockets else { return nil }
        return SocketKeeper(store: sockets, key: SocketStore.Key(route: route, address: address, trafficClass: options.trafficClass))
    }
}
