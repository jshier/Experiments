internal import Bytes
internal import BytesCrypto
internal import BytesQUIC
internal import BytesTLS
internal import Darwin
internal import Synchronization

/// What servers gave for later connections to them: TLS session tickets, and QUIC's address tokens. In memory, for as long as its ``ConnectionContext``, which looks at a ticket before it's offered.
///
/// All that makes a connection usable for another request (``Route``) makes a ticket usable for another connection: the server proves with it only that
/// it's the one that was judged before, so a ticket from a connection made with `-k`, or judged by other roots or pins, or shown another client certificate, is no
/// use to one made without. Several threads share it.
final class SessionStore: Sendable {
    // (`@unchecked`: what changes is only used with the lock.)
    private struct State {
        /// The oldest first.
        var tickets: [(route: Route, ticket: TLSSessionTicket, origin: SessionOrigin?, identity: [[UInt8]])] = []
        var tokens: [(route: Route, token: [UInt8], identity: [[UInt8]], keptAt: UInt64)] = []
    }

    private let state = Mutex(State())

    /// The most tickets kept, a whole process's, and for one route: as many as connections made at once can use.
    static let maximumCount = 256, maximumCountPerRoute = 8

    /// The most bytes of certificates kept with a ticket, as ``AcceptedChains`` has it. A server that has more to show is asked for them each time.
    private static let maximumChainByteCount = AcceptedChains.maximumByteCount
    /// How long a token is kept, in nanoseconds: nobody says when it's over, and a server knows a client by it for as long as it's sent.
    private static let tokenLifetime = UInt64(TLSSessionTicket.maximumLifetime) * 1_000_000_000

    /// The time as tickets are dated: it goes on while the machine sleeps, as their lifetime does.
    static var time: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    private let time: @Sendable () -> UInt64

    init(time: @escaping @Sendable () -> UInt64) { self.time = time }

    /// Takes the newest ticket for `route` that isn't over.
    ///
    /// - Parameter identity: The client's own certificates, or none. With the session the server takes the client for who it was then: once the file has another certificate
    ///   (``Route`` has only its name), the old one's sessions are dropped.
    func take(for route: Route, as identity: [[UInt8]]) -> TLSSessionTicket? {
        state.withLock { state in
            guard !state.tickets.isEmpty else { return nil }
            dropExpired(&state)
            state.tickets.removeAll { $0.route == route && $0.identity != identity }
            return state.tickets.lastIndex { $0.route == route }.map { state.tickets.remove(at: $0).ticket }
        }
    }

    /// The one that would be taken, and where it's from, over QUIC.
    func next(for route: Route) -> (ticket: TLSSessionTicket, origin: SessionOrigin?)? {
        state.withLock { state in
            dropExpired(&state)
            return state.tickets.last { $0.route == route }.map { ($0.ticket, $0.origin) }
        }
    }

    /// Drops `route`'s tickets that were given with these certificates.
    func drop(_ route: Route, givenWith chain: [[UInt8]]) {
        state.withLock { $0.tickets.removeAll { ticket in ticket.route == route && ticket.ticket.certificateChain == chain } }
    }

    /// (With the secrets they have: nobody else ever comes for those.)
    private func dropExpired(_ state: inout State) {
        let time = time()
        state.tickets.removeAll { $0.ticket.isExpired(now: time) }
        state.tokens.removeAll { time < $0.keptAt || time - $0.keptAt >= Self.tokenLifetime }
    }

    var count: Int {
        state.withLock { $0.tickets.count }
    }

    func removeAll() {
        state.withLock { ($0.tickets, $0.tokens) = ([], []) }
    }

    /// Takes the token kept for `route`, or an empty one; like tickets, not one that was given to somebody with another certificate.
    func takeToken(for route: Route, as identity: [[UInt8]]) -> [UInt8] {
        state.withLock { state in
            dropExpired(&state)
            state.tokens.removeAll { $0.route == route && $0.identity != identity }
            guard let index = state.tokens.lastIndex(where: { $0.route == route }) else { return [] }
            return state.tokens.remove(at: index).token
        }
    }

    /// - Parameters:
    ///   - origin: The server, over QUIC.
    ///   - identity: As whom the client was let in.
    func keep(_ route: Route, from origin: SessionOrigin? = nil, as identity: [[UInt8]], _ take: (UInt64) -> [TLSSessionTicket]) {
        state.withLock { state in
            dropExpired(&state)
            for ticket in take(time()) where ticket.certificateChain.reduce(0, { $0 + $1.count }) <= Self.maximumChainByteCount {
                if state.tickets.count(where: { $0.route == route }) >= Self.maximumCountPerRoute, let oldest = state.tickets.firstIndex(where: { $0.route == route }) {
                    state.tickets.remove(at: oldest)
                } else if state.tickets.count >= Self.maximumCount { state.tickets.removeFirst() }
                state.tickets.append((route, ticket, origin, identity))
            }
        }
    }

    func keep(_ token: [UInt8], for route: Route, as identity: [[UInt8]]) {
        state.withLock { state in
            dropExpired(&state)
            state.tokens.removeAll { $0.route == route }
            if state.tokens.count >= Self.maximumCount { state.tokens.removeFirst() }
            state.tokens.append((route, token, identity, time()))
        }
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
    /// The client's own certificates.
    var identity: [[UInt8]] = []
    /// Over QUIC.
    var origin: SessionOrigin?

    func keepTickets(_ session: inout TLSClientConnection) { store.keep(route, as: identity) { session.takeTickets(at: $0) } }

    // Over QUIC.
    func keepTickets(_ session: inout QUICClientConnection) { store.keep(route, from: origin, as: identity) { session.takeTickets(at: $0) } }
    func keepAddressToken(_ session: inout QUICClientConnection) { store.keep(session.takeAddressToken(), for: route, as: identity) }
    func takeAddressToken() -> [UInt8] { store.takeToken(for: route, as: identity) }
}
