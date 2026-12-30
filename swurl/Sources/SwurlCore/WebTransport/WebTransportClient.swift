internal import Bytes
internal import BytesQUIC
public import BytesSockets
internal import Darwin
public import HTTP3
public import HTTPBytes
public import WebTransport

/// One of a session's streams.
public typealias WebTransportStreamID = HTTP3StreamID

/// How a session is made, and what it accepts.
public struct WebTransportClientOptions: Sendable {
    /// The application's protocols, and limits beside QUIC's.
    public var session = WebTransportOptions()
    /// Fields of the request besides its own: `Origin`, `Authorization`.
    public var fields = HTTPFieldStore()
    /// Addresses, timeouts, and TLS. (What it says of requests and versions of HTTP isn't looked at.) Nothing takes a session through a proxy yet: there's none for a URL
    /// that one applies to, and `no_proxy` (``ProxySettings/bypassed``) says for which ones it doesn't.
    public var transfer = TransferOptions()
    /// How many streams the server may have open at once.
    public var serverBidirectionalStreams = 128
    public var serverUnidirectionalStreams = 128
    /// How much the server may send that wasn't read, on one stream and on all.
    public var streamReceiveWindow = 24 << 20
    public var connectionReceiveWindow = 48 << 20
    /// How much may wait to be read or sent of datagrams: when it's full, the oldest go.
    public var datagramReceiveBuffer = 1 << 20
    public var datagramSendBuffer = 1 << 20
    /// How long a datagram may wait to be sent before it's dropped; `nil` for as long as it takes.
    public var maximumDatagramAge: Duration?
    /// The TLS sessions, roots, and certificates it has in common with others. (A ``ConnectionContext`` of one's own keeps it apart: servers can tell those who share one.)
    public var context = ConnectionContext.shared

    public init() {}
}

/// What a connection for a session offers.
struct WebTransportConnectionOptions: Sendable {
    var quic = QUICConfiguration()
    var http3 = HTTP3ClientOptions()

    init(_ options: WebTransportClientOptions) {
        // (HTTP/3's own three streams come on top.)
        quic.serverUnidirectionalStreams = options.serverUnidirectionalStreams + 3
        quic.serverBidirectionalStreams = options.serverBidirectionalStreams
        quic.streamReceiveWindow = options.streamReceiveWindow
        quic.connectionReceiveWindow = options.connectionReceiveWindow
        quic.maximumDatagramFrameByteCount = 65_535
        quic.datagramReceiveBuffer = options.datagramReceiveBuffer
        quic.datagramSendBuffer = options.datagramSendBuffer
        // (0 is for ever there.)
        quic.maximumDatagramAge = options.maximumDatagramAge.map { Swift.max($0.wholeNanoseconds, 1) } ?? 0
        quic.reliableResets = [.current, .draft07]
        options.session.prepare(&http3)
    }
}

/// Why there's no session, or not any more.
public enum WebTransportFailure: Error, Sendable {
    /// There's no connection to the server: its name, its address, TLS, QUIC. (Not for want of time: ``timedOut``.)
    case transfer(TransferError)
    /// The server has no WebTransport, or none that this end knows; or the options can't be made a request of.
    case unavailable(WebTransportOpenError)
    /// The server answered with something else: a redirect, a 404.
    case refused(HTTPStatus)
    /// The server broke the protocol, and was told.
    case violation(HTTP3ErrorCode)
    /// The session was closed, by the server unless this end did, with the application's code and message.
    case closed(code: UInt32, message: String)
    /// The connection ended without the server closing the session.
    case cut
    /// The time given is over, whatever was waited for. A session that was being made is gone, and there's nothing to use; one that's open can still be used, and the call made again.
    case timedOut
    /// The task was cancelled. A session that's open can still be used, by another.
    case cancelled

    init(_ failure: SocketFailure) {
        switch failure {
        case .timedOut: self = .timedOut
        case .system, .source, .tls: self = .cut
        case let .transfer(error): self.init(error)
        }
    }

    /// (Time that's over is that, whatever was waited for: an address, a proxy, TLS.)
    init(_ error: TransferError) { self = error.code == .timedOut ? .timedOut : .transfer(error) }
}

/// What happened in a session.
public enum WebTransportClientEvent: Sendable, Hashable {
    /// Datagrams came: read them with ``WebTransportClient/readDatagram(_:)`` until there are none.
    case datagrams
    /// The server opened a stream. It may have bytes to read already.
    case streamOpened(WebTransportStreamID)
    /// There's more to read on a stream, or its end: read it with ``WebTransportClient/read(from:_:)`` until there's nothing.
    case readable(WebTransportStreamID)
    /// There's room for datagrams again, after ``WebTransportClient/sendDatagram(_:dropsOldest:)`` had none.
    case datagramsWritable
    /// There's room again on a stream that didn't take all of the last write.
    case writable(WebTransportStreamID)
    /// The server gave up sending on a stream, with its application's code; `nil` if it gave none.
    case reset(WebTransportStreamID, code: UInt32?)
    /// The server wants no more on a stream, with its application's code: nothing can be written to it any more.
    case stopped(WebTransportStreamID, code: UInt32?)
    /// The server allows more streams, after ``WebTransportClient/openStream(bidirectional:)`` couldn't open one.
    case streamsAvailable
    /// The server would like the session to end: nothing else changes.
    case draining
}

/// What became of a datagram that was to be sent.
public enum WebTransportDatagramResult: Sendable {
    /// It goes out when the network lets it, once. It may be lost on the way, as any.
    case queued
    /// There's no room now: ``WebTransportClientEvent/datagramsWritable`` says when there is.
    case full
    /// It's larger than ``WebTransportClient/maximumDatagramByteCount``.
    case tooLarge
    /// The session is over.
    case over
}

/// A WebTransport session with a server (draft-ietf-webtrans-http3-17, and those before it), over an HTTP/3 connection of its own, by calls that wait.
///
/// ```swift
/// var session = try WebTransportClient.connect(to: "https://example.com/game")
/// session.sendDatagram(position)
/// let stream = try session.openStream()!
/// session.write(request, to: stream, isLast: true)
/// while true {
///     switch try session.next() {                  // sends what's written, and waits; throws once the session is over
///     case .datagrams: while session.readDatagram({ use($0) }) {}
///     case let .readable(id): while session.read(from: id, { use($0); return $0.byteCount }) > 0 {}
///     default: break
///     }
/// }
/// ```
///
/// Bytes are read where QUIC put them together, and written into the memory they're sent from. What's written goes out with ``flush()``, or when ``next(until:)`` waits: until
/// then writes gather, and share packets.
///
/// One thread uses it at a time. For tasks, see ``AsyncWebTransport``.
public struct WebTransportClient: ~Copyable {
    let transport: Connection
    let state: HTTP3State
    var session: WebTransportSession
    private var streams = WebTransportStreams()
    private let datagramSendBuffer: Int
    /// Whether a datagram found no room, and an event is owed when there's some.
    private var awaitsDatagramRoom = false
    /// Whether datagrams that wait to be read were told of.
    private var hasToldOfDatagrams = false
    /// Whether the server's streams and datagrams from before it accepted are still to be told of.
    private var hasHeld = false
    /// When HTTP/3 was last told the time.
    private var lastPass: UInt64 = 0
    /// Whether nothing has come or gone since memory was given back.
    private var isResting = false
    /// Events that came with another.
    private var pending: [WebTransportClientEvent] = []
    /// Those of the server's streams that came before it accepted (at most 16), and what became of them until then.
    private var held: [WebTransportStreamID] = []
    private var heldEvents: [QUICEvent] = []
    /// Whether a read that ends a stream sends what's owed for it: not for ``AsyncWebTransport``, which sends soon anyway.
    var sendsAtEnds = true
    /// Also over a path so short that the next thing sent is as good, for tests.
    package var acknowledgesEveryEnd = false
    /// Why it's over.
    public private(set) var failure: WebTransportFailure?
    /// Why it will be, once this end has begun to close it: whatever the server answers.
    private(set) var closingReason: WebTransportFailure?
    /// Which of ``WebTransportOptions/protocols`` the server chose.
    public private(set) var selectedProtocol: String?

    /// Connects, and has the server open a session.
    ///
    /// - Parameters:
    ///   - url: An `https:` URL.
    ///   - deadline: By when it must be done.
    public static func connect(
        to url: String, _ options: WebTransportClientOptions = WebTransportClientOptions(), until deadline: Deadline = .none
    ) throws(WebTransportFailure) -> WebTransportClient {
        try connect(to: url, options, by: Client(context: options.context), until: deadline)
    }

    // (Not an initializer: Swift 6.4 has none of a noncopyable type throw once all is initialized.)
    static func connect(
        to url: String, _ options: WebTransportClientOptions, by client: Client, until deadline: Deadline, abort: HandshakeAbort? = nil
    ) throws(WebTransportFailure) -> WebTransportClient {
        defer { abort?.end() }
        var made = try WebTransportClient(client.openWebTransport(url, options, until: deadline, abort: abort))
        do throws(WebTransportFailure) {
            try made.waitUntilOpen(until: deadline.earlier(Client.setupDeadline(.limit(options.transfer.connection.connectTimeout, from: now()))))
        } catch {
            made.transport.socketKeeper = nil
            throw error
        }
        made.selectedProtocol = made.session.protocolIndex.map { options.session.protocols[$0] }
        // (What the server's settings and its answer took. Nothing is ever received into the connection's own buffer.)
        made.transport.received = ByteBuffer(capacity: 0)
        made.state.connection.releaseMemory()
        return made
    }

    private init(_ opened: consuming WebTransportOpened) {
        transport = opened.connection
        state = opened.state
        session = opened.session
        datagramSendBuffer = opened.datagramSendBuffer
        state.session.quic.prioritize(QUICStreamID(rawValue: session.id.rawValue))
    }

    private mutating func waitUntilOpen(until deadline: Deadline) throws(WebTransportFailure) {
        while session.state != .open {
            while failure == nil, session.state != .open, let event = state.session.quic.nextEvent() { if let event = take(event) { pending.append(event) } }
            if let failure { throw failure }
            guard session.state != .open else { return }
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            frameOutput()
            do throws(SocketFailure) { _ = try state.session.step(until: deadline) } catch { throw fail(error) }
        }
    }

    // MARK: - Datagrams

    /// The most bytes a datagram may have now: it follows what the path carries.
    public var maximumDatagramByteCount: Int { Swift.max(0, (state.session.quic.maximumDatagramPayload ?? 0) - session.datagramHeaderByteCount) }

    /// Queues a datagram, which arrives whole or not at all.
    ///
    /// It goes out with ``flush()`` or ``next(until:)``, or once ``WebTransportClientOptions/datagramSendBuffer`` is full.
    ///
    /// - Parameter dropsOldest: What to do if the network takes no more for now: drop those that have waited longest, as fits what's only of use while it's new, or
    ///   have this one wait outside.
    @discardableResult
    public mutating func sendDatagram(_ payload: RawSpan, dropsOldest: Bool = false) -> WebTransportDatagramResult {
        guard failure == nil, session.state == .open else { return .over }
        var bytes = InlineArray<8, UInt8>(repeating: 0)
        let header = session.writeDatagramHeader(into: &bytes), count = header + payload.byteCount
        if count > state.session.quic.datagramRoom {
            if count > state.session.quic.maximumDatagramPayload ?? 0 { return .tooLarge }
            // (If the server is gone, what it said before may still be there: whoever receives finds out after that.)
            state.session.sendReady()
            if !dropsOldest, count > state.session.quic.datagramRoom {
                awaitsDatagramRoom = true
                return .full
            }
        }
        switch state.session.quic.sendDatagram(bytes.span.bytes.extracting(first: header), payload, now: now()) {
        case .queued: return .queued
        case .tooLarge: return .tooLarge
        case .unavailable: return .over
        }
    }

    /// Sends a datagram of bytes in an array.
    @discardableResult
    public mutating func sendDatagram(_ payload: [UInt8], dropsOldest: Bool = false) -> WebTransportDatagramResult {
        sendDatagram(payload.span.bytes, dropsOldest: dropsOldest)
    }

    /// Reads the oldest datagram that came, where it lies. Those from before the session's end can still be read after it.
    ///
    /// - Returns: `false`, without calling `body`, if there's none.
    @discardableResult
    public mutating func readDatagram(_ body: (RawSpan) -> Void) -> Bool {
        if session.hasHeldDatagrams, session.readHeldDatagram(body) != nil { return true }
        while true {
            var isOurs = false, error: HTTP3Error?
            let hadOne: Void? = state.session.quic.readDatagram { bytes in
                do throws(HTTP3Error) {
                    if let payload = try session.receiveDatagram(bytes) {
                        isOurs = true
                        body(payload)
                    }
                } catch let failure { error = failure }
            }
            if let error { fail(error) }
            if hadOne == nil {
                hasToldOfDatagrams = false
                return false
            }
            if isOurs { return true }
        }
    }

    // MARK: - Streams

    /// Opens a stream.
    ///
    /// - Parameter bidirectional: Whether the server sends on it too.
    /// - Returns: `nil` if the server allows no more now: ``WebTransportClientEvent/streamsAvailable`` says when it does.
    /// - Throws: ``WebTransportFailure`` when the session is over.
    public mutating func openStream(bidirectional: Bool = true) throws(WebTransportFailure) -> WebTransportStreamID? {
        if let failure { throw failure }
        guard session.mayOpenStream(bidirectional: bidirectional), let stream = state.session.quic.openStream(bidirectional: bidirectional) else { return nil }
        let id = HTTP3StreamID(stream.rawValue)
        var opened: WebTransportStream?
        // (A new stream's buffer has room for ten bytes, in one piece.)
        _ = state.session.quic.write(upTo: WebTransportSession.maximumStreamHeaderByteCount, to: stream) { opened = session.openStream(id, to: &$0) }
        guard let opened else { preconditionFailure("a new stream without room") }
        state.session.quic.keepReliable(first: opened.headerByteCount, on: stream)
        streams.insert(opened)
        return id
    }

    /// Writes to a stream: copies as much as there's room for.
    ///
    /// - Parameter isLast: Whether the stream ends with these bytes. (If not all were taken, it doesn't yet.)
    /// - Returns: How many were taken: ``WebTransportClientEvent/writable(_:)`` says when there's room for more. 0 on a stream that can't be written any more.
    @discardableResult
    public mutating func write(_ bytes: RawSpan, to id: WebTransportStreamID, isLast: Bool = false) -> Int {
        guard let place = streams.place(of: id), streams[place].stream.isSending else { return 0 }
        // (Without limits of its own the session allows all.)
        let allowed = session.writableByteCount(bytes.byteCount)
        let count = state.session.quic.write(bytes.extracting(first: allowed), to: QUICStreamID(rawValue: id.rawValue))
        session.didWrite(count, on: &streams[place].stream)
        if count < bytes.byteCount {
            if count == allowed, allowed < bytes.byteCount { streams.awaitData(at: place) }
        } else if isLast { finish(at: place) }
        return count
    }

    /// Writes text to a stream: as many bytes of its UTF-8 as there's room for.
    @discardableResult
    public mutating func write(_ text: String, to id: WebTransportStreamID, isLast: Bool = false) -> Int { write(text.utf8Span.span.bytes, to: id, isLast: isLast) }

    /// Ends this end's half of a stream: the server sees the end after what was written.
    public mutating func finish(_ id: WebTransportStreamID) {
        if let place = streams.place(of: id), streams[place].stream.isSending { finish(at: place) }
    }

    private mutating func finish(at place: Int) {
        state.session.quic.finish(QUICStreamID(rawValue: streams[place].stream.id.rawValue))
        session.didFinishSending(&streams[place].stream)
        streams.removeIfOver(at: place)
    }

    /// Reads what came on a stream: `body` gets the next bytes where they are, and says how many it's done with. Call it until it returns 0: the bytes may be in two pieces,
    /// and a stream that has ended is over only when that was read.
    ///
    /// - Returns: What `body` did, or 0 without calling it if there's nothing.
    @discardableResult
    public mutating func read(from id: WebTransportStreamID, _ body: (RawSpan) -> Int) -> Int {
        guard let place = streams.place(of: id), streams[place].isReading else { return 0 }
        let stream = QUICStreamID(rawValue: id.rawValue)
        let count = state.session.quic.read(from: stream) { body($0) }
        if count > 0 {
            do throws(WebTransportError) { try session.didRead(count, on: &streams[place].stream) } catch {
                fail(error)
                return 0
            }
        }
        if streams[place].isFinished, state.session.quic.readableByteCount(of: stream) == 0 {
            session.didFinishReceiving(&streams[place].stream)
            streams.removeIfOver(at: place)
            // The caller may have all it wanted, and not come back: the server would send what it doesn't know has come again. (Also when a full batch
            // leaves it open whether more is there. What was taken is acknowledged once, however many streams end in it.)
            // Only for that: what the caller has written meanwhile goes with what it writes next, many streams' in one call.
            if sendsAtEnds, pending.isEmpty, state.session.quic.acknowledgeSoon(always: acknowledgesEveryEnd) { state.session.sendReady() }
        }
        return count
    }

    /// How many bytes can be read of a stream now.
    public func readableByteCount(of id: WebTransportStreamID) -> Int { state.session.quic.readableByteCount(of: QUICStreamID(rawValue: id.rawValue)) }

    /// Whether nothing more comes on a stream: all was read to its end, or it was reset or stopped, or it's none.
    public func isOver(_ id: WebTransportStreamID) -> Bool { streams.place(of: id).map { !streams[$0].isReading } ?? true }

    /// Gives up sending on a stream, telling the server's application why: what it hasn't got yet it may never get.
    public mutating func reset(_ id: WebTransportStreamID, code: UInt32 = 0) {
        guard let place = streams.place(of: id), streams[place].stream.isSending else { return }
        didStopSending(at: place, finalSize: state.session.quic.reset(QUICStreamID(rawValue: id.rawValue), code: HTTP3ErrorCode(webTransport: code).rawValue))
    }

    /// This end's half was reset. What was never sent of it doesn't count for the session's limit any more: there's room for others.
    private mutating func didStopSending(at place: Int, finalSize: UInt64?) {
        session.didResetSending(&streams[place].stream, finalSize: finalSize)
        streams.removeIfOver(at: place)
        streams.forEachAwaitingData { pending.append(.writable($0)) }
    }

    /// Asks the server to stop sending on a stream, telling its application why, and drops what came.
    public mutating func stop(_ id: WebTransportStreamID, code: UInt32 = 0) {
        guard let place = streams.place(of: id), streams[place].isReading else { return }
        if let size = state.session.quic.stopReceiving(QUICStreamID(rawValue: id.rawValue), code: HTTP3ErrorCode(webTransport: code).rawValue) {
            didDiscard(at: place, finalSize: size)
        } else { streams[place].isStopped = true }
    }

    /// The server sends no more on a stream this end stopped: what it had sent counts for the session's limit.
    private mutating func didDiscard(at place: Int, finalSize: UInt64) {
        do throws(WebTransportError) { try session.didReceiveReset(&streams[place].stream, finalSize: finalSize) } catch { return fail(error) }
        streams.removeIfOver(at: place)
    }

    // MARK: - Going on

    /// Sends what's written, as far as the network allows now. (That the server is gone is told by ``next(until:)``, after what it said before.)
    public mutating func flush() throws(WebTransportFailure) {
        if let failure { throw failure }
        frameOutput()
        state.session.sendReady()
    }

    /// Sends what's written, and waits for the next thing to happen.
    ///
    /// - Throws: ``WebTransportFailure/timedOut`` when the time is over: the session goes on. Any other when that's over: ``WebTransportFailure/closed(code:message:)`` if the
    ///   server closed it. What came of streams before can still be read.
    public mutating func next(until deadline: Deadline = .none) throws(WebTransportFailure) -> WebTransportClientEvent {
        while true {
            if let event = nextEvent() { return event }
            if let failure { throw failure }
            frameOutput()
            do throws(SocketFailure) { _ = try state.session.step(until: deadline) } catch { throw fail(error) }
            rest()
            let time = now()
            passTime(to: time)
            if !deadline.isNone, time >= deadline.time {
                if let event = nextEvent() { return event }
                throw failure ?? .timedOut
            }
        }
    }

    /// Tells HTTP/3, now and then, that time passes: what a server says too often is forgiven for it.
    private mutating func passTime(to time: UInt64) {
        guard time &- lastPass > 5_000_000_000 else { return }
        lastPass = time
        state.connection.passTime(to: ContinuousClock.now)
    }

    // For whoever waits otherwise (``AsyncWebTransport``): none of these wait.

    /// Takes the datagrams that have come, a batch at most, and does what the time asks for.
    ///
    /// - Returns: Whether there may be more.
    mutating func receiveNow() -> Bool {
        do throws(SocketFailure) { try state.session.receiveReady(isReadable: true, keepsAlive: true) } catch {
            _ = fail(error)
            return false
        }
        rest()
        passTime(to: now())
        return !state.session.isDrained
    }

    /// When to look again though nothing came.
    var wakeTime: UInt64 { state.session.nextTime(keepsAlive: true) }
    /// Frees what datagrams passed through, and what HTTP/3 made of them, until the next one.
    func releaseMemory() { transport.releaseMemory() }

    /// QUIC gives its own back once nothing has come for a while: then HTTP/3 does so too.
    @inline(__always)
    private mutating func rest() {
        guard state.session.isAtRest != isResting else { return }
        isResting.toggle()
        if isResting { releaseMemory() }
    }

    /// Whether its TLS session is an earlier connection's.
    public var isResumed: Bool { transport.isResumed }
    /// Whether its socket is a new one, was handed on by an earlier connection, or is shared.
    public var socketUse: DatagramSocketUse { transport.socketUse }

    /// The room there is in the connection's own buffer, which nothing uses: for tests.
    package var receivedCapacity: Int { transport.received.capacity }
    /// For tests: a turn of a connection that has been silent for as long as it takes to rest.
    ///
    /// - Returns: Whether it needs no other for its memory's sake.
    package mutating func restsAfterTurn() -> Bool {
        state.session.restingTime = 0
        _ = receiveNow()
        state.session.sendReady()
        return state.session.isAtRest
    }

    /// Whether the socket had no room for all.
    var isBlocked: Bool { state.session.isBlocked }
    /// Whether a read tells something new: bytes, or that there won't be more. (An end that has come is only seen by the read that finds nothing before it.)
    func isWorthReading(_ id: WebTransportStreamID) -> Bool {
        guard failure == nil, let place = streams.place(of: id), streams[place].isReading else { return true }
        return streams[place].isFinished || state.session.quic.readableByteCount(of: QUICStreamID(rawValue: id.rawValue)) > 0
    }

    /// Whether a stream can be written, now or once there's room.
    ///
    /// ``write(_:to:isLast:)`` gives 0 for a stream that isn't, and for one without room for now, which ``WebTransportClientEvent/writable(_:)`` tells the end of.
    public func isSending(_ id: WebTransportStreamID) -> Bool { failure == nil && streams.place(of: id).map { streams[$0].stream.isSending } ?? false }

    /// Whether the server should be told of something soon, as that there's room again for what it sends.
    var hasLimitsToSend: Bool { state.session.quic.hasLimitsToSend }

    /// Whether a call has caused an event of its own, which nothing that comes would have anybody look for.
    var hasNews: Bool { !pending.isEmpty }
    /// Whether the server asked for the session to end.
    var isDraining: Bool { session.isDraining }

    /// A stream of the server's waits for somebody to take it, until ``didTake(_:)``: meanwhile it counts as open, so that the server can't have ever more wait.
    mutating func willKeep(_ id: WebTransportStreamID) { state.session.quic.holdPlace(of: QUICStreamID(rawValue: id.rawValue)) }
    mutating func didTake(_ id: WebTransportStreamID) { state.session.quic.releasePlace(of: QUICStreamID(rawValue: id.rawValue)) }

    /// What has happened, without a look at the socket.
    mutating func nextEvent() -> WebTransportClientEvent? {
        if hasHeld {
            if let stream = session.nextHeldStream() { return .streamOpened(insert(stream)) }
            hasHeld = false
            held = []
            let events = heldEvents
            heldEvents = []
            for event in events { if let event = take(event) { pending.append(event) } }
            if session.hasHeldDatagrams, !hasToldOfDatagrams {
                hasToldOfDatagrams = true
                return .datagrams
            }
        }
        if !pending.isEmpty { return pending.removeFirst() }
        while failure == nil, let event = state.session.quic.nextEvent() {
            if let event = take(event) { return event }
            if !pending.isEmpty || hasHeld { return nextEvent() }
        }
        if awaitsDatagramRoom, state.session.quic.datagramRoom >= datagramSendBuffer / 2 {
            awaitsDatagramRoom = false
            return .datagramsWritable
        }
        guard state.session.quic.hasDatagrams, !hasToldOfDatagrams, session.state != .connecting else { return nil }
        hasToldOfDatagrams = true
        return .datagrams
    }

    private mutating func take(_ event: QUICEvent) -> WebTransportClientEvent? {
        if !held.isEmpty, let stream = event.stream, held.contains(HTTP3StreamID(stream.rawValue)) {
            // (That there are bytes to read is no news of a stream that's opened then.)
            if case .streamReadable = event {} else { heldEvents.append(event) }
            return nil
        }
        switch event {
        case let .streamReadable(stream):
            let id = HTTP3StreamID(stream.rawValue)
            if streams.place(of: id) != nil { return .readable(id) }
            return readOther(stream, isFinished: false)
        case let .streamFinished(stream):
            let id = HTTP3StreamID(stream.rawValue)
            if let place = streams.place(of: id) {
                streams[place].isFinished = true
                return .readable(id)
            }
            return readOther(stream, isFinished: true)
        case let .streamReset(stream, code, finalSize):
            let id = HTTP3StreamID(stream.rawValue), code = HTTP3ErrorCode(rawValue: code)
            guard let place = streams.place(of: id) else { return resetOther(stream, code) }
            guard streams[place].isReading else { return nil }
            do throws(WebTransportError) { try session.didReceiveReset(&streams[place].stream, finalSize: finalSize) } catch {
                fail(error)
                return nil
            }
            streams.removeIfOver(at: place)
            return .reset(id, code: code.webTransportCode)
        case let .streamStopped(stream, code, finalSize):
            let id = HTTP3StreamID(stream.rawValue), code = HTTP3ErrorCode(rawValue: code)
            guard let place = streams.place(of: id) else {
                if id == session.id {
                    // (It may have said why just before.)
                    let event = readOther(stream, isFinished: false)
                    if failure == nil { end(.cut) }
                    return event
                }
                do throws(HTTP3Error) { try state.connection.didStopSending(id, code: code) } catch { fail(error) }
                return nil
            }
            let wasSending = streams[place].stream.isSending
            didStopSending(at: place, finalSize: finalSize)
            return wasSending ? .stopped(id, code: code.webTransportCode) : nil
        case let .streamWritable(stream):
            let id = HTTP3StreamID(stream.rawValue)
            if streams.place(of: id) != nil { return .writable(id) }
            state.connection.didBecomeWritable(id)
            return nil
        case let .streamDiscarded(stream, finalSize):
            if let place = streams.place(of: HTTP3StreamID(stream.rawValue)) { didDiscard(at: place, finalSize: finalSize) }
            return nil
        case .streamsAvailable: return .streamsAvailable
        case .closed:
            end(state.session.quic.error.map { .transfer($0.transferError()) } ?? .cut)
            return nil
        case .certificateDecision, .established, .confirmed: return nil
        }
    }

    // MARK: - HTTP/3's streams

    /// Reads what came on the session's stream, HTTP/3's own, or one the server just opened.
    private mutating func readOther(_ stream: QUICStreamID, isFinished: Bool) -> WebTransportClientEvent? {
        // (What's read while `session` is lent: exclusivity sees all of `self` in it.)
        let state = state
        while failure == nil {
            var news = News()
            let result = Self.readEvent(&state.connection, state.session.quic, stream, isFinished: isFinished, &session, &news)
            if result.consumed > 0 { state.session.quic.consume(result.consumed, from: stream) }
            pending += news.events
            if news.isEstablished { hasHeld = true }
            if news.isDataAllowed { streams.forEachAwaitingData { pending.append(.writable($0)) } }
            if let failure = news.failure { end(failure) }
            switch result.step {
            case .more: break
            case let .needsMore(isEnd): if !state.session.quic.hasMore(of: stream, afterConsuming: result.consumed, isEnd: isEnd) { return nil }
            case let .stop(code): state.session.quic.stopReceiving(stream, code: code.rawValue)
            case let .failed(error): fail(error)
            case let .violation(error): fail(error)
            case let .opened(opened):
                // The rest of the stream is the session's, and read by whoever uses it.
                guard let accepted = accept(opened, stream, isFinished: isFinished) else { return nil }
                return .streamOpened(accepted)
            }
        }
        return nil
    }

    /// What an event on the session's stream says. (Several capsules may come in one piece of data.)
    private struct News {
        var events: [WebTransportClientEvent] = []
        var isEstablished = false, isDataAllowed = false
        var failure: WebTransportFailure?

        /// - Returns: Whether there may be more in the same data.
        mutating func take(_ event: WebTransportEvent) -> Bool {
            switch event {
            case .established: isEstablished = true
            case let .refused(status): failure = .refused(status)
            case .streamsAllowed: events.append(.streamsAvailable)
            case .dataAllowed: isDataAllowed = true
            case .draining: events.append(.draining)
            case let .closed(code, message):
                failure = .closed(code: code, message: String(copying: message))
                return false
            case .needsMore: return false
            }
            return true
        }
    }

    private enum Step {
        case more
        case needsMore(isEnd: Bool)
        case stop(HTTP3ErrorCode)
        case failed(HTTP3Error)
        case violation(WebTransportError)
        case opened(HTTP3WebTransportStream)
    }

    private static func readEvent(
        _ http3: inout HTTP3ClientConnection, _ quic: borrowing QUICClientConnection, _ stream: QUICStreamID, isFinished: Bool, _ session: inout WebTransportSession,
        _ news: inout News
    ) -> (consumed: Int, step: Step) {
        let isEnd = quic.isLastPiece(of: stream, isFinished: isFinished)
        var consumed = 0
        let event: HTTP3ClientEvent
        do { event = try http3.next(in: quic.readableBytes(of: stream), isFinished: isEnd, on: HTTP3StreamID(stream.rawValue), consumed: &consumed) } catch {
            return (consumed, .failed(error))
        }
        do throws(WebTransportError) {
            switch event {
            case let .field(id, field) where id == session.id: session.receive(field)
            case let .headEnd(id, head) where id == session.id: _ = try news.take(session.receive(head))
            case let .data(id, data) where id == session.id:
                var offset = 0, count = 0
                while try news.take(session.receive(data.extracting(droppingFirst: offset), consumed: &count)) { offset += count }
            case let .end(id) where id == session.id: _ = try news.take(session.receiveEnd())
            case let .reset(id, _) where id == session.id:
                session.receiveReset()
                news.failure = .cut
            case let .stopReceiving(_, code): return (consumed, .stop(code))
            case let .webTransportStream(opened): return (consumed, .opened(opened))
            case .needsMore: return (consumed, .needsMore(isEnd: isEnd))
            default: break
            }
        } catch { return (consumed, .violation(error)) }
        return (consumed, .more)
    }

    /// - Returns: The stream if it's the session's, and the session is there.
    private mutating func accept(_ opened: HTTP3WebTransportStream, _ stream: QUICStreamID, isFinished: Bool) -> WebTransportStreamID? {
        let acceptance: WebTransportAcceptance
        do throws(WebTransportError) { acceptance = try session.accept(opened) } catch {
            fail(error)
            return nil
        }
        switch acceptance {
        case let .accepted(accepted):
            let id = insert(accepted, isFinished: isFinished)
            if let code = opened.stopCode {
                if let place = streams.place(of: id) { session.didResetSending(&streams[place].stream, finalSize: nil) }
                pending.append(.stopped(id, code: code.webTransportCode))
            }
            return id
        case .held:
            held.append(opened.id)
            if isFinished { heldEvents.append(.streamFinished(stream)) }
            if let code = opened.stopCode { heldEvents.append(.streamStopped(stream, code: code.rawValue, finalSize: 0)) }
            return nil
        case let .refused(code):
            state.session.quic.stopReceiving(stream, code: code.rawValue)
            if stream.isBidirectional { state.session.quic.reset(stream, code: code.rawValue) }
            return nil
        }
    }

    private mutating func insert(_ stream: WebTransportStream, isFinished: Bool = false) -> WebTransportStreamID {
        streams.insert(stream, isFinished: isFinished)
        return stream.id
    }

    private mutating func resetOther(_ stream: QUICStreamID, _ code: HTTP3ErrorCode) -> WebTransportClientEvent? {
        let id = HTTP3StreamID(stream.rawValue), reset: HTTP3StreamReset?
        do throws(HTTP3Error) { reset = try state.connection.didReset(id, code: code) } catch {
            fail(error)
            return nil
        }
        if id == session.id {
            session.receiveReset()
            end(.cut)
        } else if let reset, stream.isBidirectional { state.session.quic.reset(stream, code: reset.code.rawValue) }
        return nil
    }

    // MARK: - Output

    /// Gives QUIC what HTTP/3 and the session have to say.
    private mutating func frameOutput() {
        // (One reference for all of it, as in `readOther`: `self` is being changed while the session writes into what it refers to.)
        let state = state
        while true {
            if session.needsOutput { session.frameOutput(on: &state.connection) }
            guard state.connection.hasOutput else { return }
            while let (stream, written, isEnd) = state.connection.giveSegment(session.output, to: &state.session.quic) {
                session.didSend(state.connection.didSend(written, on: stream))
                if isEnd { state.session.quic.finish(QUICStreamID(rawValue: stream.rawValue)) }
            }
        }
    }

    // MARK: - The end

    /// Tells the server that this end would like to finish: nothing else changes.
    public mutating func drain() { session.drain() }

    /// Ends the session, telling the server's application why. What's on its way on streams is lost: wait for the server's answers first, if they matter.
    ///
    /// - Parameters:
    ///   - message: At most 1,024 bytes of UTF-8; the rest is cut off.
    ///   - deadline: By when the server must have got it. In five seconds, unless it's given.
    public mutating func close(code: UInt32 = 0, message: String = "", until deadline: Deadline? = nil) {
        guard beginClosing(code: code, message: message) else { return }
        let limit = Deadline.closing(deadline)
        while !isCloseDelivered, now() < limit.time {
            do throws(SocketFailure) { _ = try state.session.step(until: limit) } catch { break }
            while state.session.quic.nextEvent() != nil {}
            // (A server that says nothing for so long may be gone.)
            if !isCloseDelivered, now() >= limit.time { transport.socketKeeper = nil }
        }
        end(.closed(code: code, message: message))
    }

    /// Says that the session is over, with the next packets.
    ///
    /// - Returns: `false` if it was already.
    mutating func beginClosing(code: UInt32, message: String) -> Bool {
        guard failure == nil, session.state == .open else { return false }
        session.close(code: code, message: message.utf8Span)
        closingReason = .closed(code: code, message: message)
        state.session.isLeaving = true
        frameOutput()
        return true
    }

    /// Whether the server has got that, or never will.
    var isCloseDelivered: Bool { failure != nil || state.session.quic.error != nil || state.session.quic.isDelivered(QUICStreamID(rawValue: session.id.rawValue)) }

    /// The connection is this session's alone, and ends with it.
    mutating func end(_ reason: WebTransportFailure) {
        guard failure == nil else { return }
        failure = closingReason ?? reason
        state.session.finish()
    }

    /// The server broke HTTP/3's rules, or QUIC's datagrams'.
    private mutating func fail(_ error: HTTP3Error) { violate(error.code) }

    private mutating func fail(_ error: WebTransportError) { violate(error.code) }

    private mutating func violate(_ code: HTTP3ErrorCode) {
        guard failure == nil else { return }
        state.session.quic.close(code: code.rawValue, now: now())
        end(.violation(code))
    }

    private mutating func fail(_ error: SocketFailure) -> WebTransportFailure {
        transport.socketKeeper = nil
        let reason = state.session.quic.error.map { WebTransportFailure.transfer($0.transferError()) } ?? WebTransportFailure(error)
        end(reason)
        return failure ?? reason
    }
}
