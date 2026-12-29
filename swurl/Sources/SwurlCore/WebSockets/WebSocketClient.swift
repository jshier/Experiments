public import Bytes
public import BytesSockets
internal import BytesTLS
internal import Darwin
public import WebSocket
public import WebSocketDeflate

/// A message, for as long as whoever gets it looks at it: its bytes are where they were received.
@frozen
public struct WebSocketMessage: ~Escapable {
    /// The message, whole. Text is valid UTF-8.
    public let bytes: RawSpan
    public let kind: WebSocketMessageKind

    @inlinable @inline(__always) @_lifetime(copy bytes)
    public init(_ bytes: RawSpan, _ kind: WebSocketMessageKind) {
        self.bytes = bytes
        self.kind = kind
    }

    /// Text as a string. (Of ``WebSocketMessageKind/binary``, whatever its bytes make.)
    public var text: String { String(decoding: bytes, as: UTF8.self) }

    /// A message of one's own, to keep.
    public struct Owned: Sendable, Hashable {
        public var bytes: [UInt8]
        public var kind: WebSocketMessageKind

        /// Text as a string. (Of ``WebSocketMessageKind/binary``, whatever its bytes make.)
        public var text: String { String(decoding: bytes, as: UTF8.self) }
    }

    /// A copy that outlives the closure it was given to.
    public var owned: Owned { Owned(bytes: [UInt8](copying: bytes), kind: kind) }
}

/// A WebSocket to a server (RFC 6455), by calls that wait.
///
/// ```swift
/// var socket = try WebSocketClient("wss://example.com/feed")
/// try socket.send("hello")
/// while try socket.receive({ message in handle(message.bytes) }) {}
/// ```
///
/// A message is given to the closure where it was received, whole, whatever its size: nothing is copied and nothing allocated but for one in several frames. Pings are
/// answered, and the server's Close, whenever something is received.
///
/// Messages can be queued (`flushes: false`) and go out together: with ``flush(until:)``, with the next one that isn't, or before a receive waits.
///
/// One thread uses it at a time. For many at once, or for tasks, see ``WebSocketLoop``.
public struct WebSocketClient: ~Copyable {
    /// The most that's queued before it's sent whatever `flushes` says.
    private static let flushByteCount = 64 << 10
    /// From this many missing bytes on, the system is asked for all of them at once.
    private static let gatheringByteCount = 32 << 10
    private static let largestCapacity = 256 << 10
    /// Messages larger than this leave memory behind that's given back, whoever uses the WebSocket.
    private static let keptByteCount = 64 << 10

    let transport: Connection
    /// Received, and not given yet. (Of ``Connection``'s two buffers this is the one that's shown; they change places for each receive.)
    var received: ByteBuffer
    var socket: WebSocketConnection
    /// A message in several frames, as far as it has come.
    var message = ByteBuffer(capacity: 0)
    private var hasEnded = false
    /// The compression agreed, and where messages are compressed.
    var deflate: WebSocketDeflate?
    private var compressed = ByteBuffer(capacity: 0)
    /// When a large message last came or went, or, for tasks, memory was last taken; 0 once it's given back.
    private(set) var largeTime: UInt64 = 0
    /// Why nothing can be sent any more.
    private(set) var sendingFailure: WebSocketFailure?
    /// How long after that, in nanoseconds: whoever sends one after another has them all in the same memory.
    package var restingTime: UInt64 = 5_000_000_000
    /// How much later than it is it's taken to be, for tests.
    package var clockOffset = Duration.zero
    /// What the server agreed to.
    public let response: WebSocketUpgradeResponse
    /// Whether its TLS session is an earlier connection's, for tests.
    package var isResumed: Bool { transport.isResumed || transport.tls == nil && transport.proxyTLS?.session.isResumed ?? false }
    /// Why the server closed, if it did and said so.
    public private(set) var closeCode: WebSocketCloseCode?
    public private(set) var closeReason = ""

    /// Connects, and does the handshake.
    ///
    /// - Parameters:
    ///   - url: A `ws:` or `wss:` URL.
    ///   - deadline: By when it must be done.
    public init(_ url: String, _ options: WebSocketClientOptions = WebSocketClientOptions(), until deadline: Deadline = .none) throws(WebSocketFailure) {
        try self.init(url, options, by: Client(context: options.context), until: deadline)
    }

    /// The same, by a client whose names, roots, and TLS sessions are used, whatever ``WebSocketClientOptions/context`` is.
    package init(_ url: String, _ options: WebSocketClientOptions, by client: Client, until deadline: Deadline, abort: HandshakeAbort? = nil) throws(WebSocketFailure) {
        let opened = try client.openWebSocket(url, options, until: deadline, abort: abort)
        let agreed: PerMessageDeflate?
        do throws(WebSocketUpgradeError) { agreed = try options.compression?.agreed(in: opened.response) } catch { throw .upgrade(error) }
        transport = opened.connection
        response = opened.response
        received = opened.received
        var socketOptions = options.socket
        socketOptions.keepsFramesWhole = true
        if let agreed { deflate = WebSocketDeflate(agreed, role: .client, maximumMessageByteCount: options.socket.maximumMessageByteCount) }
        socketOptions.allowsCompressedMessages = agreed != nil
        socket = WebSocketConnection(role: .client, options: socketOptions)
        transport.sendFlags = MSG_DONTWAIT
    }

    // MARK: - Sending

    /// Sends a message.
    ///
    /// - Parameters:
    ///   - payload: The message: text must be UTF-8.
    ///   - flushes: Whether it goes out now, with what's queued.
    /// - Throws: ``WebSocketFailure``: ``WebSocketFailure/timedOut`` if the server doesn't take it in time; the rest stays queued.
    public mutating func send(_ payload: RawSpan, as kind: WebSocketMessageKind, flushes: Bool = true, until deadline: Deadline = .none) throws(WebSocketFailure) {
        try queue(payload, as: kind)
        if flushes || socket.outputByteCount >= Self.flushByteCount { try flush(until: deadline) }
    }

    @inline(__always)
    mutating func queue(_ payload: RawSpan, as kind: WebSocketMessageKind) throws(WebSocketFailure) {
        do throws(WebSocketSendError) {
            if deflate != nil { try deflate!.send(payload, as: kind, on: &socket, scratch: &compressed) } else { try socket.send(payload, as: kind) }
        } catch { throw .closing }
        if payload.byteCount > Self.keptByteCount { largeTime = now() }
    }

    /// Sends a message of text.
    public mutating func send(_ text: String, flushes: Bool = true, until deadline: Deadline = .none) throws(WebSocketFailure) {
        try send(text.utf8Span.span.bytes, as: .text, flushes: flushes, until: deadline)
    }

    /// Sends a ping of at most 125 bytes. The server's pong is seen by whoever receives next, and shows in ``roundTrip``.
    public mutating func sendPing(_ payload: RawSpan = RawSpan(), until deadline: Deadline = .none) throws(WebSocketFailure) {
        try queuePing(payload)
        try flush(until: deadline)
    }

    mutating func queuePing(_ payload: RawSpan) throws(WebSocketFailure) {
        do throws(WebSocketSendError) { try socket.sendPing(payload) } catch { throw .closing }
        pings.didSend(payload, at: now())
    }

    /// How long the server took to answer the last ping, as far as this end has looked; `nil` until it has. A server that's gone never does.
    public var roundTrip: Duration? { pings.roundTrip }
    private var pings = PingClock()

    /// Sends what's queued. What comes meanwhile is received, so that a server that waits for its own messages to be read isn't waited for.
    public mutating func flush(until deadline: Deadline = .none) throws(WebSocketFailure) {
        while hasUnsent {
            do throws(WebSocketFailure) { try flushSome(until: deadline) } catch {
                if case .timedOut = error {} else { giveUpSending(error) }
                throw error
            }
        }
    }

    /// Nothing goes out any more, for this reason. What the server has said is still there to be received, and what it goes on saying.
    mutating func giveUpSending(_ failure: WebSocketFailure) {
        sendingFailure = sendingFailure ?? failure
        socket.didSend(socket.outputByteCount)
    }

    private mutating func flushSome(until deadline: Deadline) throws(WebSocketFailure) {
        if let sendingFailure { throw sendingFailure }
        while socket.hasOutput || transport.hasUnsent {
            let count: Int
            do throws(SocketFailure) { count = try transport.send(from: socket) } catch { throw WebSocketFailure(error) }
            if count > 0 { socket.didSend(count) }
            guard count < 0 || transport.hasUnsent else { continue }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 || errno == EAGAIN else { throw .cut }
            try waitForRoom(until: deadline)
        }
    }

    /// Waits until more can be sent: for the socket's room, or, on a stream of HTTP/2, for its window, which only comes with what's received.
    private mutating func waitForRoom(until deadline: Deadline) throws(WebSocketFailure) {
        // (A server that sends without end always has something for `poll` to tell.)
        if !deadline.isNone, now() >= deadline.time { throw .timedOut }
        let seeksWindow = transport.isWaitingForWindow
        guard !seeksWindow || !hasEnded else { throw .cut }
        // (As much as one message may be: more, and the server has to wait after all. A stream's server does for its own window: `receiveMeanwhile()`.)
        let reads = !hasEnded && (seeksWindow || !hasEnough), writes = !seeksWindow || transport.isProxyWaiting
        let events = transport.waitForEvents((writes ? Int16(POLLOUT) : 0) | (reads ? Int16(POLLIN) : 0), until: deadline)
        guard events != 0 else { throw .timedOut }
        guard reads, events & ~Int16(POLLOUT) != 0 else { return }
        let count = receiveMeanwhile()
        if count == 0 || count < 0 && errno != EAGAIN && errno != EINTR { hasEnded = true }
    }

    /// Whether as much waits to be looked at as one message may be.
    private var hasEnough: Bool { received.unreadByteCount >= socket.options.maximumMessageByteCount }

    /// Receives what there is while something is to be sent, and keeps it.
    ///
    /// - Returns: How much that was; 0 at the end; -1 with `errno`.
    mutating func receiveMeanwhile() -> Int {
        transport.holdsWindow = hasEnough
        if received.availableCapacity < Self.gatheringByteCount { received.reserveCapacity(received.capacity * 2 + Self.gatheringByteCount) }
        swap(&received, &transport.received)
        let count = transport.receiveOpenNow(), error = errno
        swap(&received, &transport.received)
        errno = error
        return count
    }

    // MARK: - Receiving

    /// Waits for the next message, and gives it to `body`.
    ///
    /// - Returns: Whether there was one: `false` once the server has closed (``closeCode``).
    /// - Throws: ``WebSocketFailure``. After ``WebSocketFailure/timedOut`` it can be called again; what has come of a message is kept.
    public mutating func receive(until deadline: Deadline = .none, _ body: (WebSocketMessage) -> Void) throws(WebSocketFailure) -> Bool {
        var hasReceived = false
        while true {
            switch try step(body) {
            case .message: return true
            case .other: continue
            case .closed:
                // (Its answer, or what it did wrong.)
                try? flush(until: deadline.earlier(Deadline(after: 1_000_000_000, from: now())))
                if let failure = socket.failure { throw .violation(failure) }
                return false
            case .needsMore:
                // (A server that sends pings, or a message without end, never lets this wait. What's there already is received whatever the time.)
                if hasReceived, !deadline.isNone, now() >= deadline.time { throw .timedOut }
                try receiveMore(until: deadline)
                hasReceived = true
            }
        }
    }

    /// The next message, as a value of its own: to answer it, among others, which the closure can't. `nil` once the server has closed.
    public mutating func receive(until deadline: Deadline = .none) throws(WebSocketFailure) -> WebSocketMessage.Owned? {
        var message: WebSocketMessage.Owned?
        _ = try receive(until: deadline) { message = $0.owned }
        return message
    }

    enum Step {
        case message, other, closed, needsMore
    }

    /// Takes one event out of what's received.
    @inline(__always)
    mutating func step(_ body: (WebSocketMessage) -> Void) throws(WebSocketFailure) -> Step {
        guard !socket.isClosed else { return .closed }
        guard !received.isEmpty else { return .needsMore }
        var bytes = received.unread, step = Step.other
        let count = bytes.byteCount
        do throws(WebSocketError) {
            switch try socket.next(in: &bytes) {
            case let .message(part):
                if part.isCompressed, deflate != nil {
                    if part.bytes.byteCount == 0 { Self.passTime(of: &socket, clockOffset) }
                    if try deflate!.open(part, into: &message, &socket) {
                        body(WebSocketMessage(message.unread, part.kind))
                        if message.unreadByteCount > Self.keptByteCount { largeTime = now() }
                        message.removeAll()
                        step = .message
                    }
                } else if part.isWhole {
                    body(WebSocketMessage(part.bytes, part.kind))
                    if part.bytes.byteCount > Self.keptByteCount { largeTime = now() }
                    step = .message
                } else {
                    if part.bytes.byteCount == 0 { Self.passTime(of: &socket, clockOffset) }
                    if message.append(part) {
                        body(WebSocketMessage(message.unread, part.kind))
                        if message.unreadByteCount > Self.keptByteCount { largeTime = now() }
                        message.removeAll()
                        step = .message
                    }
                }
            case .ping: Self.passTime(of: &socket, clockOffset)
            case .pong:
                pings.didReceive(socket.controlPayload, at: now())
                Self.passTime(of: &socket, clockOffset)
            case let .close(code):
                closeCode = code
                closeReason = String(validUTF8PrefixOf: socket.controlPayload)
                step = .closed
            case .needsMore: step = .needsMore
            }
        } catch { step = .closed }
        let left = bytes.byteCount
        received.consume(count - left)
        return step
    }

    /// Has what brings no message forgiven with time: a server that sends a ping every minute does nothing wrong, however long it does.
    private static func passTime(of socket: inout WebSocketConnection, _ offset: Duration) { socket.passTime(to: .now + offset) }

    // MARK: - Memory

    /// The memory it has for messages, and what TLS makes of them, in bytes.
    package var messageCapacity: Int { received.capacity + transport.received.capacity + message.capacity + compressed.capacity + transport.transitByteCount }

    /// Gives back what messages needed, if no large one has come or gone for ``restingTime``.
    ///
    /// - Returns: When to look again; `nil` if there's nothing left to give back.
    package mutating func rest(at time: UInt64) -> UInt64? {
        guard largeTime > 0 else { return nil }
        guard time >= largeTime &+ restingTime else { return largeTime &+ restingTime }
        largeTime = 0
        // (Of a message that has come in part, everything stays; it's large itself, or was no reason.)
        Self.shrink(&received)
        Self.shrink(&transport.received)
        Self.shrink(&message)
        Self.shrink(&compressed)
        transport.releaseMemory()
        socket.releaseMemory()
        deflate?.releaseMemory()
        return nil
    }

    /// Something is about to come or go for a task: what that needs goes after ``restingTime``. (One look at the clock for all until then.)
    @inline(__always)
    private mutating func noteMemory() { if largeTime == 0 { largeTime = now() } }

    private static func shrink(_ buffer: inout ByteBuffer) { if buffer.isEmpty, buffer.capacity > 0 { buffer = ByteBuffer(capacity: 0) } }

    /// For tests: a turn of a connection over HTTP/3 that has been silent for as long as it takes to rest.
    ///
    /// - Returns: Whether it needs no other for its memory's sake.
    package func restsAfterTurn() -> Bool {
        guard let tunnel = transport.http3Tunnel else { return true }
        return tunnel.restsAfterTurn()
    }

    // MARK: - For tasks

    /// Whether it's the server's window that sending waits for, whatever room the socket has.
    var isWaitingForWindow: Bool { transport.isWaitingForWindow }

    var hasUnsent: Bool { socket.hasOutput || transport.hasUnsent && sendingFailure == nil }

    /// Sends what's queued, as far as the system takes it.
    ///
    /// - Returns: Whether that was all.
    mutating func pushNow() throws(WebSocketFailure) -> Bool {
        if hasUnsent { noteMemory() }
        while hasUnsent {
            if let sendingFailure { throw sendingFailure }
            let count: Int
            do throws(SocketFailure) { count = try transport.send(from: socket) } catch { throw WebSocketFailure(error) }
            if count > 0 { socket.didSend(count) }
            if count < 0 {
                if errno == EINTR { continue }
                guard errno == EAGAIN else { throw .cut }
                return false
            }
            if transport.hasUnsent { return false }
        }
        return true
    }

    /// Receives what's there.
    ///
    /// - Returns: Whether that was all there is; `nil` with `errno` for nothing, `ECONNRESET` if nothing more will come.
    mutating func receiveNow() -> Bool? {
        noteMemory()
        transport.holdsWindow = false
        let missing = socket.awaitedByteCount - received.unreadByteCount
        makeRoom(for: missing)
        let isPlain = transport.isPlain
        var room = 0
        swap(&received, &transport.received)
        if isPlain {
            // (Room at the end, for all that's missing.)
            if missing > transport.received.freeCapacity { transport.received.compact() }
            room = transport.received.freeCapacity
        }
        let count = transport.receiveOpenNow()
        let error = errno
        swap(&received, &transport.received)
        guard count > 0 else {
            errno = count == 0 ? ECONNRESET : error
            return nil
        }
        return isPlain && count < room
    }

    private mutating func makeRoom(for missing: Int) {
        let count = Swift.max(missing, 1)
        guard count > received.availableCapacity else { return }
        received.reserveCapacity(Swift.max(received.unreadByteCount + count, Connection.initialCapacity))
    }

    /// Sends what's queued, and waits for more bytes.
    private mutating func receiveMore(until deadline: Deadline) throws(WebSocketFailure) {
        if hasUnsent {
            // (Whoever can't send any more can still be sent to.)
            do throws(WebSocketFailure) { try flush(until: deadline) } catch { if sendingFailure == nil { throw error } }
        }
        guard !hasEnded else { throw .cut }
        transport.holdsWindow = false
        if largeTime > 0, received.isEmpty, !transport.hasUnreadSecurely {
            // (One more call than without, for five seconds after a large message.)
            _ = transport.waitForEvents(Int16(POLLIN), until: deadline.earlier(Deadline(time: largeTime &+ restingTime)))
            _ = rest(at: now())
        }
        let missing = socket.awaitedByteCount - received.unreadByteCount
        makeRoom(for: missing)
        // All that's missing of a large message at once, not one call for every piece the network brings. (It can't be told of a deadline.)
        if missing >= Self.gatheringByteCount, deadline.isNone, transport.isPlain, !transport.isNonblocking {
            received.compact()
            let count = received.receive(from: transport.descriptor, atMost: missing, MSG_WAITALL)
            if count == 0 { throw .cut }
            guard count > 0 || errno == EINTR else { throw .cut }
            return
        }
        swap(&received, &transport.received)
        defer { swap(&received, &transport.received) }
        do throws(SocketFailure) {
            guard try transport.receive(until: deadline) > 0 else { throw .system(ECONNRESET) }
        } catch { throw WebSocketFailure(error) }
        // Whoever fills it has more to say than fits.
        let buffer = transport.received.unreadByteCount
        if buffer == transport.received.capacity, buffer < Self.largestCapacity { transport.received.reserveCapacity(buffer * 2) }
    }

    // MARK: - Closing

    /// Closes: says so, and waits for the server's answer. Messages that still come are dropped.
    ///
    /// - Parameter deadline: By when the answer must have come. In five seconds, unless it's given.
    public consuming func close(_ code: WebSocketCloseCode = .normal, reason: String = "", until deadline: Deadline? = nil) {
        let deadline = Deadline.closing(deadline)
        socket.close(code, reason: reason.utf8Span.span.bytes)
        // (By then, whatever the server still has to say.)
        while (try? receive(until: deadline, { _ in })) == true, now() < deadline.time {}
    }
}

/// How long a peer takes to answer a ping.
struct PingClock {
    private var last: (payload: [UInt8], time: UInt64)?
    /// For the last ping; `nil` until its pong has come.
    private(set) var roundTrip: Duration?

    mutating func didSend(_ payload: RawSpan, at time: UInt64) {
        last = ([UInt8](copying: payload), time)
        roundTrip = nil
    }

    /// (A pong nobody asked for, or for an earlier ping, says nothing of the last one.)
    mutating func didReceive(_ pong: RawSpan, at time: UInt64) {
        guard let last, pong.byteCount == last.payload.count, [UInt8](copying: pong) == last.payload else { return }
        self.last = nil
        roundTrip = .nanoseconds(time &- last.time)
    }
}

extension Connection {
    /// What there is, opened, without waiting: 0 at the end, or if it can't be opened, -1 with `errno` when nothing has come.
    func receiveOpenNow() -> Int {
        guard tls != nil else { return receiveNow() }
        let before = received.unreadByteCount
        // (Records there was no room for the last time: the socket doesn't tell of them.)
        if hasWholeRecord {
            _ = try? openRecords()
            if received.unreadByteCount > before { return received.unreadByteCount - before }
        }
        // (Its end came along with the last of the data, or what isn't TLS after good records. Nothing follows, and nobody tells of it again.)
        guard tls!.session.status == .connected else { return 0 }
        let count = receiveSecurelyNow()
        return count == 0 ? received.unreadByteCount - before : count
    }

    /// Whether there's something to receive that no event tells of.
    var hasUntold: Bool { !isPlain && (hasWholeRecord || tunnel?.hasMore ?? http3Tunnel?.hasMore ?? false || tls.map { $0.session.status != .connected } ?? false) }

    /// Whether a stream's window stays shut: whoever receives only to be able to send has enough for now.
    var holdsWindow: Bool {
        get { tunnel?.holdsWindow ?? http3Tunnel?.holdsWindow ?? false }
        set {
            tunnel?.holdsWindow = newValue
            http3Tunnel?.holdsWindow = newValue
        }
    }

    /// Sends some of what a client's WebSocket has queued, or what TLS has of it; -1 with `errno`.
    func send(from socket: borrowing WebSocketConnection) throws(SocketFailure) -> Int {
        // (A client's queue is one segment: its payloads are masked, and so copied.)
        guard socket.hasOutput else { return try sendAvailable(RawSpan(), RawSpan()) }
        return try sendAvailable(socket.segment(at: 0).bytes, RawSpan())
    }
}

extension ByteBuffer {
    /// Adds a part to a message in several frames; whether that was the last.
    mutating func append(_ part: WebSocketMessagePart) -> Bool {
        if part.isFirst { removeAll() }
        let count = part.bytes.byteCount
        // (At least twice the size, so that a message in many frames isn't copied for each.)
        if count > availableCapacity { reserveCapacity(Swift.max(unreadByteCount + count, capacity * 2)) }
        append(copying: part.bytes)
        return part.isLast
    }
}
