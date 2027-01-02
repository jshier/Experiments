internal import Synchronization

/// The servers that answered over TCP lately, and not a word over QUIC: some networks let no UDP through, and a server may announce HTTP/3 and have it blocked. For a while a
/// connection to one doesn't have TCP wait for QUIC (``ProtocolRace``), which is tried beside it all the same.
///
/// By host and port only, whatever the options: it's the network's doing, or the server's. Nothing in it is anybody's secret, but it's gone with ``ConnectionContext/removeAll()``.
final class BlockedDatagrams: Sendable {
    /// How long that's believed, in nanoseconds: people move from one network to another.
    static let lifetime: UInt64 = 300_000_000_000
    static let maximumCount = 64

    /// The oldest first.
    private let servers = Mutex<[(host: [UInt8], port: UInt16, foundAt: UInt64)]>([])
    private let time: @Sendable () -> UInt64

    /// - Parameter time: One that goes on while the machine sleeps.
    init(time: @escaping @Sendable () -> UInt64) { self.time = time }

    /// What `body` makes of those that are still believed.
    private func withServers<Value>(_ body: (inout [(host: [UInt8], port: UInt16, foundAt: UInt64)]) -> Value) -> Value {
        servers.withLock { servers in
            if !servers.isEmpty {
                let time = time()
                servers.removeAll { time < $0.foundAt || time - $0.foundAt >= Self.lifetime }
            }
            return body(&servers)
        }
    }

    func contains(_ route: Route) -> Bool { withServers { $0.contains { $0.host == route.host && $0.port == route.port } } }

    func add(_ route: Route) {
        servers.withLock { servers in
            servers.removeAll { $0.host == route.host && $0.port == route.port }
            if servers.count >= Self.maximumCount { servers.removeFirst() }
            servers.append((route.host, route.port, time()))
        }
    }

    func remove(_ route: Route) { servers.withLock { $0.removeAll { $0.host == route.host && $0.port == route.port } } }
    func removeAll() { servers.withLock { $0 = [] } }
    var count: Int { withServers { $0.count } }
}
