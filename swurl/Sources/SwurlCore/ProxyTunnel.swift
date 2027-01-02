internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTP2
internal import HTTPBytes

/// `--proxy-http2`: a server reached by a stream of an `https` proxy's HTTP/2 connection (RFC 9113 §8.5). What's said to the server, TLS or not,
/// is that stream's DATA, and the frames are the proxy's TLS's plaintext.
///
/// One tunnel to a connection, as curl has it. `Connection.proxyTLS` is the TLS around it, `Connection.tls` the server's within, if there is any.
/// The code above has what a socket would give it: ``Connection/receiveThroughTunnel(_:_:into:)`` and ``Connection/sendThroughTunnel(_:_:_:_:)``
/// stand for `recv` and `send`, with `errno`. One thing is different: a full window is `EAGAIN` though the socket has room, and goes by something
/// that must be received. Whoever waits for room asks ``Connection/isWaitingForWindow``.
final class ProxyTunnel {
    var connection = HTTP2ClientConnection(options: .asCurl)
    var stream = HTTP2StreamID.connection
    /// Frames that haven't been gone through: between calls, the start of one at most.
    var wire = ByteBuffer(capacity: 64 << 10)
    /// Frames that haven't been sealed.
    var frames = ByteBuffer(capacity: 0)
    /// What the server said while only a window was waited for.
    var early = ByteBuffer(capacity: 0)
    /// Whether the stream is an extended CONNECT's, a WebSocket's, whose window opens as its bytes are taken.
    var isExtended = false
    /// Whether the stream's window stays shut, extended or not: whoever receives only to be able to send has enough for now.
    var holdsWindow = false
    /// What was taken meanwhile, and is still to be told.
    private var untoldByteCount = 0
    /// Whether the last receive ended before the socket had nothing more (``Connection/maximumFruitlessTunnelCount``): nobody says so again.
    var hasMore = false
    /// Whether the server has said anything.
    var hasSpoken = false
    /// When HTTP/2 was last told that time passes.
    private var lastPass: UInt64 = 0
    /// Why nothing more comes: 0 for the server's end, or an `errno`.
    var end: Int32?
    /// Why nothing more is taken, for a tunnel that goes on after the server's end: a server may have answered, and still want the rest.
    var cut: Int32?
    /// The proxy takes no more until it says so, and nothing has come since that was found out.
    var awaitsWindow = false

    /// The most of ``early``: a proxy can give no window and send all the same.
    static let maximumEarlyByteCount = 1 << 20
    /// The most framed at once.
    static let batchByteCount = 64 << 10

    /// Whether there's something to receive that the socket won't tell of.
    var hasUnread: Bool { !early.isEmpty || end != nil }
    /// Whether frames wait to be sealed.
    var hasUnsent: Bool { !frames.isEmpty || connection.hasOutput }

    /// Goes through the frames there are, adding the server's bytes to `buffer`.
    func readFrames(into buffer: inout ByteBuffer) {
        buffer.reserveCapacity(buffer.unreadByteCount &+ wire.unreadByteCount)
        // (Without it a quiet tunnel, whose server only asks for signs of life, would be over after so many of them.)
        let time = now()
        if time &- lastPass > 5_000_000_000 {
            lastPass = time
            connection.passTime(to: .now)
        }
        while true {
            do throws(HTTP2Error) {
                let (consumed, taken, isLast) = try Self.readFrame(&connection, wire, stream, into: &buffer, &end, &cut, &hasSpoken)
                wire.consume(consumed)
                if isExtended, taken > 0 { untoldByteCount &+= taken }
                if consumed > 0 { awaitsWindow = false }
                if isLast { break }
            } catch {
                (end, cut) = (EPROTO, EPROTO)
                break
            }
        }
        openWindow()
    }

    private static func readFrame(
        _ connection: inout HTTP2ClientConnection, _ wire: borrowing ByteBuffer, _ stream: HTTP2StreamID, into buffer: inout ByteBuffer, _ end: inout Int32?,
        _ cut: inout Int32?, _ hasSpoken: inout Bool
    ) throws(HTTP2Error) -> (consumed: Int, taken: Int, isLast: Bool) {
        var consumed = 0, taken = 0
        switch try connection.next(in: wire.unread, consumed: &consumed) {
        case let .data(id, bytes) where id == stream:
            buffer.append(copying: bytes)
            if bytes.byteCount > 0 { hasSpoken = true }
            taken = bytes.byteCount
        case let .end(id) where id == stream: end = end ?? 0
        // (A reset without an error is an end like the other, as curl has it, if it ends something.)
        case let .reset(id, reset) where id == stream:
            end = end ?? (reset.code == .noError && hasSpoken ? 0 : ECONNRESET)
            cut = EPIPE
        // (Trailers have no place in a tunnel: RFC 9113 §8.5.)
        case let .trailers(id) where id == stream: end = ECONNRESET
        case .needsMore: return (consumed, 0, true)
        default: break
        }
        return (consumed, taken, false)
    }

    /// Tells the server that there's room again, unless that's held back.
    private func openWindow() {
        guard untoldByteCount > 0, !holdsWindow else { return }
        connection.didConsume(untoldByteCount, on: stream)
        untoldByteCount = 0
    }

    /// Writes every frame that waits into ``frames``: the DATA in them is `head`'s and then `body`'s.
    func writeFrames(_ head: RawSpan, _ body: RawSpan) {
        var position = 0
        while connection.hasOutput {
            let count = Self.writeSegment(connection, head, body, from: position, into: &frames)
            position &+= connection.didSend(count)
        }
    }

    private static func writeSegment(_ connection: borrowing HTTP2ClientConnection, _ head: RawSpan, _ body: RawSpan, from position: Int, into frames: inout ByteBuffer) -> Int {
        let segment = connection.segment(at: 0), byteCount = segment.bytes.byteCount &+ segment.bodyByteCount
        if frames.availableCapacity < byteCount { frames.reserveCapacity(Swift.max(frames.unreadByteCount &+ byteCount, frames.capacity &* 2)) }
        frames.append(copying: segment.bytes)
        let fromHead = Swift.min(position, head.byteCount)
        let first = head.extracting(droppingFirst: fromHead).extracting(first: segment.bodyByteCount)
        frames.append(copying: first)
        frames.append(copying: body.extracting(droppingFirst: Swift.min(position &- fromHead, body.byteCount)).extracting(first: segment.bodyByteCount &- first.byteCount))
        return byteCount
    }
}

// MARK: - As a socket

extension Connection {
    /// The most receives in a row, none of which brings anything of the server's, before others have their turn.
    private static let maximumFruitlessTunnelCount = 100

    /// As `recv`, without waiting: the server's next bytes, added to `buffer`; 0 at its end; -1 with `errno`.
    func receiveThroughTunnel(_ tunnel: ProxyTunnel, _ proxy: SecureState, into buffer: inout ByteBuffer) -> Int {
        guard !tunnel.early.isEmpty else { return receiveFrames(tunnel, proxy, into: &buffer) }
        let count = tunnel.early.unreadByteCount
        buffer.reserveCapacity(buffer.unreadByteCount &+ count)
        buffer.append(copying: tunnel.early.unread)
        tunnel.early = ByteBuffer(capacity: 0)
        return count
    }

    /// - Parameter seeksWindow: Whether to go on after the server's end, for a window.
    private func receiveFrames(_ tunnel: ProxyTunnel, _ proxy: SecureState, into buffer: inout ByteBuffer, seeksWindow: Bool = false) -> Int {
        let before = buffer.unreadByteCount
        var fruitless = 0
        tunnel.hasMore = false
        while true {
            guard Self.openRecords(of: proxy, into: &tunnel.wire) != nil else {
                tunnel.end = EBADMSG
                return Self.fail(EBADMSG)
            }
            tunnel.readFrames(into: &buffer)
            // What the proxy is to know: that settings and pings came, that there's room for more. (If that fails, receiving says why.)
            _ = pushTunnel(tunnel, proxy)
            let count = buffer.unreadByteCount &- before
            if count > 0 { return count }
            if let end = tunnel.end, end != 0 || !seeksWindow || !isWaitingForWindow { return end == 0 ? 0 : Self.fail(end) }
            // Without the stream's end it's cut off, not over. (Whatever follows the proxy's own end is nothing.)
            if proxy.session.status == .peerClosed { return cutOff(tunnel, ECONNRESET) }
            // (There was no room for all of them.)
            if Self.hasWholeRecord(proxy.encrypted) { continue }
            fruitless &+= 1
            guard fruitless < Self.maximumFruitlessTunnelCount else {
                tunnel.hasMore = true
                return Self.fail(EAGAIN)
            }
            let received = proxy.receive(from: descriptor, MSG_DONTWAIT)
            if received == 0 { return cutOff(tunnel, ECONNRESET) }
            guard received < 0 else { continue }
            return errno == EAGAIN || errno == EINTR ? -1 : cutOff(tunnel, errno)
        }
    }

    private func cutOff(_ tunnel: ProxyTunnel, _ code: Int32) -> Int {
        tunnel.end = tunnel.end ?? code
        tunnel.cut = code
        return Self.fail(code)
    }

    /// As `send`, of `head` and `body` in one: as much as the windows allow, and a batch at most.
    ///
    /// - Returns: The bytes taken, whether or not the socket has them already (``isProxyWaiting``); -1 with `errno`, `EAGAIN` while there's no room,
    ///   or no window (``isWaitingForWindow``).
    func sendThroughTunnel(_ tunnel: ProxyTunnel, _ proxy: SecureState, _ head: RawSpan, _ body: RawSpan) -> Int {
        if let end = tunnel.end, end != 0 { return Self.fail(end) }
        if let cut = tunnel.cut { return Self.fail(cut) }
        guard pushTunnel(tunnel, proxy) else { return -1 }
        let byteCount = Swift.min(head.byteCount &+ body.byteCount, ProxyTunnel.batchByteCount)
        guard byteCount > 0 else { return 0 }
        guard let count = tunnel.connection.sendData(byteCount: byteCount, endStream: false, on: tunnel.stream) else { return Self.fail(EPIPE) }
        guard count > 0 else {
            tunnel.awaitsWindow = true
            return Self.fail(EAGAIN)
        }
        // All that's framed is copied here: nothing is remembered of what's the caller's.
        tunnel.writeFrames(head, body)
        guard pushTunnel(tunnel, proxy) || errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { return -1 }
        return count
    }

    /// Gives the socket the frames that wait; `false` with `errno` if it doesn't take all of them.
    func pushTunnel(_ tunnel: ProxyTunnel, _ proxy: SecureState) -> Bool {
        while true {
            guard push(proxy) else { return false }
            if tunnel.frames.isEmpty { tunnel.writeFrames(RawSpan(), RawSpan()) }
            guard !tunnel.frames.isEmpty else { return true }
            guard let count = Self.seal(tunnel.frames, by: proxy) else { return Self.fail(EBADMSG) == 0 }
            tunnel.frames.consume(count)
        }
    }

    /// Whether a send goes on only after something has been received, whatever room the socket has.
    var isWaitingForWindow: Bool { tunnel.map { $0.awaitsWindow && $0.cut == nil && $0.end ?? 0 == 0 } ?? http3Tunnel?.hasUnsent ?? false }

    /// Receives for the sake of the window, without waiting: what the server says is kept until it's asked for.
    func receiveWindow() {
        guard let tunnel, let proxyTLS else { return }
        // (With so much of an answer unread, the request's rest is given up.)
        guard tunnel.early.unreadByteCount < ProxyTunnel.maximumEarlyByteCount else {
            (tunnel.end, tunnel.cut) = (EPIPE, EPIPE)
            return
        }
        _ = receiveFrames(tunnel, proxyTLS, into: &tunnel.early, seeksWindow: true)
    }

    /// Waits until another send may take something.
    func waitForRoom(until deadline: Deadline) throws(SocketFailure) {
        if isWaitingForWindow {
            // (A proxy that says something all the time, and nothing of the window, never lets this wait.)
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            receiveWindow()
            guard isWaitingForWindow else { return }
            guard waitUntilReady(descriptor, for: Int16(POLLIN) | (isProxyWaiting ? Int16(POLLOUT) : 0), deadline) != 0 else { throw .timedOut }
            return
        }
        guard waitUntilReady(descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw .timedOut }
    }

    /// Waits until another receive may bring something, sending what the proxy is still to have.
    ///
    /// - Returns: `false` when the deadline passed first.
    func waitForInput(until deadline: Deadline) -> Bool {
        // (A proxy that says something all the time, and nothing of the server's, never lets this wait.)
        if tunnel != nil || http3Tunnel != nil, !deadline.isNone, now() >= deadline.time { return false }
        guard http3Tunnel == nil else { return waitForEvents(Int16(POLLIN) | (isProxyWaiting ? Int16(POLLOUT) : 0), until: deadline) != 0 }
        guard let tunnel, let proxyTLS, isProxyWaiting else { return waitUntilReady(descriptor, for: Int16(POLLIN), deadline) != 0 }
        let events = waitUntilReady(descriptor, for: Int16(POLLIN | POLLOUT), deadline)
        if events & Int16(POLLOUT) != 0 { _ = pushTunnel(tunnel, proxyTLS) }
        return events != 0
    }

    /// Whether there's something to be received from the server without waiting, its end or a failure too. For one who has something to send meanwhile.
    ///
    /// What the socket has may be TLS's alone (session tickets), or the proxy's. Without either it's the server's.
    func hasArrived() -> Bool {
        guard tls != nil || tunnel != nil, !hasEarlyAnswer else { return true }
        var fruitless = 0
        do {
            guard let count = try receiveReady(&fruitless) else { return false }
            hasEarlyAnswer = count > 0
        } catch {}
        return true
    }

    /// As `receive(until:)`, of a server without TLS.
    func receiveByTunnel(until deadline: Deadline) throws(SocketFailure) -> Int {
        guard !hasEarlyAnswer else {
            hasEarlyAnswer = false
            return received.unreadByteCount
        }
        return try receive(until: deadline) { receiveNow() }
    }

    /// Has the socket take what's sealed for the proxy, whose TLS nobody above knows of.
    func finishSendingByTunnel(until deadline: Deadline) throws(SocketFailure) {
        while !pushSealed() {
            guard errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { throw .system(errno) }
            guard waitUntilReady(descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw .timedOut }
        }
    }
}

// MARK: - Asking for it

extension Client {
    /// Whether a tunnel is asked for in HTTP/2: the proxy chose it, or, as curl has it, said nothing of what was offered.
    static func opensTunnelStream(on connection: Connection, _ proxy: ProxyOptions) -> Bool {
        guard proxy.kind == .https, proxy.tls.offersHTTP2 else { return false }
        guard let chosen = connection.tls?.session.applicationProtocol else { return true }
        return chosen == [0x68, 0x32]
    }

    /// Has the proxy open a way through to `route`'s server on a stream, asking again on another if it wants to know who's asking.
    ///
    /// Its answer is a remark (`-v`), not a head to be shown or counted: that's curl.
    ///
    /// - Returns: `false` if it's to be asked again on another connection.
    func openTunnelStream(
        on connection: Connection, _ route: Route, _ options: TransferOptions, _ hop: borrowing Hop, tries: inout Int, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable
    ) throws(TransferError) -> Bool {
        let tunnel = ProxyTunnel(), proxyTLS = connection.tls!, authority = String(decoding: route.tunnel, as: UTF8.self)
        connection.makeNonblocking()
        connection.prepareToUpload(of: 0)
        // (Its credentials were among them.)
        defer { tunnel.frames.eraseFreeCapacity() }
        while true {
            tries &+= 1
            hop.authentication?.prepareTunnel(to: route.tunnel.span.bytes)
            if let failure = hop.authentication?.takeFailure() { handler.didSecure(failure) }
            handler.didSecure("Establishing HTTP/2 proxy tunnel to \(authority)")
            guard try Self.sendConnect(tunnel, route, options, hop) else {
                guard tries < Self.maximumTunnelTryCount else { throw Self.tunnelError }
                return false
            }
            let status = try receiveAnswer(tunnel, proxyTLS, on: connection, hop.authentication, deadline: deadline)
            handler.didSecure("CONNECT Response Status \(status)")
            // (A proxy may call every answer stale: it has had enough of them.)
            if hop.authentication?.asksAgain ?? false, tries < Self.maximumTunnelTryCount {
                // Whatever else it says to this one isn't waited for.
                tunnel.connection.cancel(tunnel.stream)
                continue
            }
            guard status / 100 == 2 else { throw TransferError(.couldNotConnect, "Could not connect to server") }
            connection.proxyTLS = proxyTLS
            connection.tls = nil
            connection.tunnel = tunnel
            // What came with the answer is the server's already.
            tunnel.readFrames(into: &tunnel.early)
            return true
        }
    }

    /// curl's words for most of what can go wrong.
    private static var tunnelError: TransferError { TransferError(.receiveError, "Failure when receiving data from the peer") }

    /// - Returns: `false` if the connection takes no more streams.
    private static func sendConnect(_ tunnel: ProxyTunnel, _ route: Route, _ options: TransferOptions, _ hop: borrowing Hop) throws(TransferError) -> Bool {
        let proxy = hop.proxy!
        var text: [UInt8] = [], fields = HTTPFieldStore()
        // (Enough for all of it: one that grew would leave the credentials where it was.)
        let byteCount = proxy.headers.reduce(256 &+ (hop.authentication?.proxy.value.count ?? 0) &+ options.request.userAgent.count) { $0 &+ $1.line.count &+ 4 }
        text.reserveCapacity(byteCount)
        fields = HTTPFieldStore(byteCapacity: byteCount, fieldCapacity: proxy.headers.count &+ 2)
        defer {
            secureZero(&text)
            fields.clear()
        }
        text += "CONNECT * HTTP/2\r\n".utf8
        func append(_ name: String, _ value: [UInt8]) {
            text += name.utf8
            text += value
            text += [0x0D, 0x0A]
        }
        if let authorization = hop.authentication?.proxy.value, !authorization.isEmpty { append("Proxy-Authorization: ", authorization) }
        if !options.request.userAgent.isEmpty, proxy.header("User-Agent") == nil { append("User-Agent: ", options.request.userAgent) }
        for header in proxy.headers where header.kind != .removal { header.append(to: &text) }
        do throws(ExchangeFailure) { _ = try StreamedRequestHead(text.span.bytes, fields: &fields) } catch { throw TransferError.unsentTunnel }
        do {
            tunnel.stream = try tunnel.connection.openStream(method: ("CONNECT" as StaticString).bytes, scheme: RawSpan(), authority: route.tunnel.span.bytes, path: RawSpan(),
                                                             fields: fields, endStream: false)
            return true
        } catch {
            switch error {
            case .tooManyStreams, .connectionClosing: return false
            case .invalidRequest, .invalidField, .headerListTooLarge, .extendedConnectUnsupported: throw TransferError.unsentTunnel
            }
        }
    }

    /// Waits for the final head on the tunnel's stream. What came after it is left in ``ProxyTunnel/wire``.
    ///
    /// - Returns: Its status.
    private func receiveAnswer(
        _ tunnel: ProxyTunnel, _ proxy: SecureState, on connection: Connection, _ authentication: Authentication?, deadline: Deadline
    ) throws(TransferError) -> Int {
        let isLate = TransferError.lateTunnel
        var status = 0
        while true {
            while !connection.pushTunnel(tunnel, proxy) {
                guard errno == EAGAIN || errno == EINTR else { throw Self.tunnelError }
                guard waitUntilReady(connection.descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw isLate }
            }
            while true {
                let (consumed, step) = try Self.readAnswer(&tunnel.connection, tunnel.wire, tunnel.stream, authentication, &status)
                tunnel.wire.consume(consumed)
                if step == .final { return status }
                if step == .needsMore { break }
            }
            if !deadline.isNone, now() >= deadline.time { throw isLate }
            guard let opened = Connection.openRecords(of: proxy, into: &tunnel.wire) else { throw Self.tunnelError }
            // (What the frames before asked for goes first.)
            if opened > 0 { continue }
            let count = proxy.session.status == .peerClosed ? 0 : proxy.receive(from: connection.descriptor, MSG_DONTWAIT)
            guard count != 0 else { throw TransferError(.couldNotConnect, "proxy closed connection") }
            guard count < 0 else { continue }
            guard errno == EAGAIN || errno == EINTR else { throw Self.tunnelError }
            guard waitUntilReady(connection.descriptor, for: Int16(POLLIN), deadline) != 0 else { throw isLate }
        }
    }

    private enum AnswerStep { case more, needsMore, final }

    private static func readAnswer(
        _ connection: inout HTTP2ClientConnection, _ wire: borrowing ByteBuffer, _ stream: HTTP2StreamID, _ authentication: Authentication?, _ status: inout Int
    ) throws(TransferError) -> (consumed: Int, step: AnswerStep) {
        var consumed = 0
        let event: HTTP2ClientEvent
        do { event = try connection.next(in: wire.unread, consumed: &consumed) } catch { throw tunnelError }
        switch event {
        case .needsMore: return (consumed, .needsMore)
        case let .head(id, begun) where id == stream: status = begun.code
        case let .field(id, field) where id == stream:
            if status == 407, field.knownName == .proxyAuthenticate { authentication?.receiveChallenge(field.value, isProxy: true) }
        case let .headEnd(id, head) where id == stream && !head.isInterim:
            _ = authentication?.judge(status: status, hasBody: false, isTunnel: true)
            return (consumed, .final)
        case let .reset(id, _) where id == stream: throw tunnelError
        default: break
        }
        return (consumed, .more)
    }
}
