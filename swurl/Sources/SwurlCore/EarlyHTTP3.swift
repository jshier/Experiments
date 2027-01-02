internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTP3
internal import Synchronization

// `--tls-earlydata` over HTTP/3 (RFC 9001 §4.6): the request in 0-RTT packets beside QUIC's first. As over TCP only what's safe goes this way.
//
// There's nothing to race with: the request goes to the address the ticket is from, and if that doesn't work out, once more without early data, by all the ways there are.

/// The server a connection's tickets are from: what a request made along with a later handshake goes by.
final class SessionOrigin: Sendable {
    let address: SocketAddress
    private let known = Mutex<(settings: HTTP3Settings?, roundTrip: UInt64)>((nil, 0))

    init(_ address: SocketAddress) { self.address = address }

    /// The HTTP/3 settings it sent, which may come after its tickets; and how long the way there and back took.
    var knowledge: (settings: HTTP3Settings?, roundTrip: UInt64) { known.withLock { $0 } }

    func learn(_ settings: HTTP3Settings, roundTrip: UInt64) { known.withLock { $0 = (settings, roundTrip) } }
}

extension HTTP3State {
    /// Keeps the server's settings with its tickets, once.
    func noteSettings() {
        guard !hasNotedSettings, connection.hasPeerSettings else { return }
        hasNotedSettings = true
        session.sessionKeeper?.origin?.learn(connection.peerSettings, roundTrip: session.quic.roundTrip)
    }
}

extension Client {
    /// How long a handshake with early data may take once the server has been heard, or eight round trips: twice what it takes to send again what was lost, and that again.
    ///
    /// One that takes longer may never end, though the server goes on acknowledging. If the packet with the rest of nginx's (1.31.11) ServerHello is lost, that halves its window, and what's
    /// in flight, the certificate and the answer to the early data, is more than the window then, and can't be acknowledged without the ServerHello, which nginx doesn't send again before
    /// there's room.
    private static var shortestHandshakePatience: UInt64 { 1_000_000_000 }

    /// A connection whose handshake waits for the request, if there's a ticket that allows it from one of `addresses`.
    ///
    /// - Parameter isOnlyWay: Whether there's nothing else to try if its server doesn't answer.
    func connectEarlyHTTP3(to addresses: [SocketAddress], for route: Route, _ options: TransferOptions, isOnlyWay: Bool, deadline: Deadline) throws(TransferError) -> Connection? {
        guard route.security.resumesSessions, let origin = context.earlyOrigin(for: route), addresses.contains(where: { $0.isSame(as: origin.address) }) else { return nil }
        var configuration = try quicConfiguration(for: route)
        configuration.offersEarlyData = true
        guard let attempt = QUICAttempt(origin.address, route, configuration, options, context, bodyWindow: bodyWindow), attempt.session.quic.takesEarlyData,
              let connection = try? attempt.win() else { return nil }
        let known = origin.knowledge
        if let settings = known.settings { connection.http3!.connection.rememberSettings(settings) }
        connection.isDeferred = true
        connection.setupDeadline = deadline
        // Where there are other ways to try, a server that doesn't answer in good time isn't waited for as long as one that's all there is.
        if !isOnlyWay || addresses.count > 1 {
            connection.earlyPatience = Deadline(after: 2 &* known.roundTrip, from: Deadline.limit(options.connection.happyEyeballsDelay, from: now()).time).time
        }
        return connection
    }

    /// The handshake on `connection`, with the request that has just been opened on its way before it. If the server doesn't take that, QUIC sends it again after it.
    ///
    /// - Throws: `.unprocessed` if the request is to be made on another connection, without early data.
    func secureDeferredHTTP3(
        _ state: HTTP3State, _ connection: Connection, _ options: TransferOptions, deadline: Deadline, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        connection.isDeferred = false
        let session = state.session, limit = Self.setupDeadline(deadline.earlier(connection.setupDeadline))
        var hasSaid = false
        do throws(HTTP3ConnectFailure) {
            while true {
                _ = state.writeSegments()
                let isComplete = try advance(session, connection.route, options, state)
                if !hasSaid {
                    hasSaid = true
                    handler.didSecure("SSL sending \(session.quic.earlyByteCount) bytes of early data")
                }
                if isComplete { break }
                let time = now()
                if time >= limit.time { throw .timedOut }
                let patience = session.firstHeard.map { $0 &+ max(Self.shortestHandshakePatience, 8 &* session.roundTrip) } ?? connection.earlyPatience
                if time >= patience { throw .system(ETIMEDOUT) }
                guard session.isQuiet else { continue }
                do { _ = try session.step(until: limit.earlier(Deadline(time: patience))) } catch {
                    if case let .system(code) = error { throw .system(code) }
                    throw .timedOut
                }
            }
        } catch {
            info.earlyDataByteCount = -session.quic.earlyByteCount
            showCertificates(options, handler: &handler, info: &info)
            switch error {
            case .timedOut: throw .socket(.timedOut)
            // Nobody there, or not any more, or somebody who can't go on: the usual way finds out what to say.
            case let .system(code): throw .unprocessed(TransferError(.couldNotConnect, "QUIC: \(String(systemError: code))", systemError: code))
            case let .untrusted(reason): throw .transfer(reason)
            // As over TCP: a server that says that it can't go on hasn't answered, and may do without early data.
            case let .transfer(reason):
                switch session.quic.error {
                case .peerClosed, .versionNegotiation: throw .unprocessed(reason)
                default: throw .transfer(reason)
                }
            }
        }
        connection.setupDeadline = .none
        let isTaken = session.quic.isEarlyDataAccepted, count = session.quic.earlyByteCount
        if !isTaken { state.connection.forgetSettings() }
        info.secured = now()
        if connection.isResumed { info.didResumeSession() }
        handler.didSecure(connection.tlsSummary)
        showCertificates(of: connection, options, handler: &handler, info: &info)
        handler.didSecure(isTaken ? "Server accepted \(count) bytes of TLS early data." : "Server rejected TLS early data.")
        info.earlyDataByteCount = isTaken ? count : -count
        reader.expectations.dropsTooEarly = isTaken
    }
}
