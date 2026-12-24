internal import BytesTLS
internal import Darwin

/// What servers gave for later connections to them: TLS session tickets, and QUIC's address tokens; and the connections' numbers. In memory, for as long as the client.
///
/// All that makes a connection usable for another request (``Route``) makes a ticket usable for another connection: the server proves with it only that
/// it's the one that was judged before, so a ticket from a connection made with `-k`, or judged by other roots or pins, or shown another client certificate, is no
/// use to one made without. Several threads share it.
final class SessionStore: @unchecked Sendable {
    // (`@unchecked`: what changes is only used with the lock.)
    private let lock = ThreadLock()
    /// The oldest first.
    private var tickets: [(route: Route, ticket: TLSSessionTicket, origin: SessionOrigin?)] = [], tokens: [(route: Route, token: [UInt8])] = []

    private var connectionCount = 0

    /// The most tickets kept, and for one route: as many as connections made at once can use.
    static let maximumCount = 64, maximumCountPerRoute = 8

    /// The time as tickets are dated: it goes on while the machine sleeps, as their lifetime does.
    private static var time: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    /// Offers the newest ticket for `route` that's still good. It's gone from here then: twice used, it would tell anyone who listens that the two connections
    /// are the same client's.
    func offer(for route: Route, in configuration: inout TLSClientConfiguration) -> ResumedSession? {
        lock.lock()
        defer { lock.unlock() }
        guard !tickets.isEmpty else { return nil }
        let time = Self.time
        while let index = tickets.lastIndex(where: { $0.route == route }) {
            let ticket = tickets.remove(at: index).ticket
            if configuration.resume(ticket, now: time) { return ResumedSession(applicationProtocol: ticket.applicationProtocol) }
        }
        return nil
    }

    /// Where the ticket that ``offer(for:in:)`` would take next is from, if a request may go along with it over QUIC.
    func earlyOrigin(for route: Route) -> SessionOrigin? {
        lock.lock()
        defer { lock.unlock() }
        let time = Self.time
        guard let next = tickets.last(where: { $0.route == route && !$0.ticket.isExpired(now: time) }), next.ticket.maximumEarlyDataByteCount > 0 else { return nil }
        return next.origin
    }

    /// Which of the client's connections a new one is, from 0.
    func takeConnectionNumber() -> Int {
        lock.lock()
        defer { lock.unlock() }
        defer { connectionCount &+= 1 }
        return connectionCount
    }

    /// Takes the token kept for `route`, or an empty one.
    func takeToken(for route: Route) -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        guard let index = tokens.lastIndex(where: { $0.route == route }) else { return [] }
        return tokens.remove(at: index).token
    }

    /// - Parameter origin: The server, over QUIC.
    func keep(_ route: Route, from origin: SessionOrigin? = nil, _ take: (UInt64) -> [TLSSessionTicket]) {
        lock.lock()
        defer { lock.unlock() }
        for ticket in take(Self.time) {
            if tickets.count(where: { $0.route == route }) >= Self.maximumCountPerRoute, let oldest = tickets.firstIndex(where: { $0.route == route }) {
                tickets.remove(at: oldest)
            } else if tickets.count >= Self.maximumCount { tickets.removeFirst() }
            tickets.append((route, ticket, origin))
        }
    }

    func keep(_ token: [UInt8], for route: Route) {
        lock.lock()
        defer { lock.unlock() }
        tokens.removeAll { $0.route == route }
        if tokens.count >= Self.maximumCount { tokens.removeFirst() }
        tokens.append((route, token))
    }
}

/// A session that a server was asked to go on with.
struct ResumedSession {
    var applicationProtocol: [UInt8]?

    /// For `-v`, in curl's words.
    var note: String { "SSL reusing session with ALPN '\(applicationProtocol.map { String(decoding: $0, as: UTF8.self) } ?? "-")'" }
}

/// A connection's way to put what its server gives where the next connection finds it.
struct SessionKeeper {
    let store: SessionStore, route: Route
    /// Over QUIC.
    var origin: SessionOrigin?

    func keepTickets(_ session: inout TLSClientConnection) { store.keep(route) { session.takeTickets(at: $0) } }
}
