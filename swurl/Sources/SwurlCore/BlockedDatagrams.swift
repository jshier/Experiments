/// The servers that answered over TCP lately, and not a word over QUIC: some networks let no UDP through, and a server may announce HTTP/3 and have it blocked. For a while a
/// connection to one doesn't have TCP wait for QUIC (``ProtocolRace``), which is tried beside it all the same.
///
/// By host and port only, whatever the options: it's the network's doing, or the server's. Nothing in it is anybody's secret, but it's gone with ``ConnectionContext/removeAll()``.
final class BlockedDatagrams: @unchecked Sendable {
    /// How long that's believed, in nanoseconds: people move from one network to another.
    static let lifetime: UInt64 = 300_000_000_000
    static let maximumCount = 64

    // (`@unchecked`: what changes is only used with the lock.)
    private let lock = ThreadLock()
    /// The oldest first.
    private var servers: [(host: [UInt8], port: UInt16, foundAt: UInt64)] = []
    private let time: @Sendable () -> UInt64

    /// - Parameter time: One that goes on while the machine sleeps.
    init(time: @escaping @Sendable () -> UInt64) { self.time = time }

    private func withLock<Value>(_ body: (BlockedDatagrams) -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    private func removeOld() {
        guard !servers.isEmpty else { return }
        let time = time()
        servers.removeAll { time < $0.foundAt || time - $0.foundAt >= Self.lifetime }
    }

    func contains(_ route: Route) -> Bool {
        withLock { list in
            list.removeOld()
            return list.servers.contains { $0.host == route.host && $0.port == route.port }
        }
    }

    func add(_ route: Route) {
        withLock { list in
            list.servers.removeAll { $0.host == route.host && $0.port == route.port }
            if list.servers.count >= Self.maximumCount { list.servers.removeFirst() }
            list.servers.append((route.host, route.port, list.time()))
        }
    }

    func remove(_ route: Route) { withLock { $0.servers.removeAll { $0.host == route.host && $0.port == route.port } } }
    func removeAll() { withLock { $0.servers = [] } }
    var count: Int {
        withLock { list in
            list.removeOld()
            return list.servers.count
        }
    }
}
