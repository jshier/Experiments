internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import Darwin
internal import HTTP1
internal import HTTP3
internal import HTTPBytes
internal import WebSocket

/// A WebSocket as a stream of an HTTP/3 connection (RFC 9220): what's sent and received is the stream's DATA, and the code above has what a socket would give it, as with
/// ``ProxyTunnel``: `recv` and `send`, with `errno`. Three things are different:
///
/// - Room, which only comes with what's received: ``Connection/isWaitingForWindow``.
/// - The time: QUIC has things to do when nothing comes (``wakeTime``), which is why whoever waits does it by ``Connection/waitUntilReady(for:until:)``.
/// - What was sent is this process's to move, until the server has it: ``hasUnsent`` is also what the network has no room for yet.
final class HTTP3Tunnel {
    let state: HTTP3State
    let stream: QUICStreamID
    /// Bytes that count as sent, and are in a frame that has begun: the stream had no room for them. A batch at most.
    private var owed = ByteBuffer(capacity: 0)
    /// Whether what comes is left where it is, so that the server has to wait: whoever receives only to be able to send has enough for now.
    var holdsWindow = false
    /// Whether the last receive ended before the socket had nothing more: nobody says so again.
    private(set) var hasMore = false
    private var isFinished = false
    /// When HTTP/3 was last told the time.
    private var lastPass: UInt64 = 0
    /// Why nothing more comes: 0 for the server's end, or an `errno`.
    private(set) var end: Int32?
    /// The connection is over, for this reason; what came before may still be unread, and only then it's the ``end``.
    private var ending: Int32?
    /// Why nothing more is taken.
    private(set) var cut: Int32? { didSet { owed = ByteBuffer(capacity: 0) } }
    /// The answer to the request.
    fileprivate var answer = Answer()

    fileprivate struct Answer {
        var status = HTTPStatus.ok, fields = HTTPFieldStore(), isWhole = false
    }

    /// The most framed at once.
    private static let batchByteCount = 64 << 10
    /// The most receives in a row, none of which brings anything of the stream's, before others have their turn.
    private static let maximumFruitlessCount = 100

    init(_ state: HTTP3State, _ stream: QUICStreamID) {
        self.state = state
        self.stream = stream
    }

    /// Whether some of what was sent waits here: for the socket, the network, or the server's window.
    var hasUnsent: Bool { cut == nil && (!owed.isEmpty || state.session.isBlocked || state.session.quic.hasUnsentData(on: stream)) }
    /// Whether receiving brings something, an end too, that no event tells of.
    var hasUnread: Bool { end == nil && (hasMore || isFinished || ending != nil || state.session.quic.readableByteCount(of: stream) > 0) }
    /// When there's something to do though nothing comes.
    /// (Not once it's all over: a socket that was refused asks to be looked at again for ever.)
    var wakeTime: UInt64 { (end ?? ending) != nil && cut != nil ? .max : state.session.nextTime(keepsAlive: true) }
    /// How often ``tick()`` was called, for tests of whether anybody keeps on calling it.
    private(set) var tickCount = 0

    // MARK: Receiving

    /// As `recv`, without waiting: the server's next bytes, added to `buffer`; 0 at its end; -1 with `errno`.
    func receive(into buffer: inout ByteBuffer) -> Int {
        let before = buffer.unreadByteCount
        var fruitless = 0, isQuiet = false
        hasMore = false
        while true {
            // (What came while something was sent, first.)
            readEvents()
            if !holdsWindow { read(stream, isFinished: isFinished, into: &buffer) }
            let count = buffer.unreadByteCount &- before
            if count > 0 {
                // (A server that waits for room doesn't wait for this side's next word.)
                if state.session.quic.hasLimitsToSend { state.session.sendReady() }
                return count
            }
            if end == nil, let ending {
                // (What's left where it is comes before the end.)
                if holdsWindow, state.session.quic.readableByteCount(of: stream) > 0 { return Connection.fail(EAGAIN) }
                end = ending
            }
            if let end { return end == 0 ? 0 : Connection.fail(end) }
            guard !isQuiet else { return Connection.fail(EAGAIN) }
            guard fruitless < Self.maximumFruitlessCount else {
                hasMore = true
                return Connection.fail(EAGAIN)
            }
            fruitless &+= 1
            isQuiet = !step()
        }
    }

    /// Does what's to be done though nobody receives: answers what has come, and what the time asks for. The server's bytes stay where they are.
    ///
    /// - Returns: Whether there's something to receive, or an end.
    func tick() -> Bool {
        tickCount &+= 1
        var fruitless = 0
        while step() {
            readEvents()
            fruitless &+= 1
            guard fruitless < Self.maximumFruitlessCount else { break }
        }
        push()
        return end != nil || hasUnread
    }

    /// Sends what waits, and takes a batch of datagrams.
    ///
    /// - Returns: Whether there were any.
    private func step() -> Bool {
        push()
        do throws(SocketFailure) { _ = try state.session.step(until: .none, waits: false) } catch {
            lose()
            return false
        }
        let time = now()
        if time &- lastPass > 5_000_000_000 {
            lastPass = time
            state.connection.passTime(to: .now)
        }
        return !state.session.isQuiet
    }

    private func fail(_ code: Int32) { (end, cut) = (end ?? code, cut ?? EPIPE) }

    /// The connection is over: nothing goes out any more, and what has come is still to be read.
    private func lose() { (ending, cut) = (ending ?? ECONNRESET, cut ?? EPIPE) }

    /// The server broke HTTP/3's rules.
    private func fail(_ error: HTTP3Error) {
        let code = switch error { case let .connection(code), let .stream(code): code }
        state.session.quic.close(code: code.rawValue, now: now())
        state.session.sendReady()
        fail(EPROTO)
    }

    /// Goes through what has happened, but for the bytes on the stream.
    private func readEvents() {
        while let event = state.session.quic.nextEvent() {
            do throws(HTTP3Error) {
                switch event {
                case let .streamReadable(id): if id != stream { readOther(id, isFinished: false) }
                case let .streamFinished(id): if id == stream { isFinished = true } else { readOther(id, isFinished: true) }
                case let .streamReset(id, code, _):
                    _ = try state.connection.didReset(HTTP3StreamID(id.rawValue), code: HTTP3ErrorCode(rawValue: code))
                    if id == stream { fail(ECONNRESET) }
                case let .streamStopped(id, _, _):
                    try state.connection.didStopSending(HTTP3StreamID(id.rawValue))
                    if id == stream { cut = cut ?? EPIPE }
                case let .streamWritable(id): state.connection.didBecomeWritable(HTTP3StreamID(id.rawValue))
                case .closed: lose()
                case .certificateDecision, .established, .confirmed, .streamsAvailable, .streamDiscarded: break
                }
            } catch { fail(error) }
        }
    }

    private func readOther(_ id: QUICStreamID, isFinished: Bool) {
        var nothing = ByteBuffer(capacity: 0)
        read(id, isFinished: isFinished, into: &nothing)
    }

    /// Reads all there is on a stream.
    private func read(_ id: QUICStreamID, isFinished: Bool, into buffer: inout ByteBuffer) {
        while end == nil {
            let result = Self.readEvent(&state.connection, state.session.quic, id, isFinished: isFinished, stream, &answer, into: &buffer)
            if result.consumed > 0 { state.session.quic.consume(result.consumed, from: id) }
            switch result.step {
            case .more: break
            case .end: end = 0
            case let .needsMore(isEnd): if isEnd || result.consumed == 0 || state.session.quic.readableByteCount(of: id) == 0 { return }
            case let .stop(id, code): state.session.quic.stopReceiving(QUICStreamID(rawValue: id.rawValue), code: code.rawValue)
            case let .reset(code):
                state.session.quic.cancel(stream, code: code.rawValue)
                state.session.sendReady()
                fail(ECONNRESET)
            case let .failed(error): fail(error)
            }
        }
    }

    private enum Step {
        case more, end
        case needsMore(isEnd: Bool)
        case stop(HTTP3StreamID, HTTP3ErrorCode)
        case reset(HTTP3ErrorCode)
        case failed(HTTP3Error)
    }

    private static func readEvent(
        _ http3: inout HTTP3ClientConnection, _ quic: borrowing QUICClientConnection, _ id: QUICStreamID, isFinished: Bool, _ stream: QUICStreamID, _ answer: inout Answer,
        into buffer: inout ByteBuffer
    ) -> (consumed: Int, step: Step) {
        // (The bytes are in a ring: the stream ends after the last of its two pieces.)
        let isEnd = isFinished && quic.readableBytes(of: id).byteCount == quic.readableByteCount(of: id), ours = HTTP3StreamID(stream.rawValue)
        var consumed = 0
        do throws(HTTP3Error) {
            switch try http3.next(in: quic.readableBytes(of: id), isFinished: isEnd, on: HTTP3StreamID(id.rawValue), consumed: &consumed) {
            case let .data(id, bytes) where id == ours:
                // (More follows, as a rule.)
                if bytes.byteCount > buffer.availableCapacity { buffer.reserveCapacity(Swift.max(buffer.unreadByteCount &+ bytes.byteCount, buffer.capacity &* 2)) }
                buffer.append(copying: bytes)
            case let .head(id, status) where id == ours:
                answer.status = status
                answer.fields.removeAll()
            // (Its grammar was checked, and its size is a field section's.)
            case let .field(id, field) where id == ours: try? answer.fields.append(field)
            case let .headEnd(id, head) where id == ours: answer.isWhole = !head.isInterim
            case let .end(id) where id == ours: return (consumed, .end)
            // (Trailers have no place here: RFC 9114 §4.4.)
            case let .trailers(id) where id == ours: return (consumed, .reset(.messageError))
            case let .reset(id, reset) where id == ours: return (consumed, .reset(reset.code))
            case let .stopReceiving(id, code): return (consumed, .stop(id, code))
            case .needsMore: return (consumed, .needsMore(isEnd: isEnd))
            default: break
            }
        } catch { return (consumed, .failed(error)) }
        return (consumed, .more)
    }

    // MARK: Sending

    /// As `send`, of `head` and `body` in one, a batch at most.
    ///
    /// - Returns: The bytes taken, whether or not they've left (``hasUnsent``); -1 with `errno`, `EAGAIN` while there's no room.
    func send(_ head: RawSpan, _ body: RawSpan) -> Int {
        if let end, end != 0 { return Connection.fail(end) }
        if let cut { return Connection.fail(cut) }
        push()
        guard owed.isEmpty else { return Connection.fail(EAGAIN) }
        let byteCount = Swift.min(head.byteCount &+ body.byteCount, Self.batchByteCount)
        guard byteCount > 0 else {
            state.session.sendReady()
            return 0
        }
        guard let count = state.connection.sendData(byteCount: byteCount, endStream: false, on: HTTP3StreamID(stream.rawValue)), count > 0 else { return Connection.fail(EPIPE) }
        let written = writeSegments(head, body)
        // (Counted, and the frame's: they go before anything else.)
        if written < count {
            let first = head.extracting(droppingFirst: Swift.min(written, head.byteCount)).extracting(first: count &- written)
            owed.reserveCapacity(count &- written)
            owed.append(copying: first)
            owed.append(copying: body.extracting(droppingFirst: Swift.max(0, written &- head.byteCount)).extracting(first: count &- written &- first.byteCount))
        }
        state.session.sendReady()
        return count
    }

    /// Gives QUIC what waits here, as far as it takes it.
    private func push() {
        let written = Self.writeSegments(state, owed.unread, RawSpan())
        owed.consume(written)
        // (A batch that waited once isn't kept for the next.)
        if owed.isEmpty, owed.capacity > 0 { owed = ByteBuffer(capacity: 0) }
    }

    private func writeSegments(_ head: RawSpan, _ body: RawSpan) -> Int { Self.writeSegments(state, head, body) }

    /// Gives QUIC HTTP/3's frames, whose bytes are `head`'s and then `body`'s.
    ///
    /// - Returns: How many of those it took.
    private static func writeSegments(_ state: HTTP3State, _ head: RawSpan, _ body: RawSpan) -> Int {
        var position = 0
        while let (stream, written) = writeSegment(state.connection, head, body, from: position, to: &state.session.quic) {
            position &+= state.connection.didSend(written, on: stream)
        }
        return position
    }

    private static func writeSegment(
        _ http3: borrowing HTTP3ClientConnection, _ head: RawSpan, _ body: RawSpan, from position: Int, to quic: inout QUICClientConnection
    ) -> (stream: HTTP3StreamID, written: Int)? {
        guard let segment = http3.nextSegment else { return nil }
        let id = QUICStreamID(rawValue: segment.stream.rawValue), fromHead = Swift.min(position, head.byteCount)
        let first = head.extracting(droppingFirst: fromHead).extracting(first: segment.bodyByteCount)
        let second = body.extracting(droppingFirst: Swift.min(position &- fromHead, body.byteCount)).extracting(first: segment.bodyByteCount &- first.byteCount)
        var written = segment.bytes.byteCount > 0 ? quic.write(segment.bytes, to: id) : 0
        if written == segment.bytes.byteCount, first.byteCount > 0 { written &+= quic.write(first, to: id) }
        if written == segment.bytes.byteCount &+ first.byteCount, second.byteCount > 0 { written &+= quic.write(second, to: id) }
        return (segment.stream, written)
    }

    // MARK: The answer

    /// Goes on until the server has answered the request.
    fileprivate func waitForAnswer(until deadline: Deadline) throws(WebSocketFailure) {
        var nothing = ByteBuffer(capacity: 0)
        // (What comes right after the answer stays where it is.)
        while true {
            readEvents()
            while !answer.isWhole, end == nil {
                let result = Self.readEvent(&state.connection, state.session.quic, stream, isFinished: isFinished, stream, &answer, into: &nothing)
                if result.consumed > 0 { state.session.quic.consume(result.consumed, from: stream) }
                if case let .failed(error) = result.step { fail(error) }
                if case .reset = result.step { fail(ECONNRESET) }
                if case .end = result.step { end = 0 }
                if case .needsMore = result.step { break }
            }
            if answer.isWhole { return }
            guard end == nil, ending == nil else { throw .cut }
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            push()
            do throws(SocketFailure) { _ = try state.session.step(until: deadline) } catch { throw WebSocketFailure(error) }
        }
    }
}

// MARK: - As a socket

extension Connection {
    /// `poll`, for one descriptor: the socket's. Where QUIC has something to do before anything comes, it returns then, as if something had: receiving does it.
    func waitForEvents(_ events: Int16, until deadline: Deadline) -> Int16 {
        guard let http3Tunnel else { return waitUntilReady(descriptor, for: events, deadline) }
        let wake = http3Tunnel.wakeTime
        let ready = waitUntilReady(descriptor, for: events, deadline.earlier(Deadline(time: wake)))
        return ready == 0 && wake <= deadline.time && now() >= wake ? Int16(POLLIN) : ready
    }
}

// MARK: - Asking for it

extension Client {
    /// Opens the stream, once the server's settings are there.
    ///
    /// - Returns: `nil` if they don't allow it.
    func openHTTP3Stream(
        of handshake: inout WebSocketClientHandshake, to url: borrowing HTTPURL, _ fields: borrowing HTTPFieldStore, on connection: Connection, until deadline: Deadline
    ) throws(WebSocketFailure) -> WebSocketTransport? {
        let state = connection.http3!
        do throws(SocketFailure) { try state.waitForSettings(until: deadline) } catch {
            // (A connection that ends before it says what it can do leaves TCP to be tried.)
            guard case .system = error else { throw WebSocketFailure(error) }
            return nil
        }
        guard let stream = state.session.quic.openStream() else { return nil }
        let streamFields: HTTPFieldStore
        do throws(WebSocketUpgradeWriterError) { streamFields = try handshake.streamFields(adding: fields) } catch { throw .invalidRequest(error) }
        let authority = Self.authority(of: url), target = Self.target(of: url)
        guard let target else { throw .transfer(TransferError(.malformedURL, "URL rejected")) }
        do throws(HTTP3OpenStreamError) {
            try state.connection.openTunnel(HTTP3StreamID(stream.rawValue), protocol: ("websocket" as StaticString).bytes, scheme: ("https" as StaticString).bytes,
                                            authority: authority.span.bytes, path: target.span.bytes, fields: streamFields)
        } catch {
            if case .extendedConnectUnsupported = error { return nil }
            throw .invalidRequest(.head(.invalidFieldValue))
        }
        let tunnel = HTTP3Tunnel(state, stream)
        try tunnel.waitForAnswer(until: deadline)
        let response: WebSocketUpgradeResponse
        do throws(WebSocketUpgradeError) { response = try handshake.response(status: tunnel.answer.status, fields: tunnel.answer.fields) } catch {
            guard case .refused = error, let refusal = handshake.refusal else { throw .upgrade(error) }
            throw .refused(refusal)
        }
        connection.http3Tunnel = tunnel
        return WebSocketTransport(connection: connection, received: ByteBuffer(capacity: 0), response: response)
    }
}
