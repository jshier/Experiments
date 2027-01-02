public import Bytes
public import BytesSockets
internal import Darwin
public import HTTPBytes
internal import Synchronization
public import WebSocket
public import WebSocketDeflate

/// What a ``WebSocketLoop`` tells of its WebSockets. Everything is called on the loop's thread, and nothing else happens until it returns.
public protocol WebSocketHandler: ~Copyable {
    /// A client asks a server for a WebSocket. (Browsers send `Origin`, which a server they can reach has to look at: RFC 6455 §10.2.)
    mutating func answer(_ request: borrowing WebSocketUpgradeRequest) -> WebSocketAnswer
    /// A server's WebSocket is open.
    ///
    /// - Parameter request: What ``answer(_:)-(WebSocketUpgradeRequest)`` accepted: who the client is, and what it wants.
    mutating func didOpen(_ id: WebSocketID, _ request: borrowing WebSocketUpgradeRequest, _ sockets: inout WebSocketSet)
    /// A message came, whole. Its bytes are gone when this returns; sending them back, or on, from here copies nothing it needn't.
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet)
    /// A pong came.
    mutating func didReceivePong(_ payload: RawSpan, from id: WebSocketID, _ sockets: inout WebSocketSet)
    /// What waited for a peer to take it is sent: ``WebSocketSet/queuedByteCount(for:)`` is 0 again after a time when it wasn't.
    mutating func didDrain(_ id: WebSocketID, _ sockets: inout WebSocketSet)
    /// A WebSocket that was open is over: once for each.
    mutating func didClose(_ id: WebSocketID, _ end: WebSocketEnd, _ sockets: inout WebSocketSet)
}

public extension WebSocketHandler where Self: ~Copyable {
    mutating func answer(_: borrowing WebSocketUpgradeRequest) -> WebSocketAnswer { .accept() }
    mutating func didOpen(_: WebSocketID, _: borrowing WebSocketUpgradeRequest, _: inout WebSocketSet) {}
    mutating func didReceivePong(_: RawSpan, from _: WebSocketID, _: inout WebSocketSet) {}
    mutating func didDrain(_: WebSocketID, _: inout WebSocketSet) {}
    mutating func didClose(_: WebSocketID, _: WebSocketEnd, _: inout WebSocketSet) {}
}

/// What a server says to a client that asks for a WebSocket.
public enum WebSocketAnswer: Sendable {
    /// Yes, with one of the subprotocols it offered (``WebSocketUpgradeRequest/subprotocol(from:)``), and fields such as `Set-Cookie`.
    case accept(subprotocol: String? = nil, fields: HTTPFieldStore = HTTPFieldStore())
    /// No, and the connection closes: 403 for an origin or a user that may not, 404 for a target there isn't, 503 for too many clients. (A status of 300 or above.)
    case refuse(HTTPStatus = .badRequest)
}

/// Which WebSocket of a loop's, for as long as it's open: no other ever has the same.
public struct WebSocketID: Hashable, Sendable {
    let slot: UInt32, generation: UInt32
}

/// How a WebSocket ended.
public enum WebSocketEnd: Sendable, Hashable {
    /// Both sides closed; the peer gave this reason, if any.
    case closed(WebSocketCloseCode?)
    /// The peer broke the protocol.
    case violation(WebSocketError)
    /// The connection ended without a Close.
    case cut
    /// The peer didn't take what was sent it (``WebSocketLoopOptions/maximumQueuedByteCount``, ``WebSocketLoopOptions/budget``), or took too long over a message of its own
    /// (``WebSocketLoopOptions/messageTimeout``).
    case tooSlow
    /// A message of the peer's wasn't whole, and held more memory than any other when there was too much of it in use (``WebSocketLoopOptions/budget``).
    case overBudget
    /// The peer said nothing for longer than ``WebSocketLoopOptions/idleTimeout``, not even to a ping.
    case silent
}

public struct WebSocketLoopOptions: Sendable {
    /// What's accepted of every peer.
    public var socket = WebSocketOptions()
    /// Whether clients that offer it get their messages compressed, and may compress theirs: ``PerMessageDeflate/withoutHistory`` for many of them.
    public var compression: PerMessageDeflate?
    /// The most that may wait for a peer to take it. One that's slower than that is cut off.
    public var maximumQueuedByteCount = 64 << 20
    /// From this much waiting on, a peer isn't listened to until it has taken it: whoever asks for more than they read waits for themselves.
    public var pausingByteCount = 1 << 20
    /// How long a client may take over its handshake; `nil` for as long as it likes.
    public var handshakeTimeout: Duration? = .seconds(10)
    /// After half of this without a word from a peer it's sent a ping, and after all of it it's cut off: `nil` for never. One that still takes what it's
    /// sent is there: but its system tells of that half a megabyte at a time or more, so for slow peers give it a minute, not seconds.
    public var idleTimeout: Duration?
    /// How much memory all peers' messages may take together, here and in the other loops that are given the same.
    public var budget = WebSocketBudget.shared
    /// How long a peer may take from the first byte of a message to the last; `nil` for as long as it likes. (Time in which it isn't listened to is its
    /// own: see ``pausingByteCount``.)
    public var messageTimeout: Duration? = .seconds(600)
    /// The buffer all peers' bytes are received in.
    public var receiveByteCount = 256 << 10

    public init() {}
}

// MARK: - The set

/// One of a loop's WebSockets.
struct WebSocketPeer: ~Copyable {
    enum Phase {
        /// Nobody's.
        case free
        /// A client's handshake is awaited.
        case greeting
        case open
        /// Its end has been told, and all is sent: what still comes is dropped, until the peer has ended too. (Closing with bytes unread would have the system take
        /// back what the peer hasn't read yet, the Close among it.)
        case leaving
    }

    var phase = Phase.free
    var generation: UInt32 = 0
    var descriptor: Int32 = -1
    /// A client's, which closes the descriptor. `nil` for a server's peer.
    var transport: Connection?
    /// Whether bytes go through that: TLS, or a proxy's tunnel.
    var isThroughTransport = false
    var socket: WebSocketConnection
    /// (In memory of its own: few have one, and it's half a kilobyte.)
    var deflate: UniqueBox<WebSocketDeflate>?
    /// Bytes of a frame that isn't all here.
    var received = ByteBuffer(capacity: 0)
    /// A message in several frames, as far as it has come.
    var message = ByteBuffer(capacity: 0)
    /// What the system didn't take of payloads sent from where they were.
    var held = ByteBuffer(capacity: 0)
    /// Whether it's in ``WebSocketSet/waiting``.
    var isListed = false
    /// Whether something queued waits for the peer to take it, and whether so much that it isn't listened to.
    var awaitsWriting = false, isPaused = false
    /// What the queue was told to watch.
    var watchesReading = false, watchesWriting = false
    /// The end that's to be told once what's queued is sent.
    var end: WebSocketEnd?
    /// When it was last heard, or took something it hadn't had room for, or was made.
    var heard: UInt64 = 0
    var isPinged = false
    /// (In memory of its own: the loop's own pings, for ``WebSocketLoopOptions/idleTimeout``, have none.)
    var pings: UniqueBox<PingClock>?
    /// When either end closed, or it last took something since.
    var closed: UInt64?
    /// Since when a message has been coming that isn't whole; 0 while none has.
    var partialSince: UInt64 = 0
    /// What the budget was told that it holds.
    var countedByteCount = 0

    var queuedByteCount: Int { socket.outputByteCount }

    var roundTrip: Duration? {
        switch pings {
        case let .some(box): box.value.roundTrip
        case .none: nil
        }
    }

    mutating func didPing(_ payload: RawSpan, at time: UInt64) {
        if pings == nil { pings = UniqueBox(PingClock()) }
        pings!.value.didSend(payload, at: time)
    }
}

/// The WebSockets of a loop: whom a handler can send to.
public struct WebSocketSet: ~Copyable {
    /// Payloads from this size on are sent from where they are.
    static let inPlaceByteCount = 16 << 10

    var peers = WebSocketPeers()
    var free: [UInt32] = []
    /// Those with something to send.
    var waiting: [UInt32] = []
    /// How many are open.
    public internal(set) var count = 0
    let options: WebSocketLoopOptions
    /// What the budget was told that all peers hold.
    var heldByteCount = 0
    /// Where messages are compressed.
    private var compressed = ByteBuffer(capacity: 0)
    /// What compresses and opens messages, for all peers that agreed to begin each message anew (``PerMessageDeflate/withoutHistory``): a pair of them is 64 KB.
    var coders = WebSocketDeflateCoders()
    /// Messages of a broadcast, compressed, one after another: not where each is made, which is any peer's in the middle of it.
    private var shared = ByteBuffer(capacity: 0)
    /// How each of them was made, and where in ``shared`` it is; `nil` for one that didn't get smaller, and goes as it is. Few: a server's peers differ in their windows only.
    private var sharedForms: [(sending: WebSocketDeflate.Sending, range: Range<Int>?)] = []
    /// The most memory that's kept for the next message.
    static let largestSpare = 4 << 20
    /// How much later than it is it's taken to be, in nanoseconds, for tests.
    var clockOffset: Int64 = 0
    /// Now, as the loop has it.
    var clock: UInt64 { UInt64(clamping: Int64(clamping: now()) &+ clockOffset) }

    init(_ options: WebSocketLoopOptions) {
        var options = options
        options.socket.keepsFramesWhole = true
        // (Only of peers it's agreed with: ``WebSocketLoop`` says so for them.)
        options.socket.allowsCompressedMessages = false
        self.options = options
    }

    /// Whether it's still open.
    public func isOpen(_ id: WebSocketID) -> Bool { index(of: id) != nil }

    /// Queues a message, which goes out when the handler returns, with others for the same peer.
    ///
    /// - Returns: Whether the WebSocket is still open.
    @discardableResult
    public mutating func send(_ payload: RawSpan, as kind: WebSocketMessageKind, to id: WebSocketID) -> Bool {
        guard let index = index(of: id) else { return false }
        let place = peers.at(index)
        if place.peer.deflate != nil { return sendCompressed(payload, kind, index) }
        if payload.byteCount >= Self.inPlaceByteCount, sendInPlace(payload, kind, index) { return true }
        do throws(WebSocketSendError) { try place.peer.socket.send(payload, as: kind) } catch { return false }
        if !place.peer.isListed { list(index) }
        return true
    }

    /// Opens a part of a compressed message.
    ///
    /// - Returns: Whether that was the last.
    mutating func open(_ part: WebSocketMessagePart, _ index: Int, into message: inout ByteBuffer) throws(WebSocketError) -> Bool {
        try peers[index].open(part, into: &message, lending: &coders)
    }

    private mutating func sendCompressed(_ payload: RawSpan, _ kind: WebSocketMessageKind, _ index: Int) -> Bool {
        do throws(WebSocketSendError) { try peers[index].send(payload, as: kind, scratch: &compressed, lending: &coders) } catch { return false }
        if compressed.capacity > Self.largestSpare { compressed = ByteBuffer(capacity: 0) }
        list(index)
        return true
    }

    /// Queues a message of text.
    @discardableResult
    public mutating func send(_ text: String, to id: WebSocketID) -> Bool { send(text.utf8Span.span.bytes, as: .text, to: id) }

    /// Queues a message for all. It's compressed once for those that agreed on the same, without history (``PerMessageDeflate/withoutHistory``).
    public mutating func sendToAll(_ payload: RawSpan, as kind: WebSocketMessageKind) {
        for index in 0..<peers.count where peers[index].phase == .open {
            if let sending = peers[index].commonSending(of: payload.byteCount) { sendShared(payload, kind, index, sending) } else { send(payload, as: kind, to: id(index)) }
        }
        shared.removeAll()
        sharedForms.removeAll(keepingCapacity: true)
        if shared.capacity > Self.largestSpare { shared = ByteBuffer(capacity: 0) }
        if compressed.capacity > Self.largestSpare { compressed = ByteBuffer(capacity: 0) }
    }

    /// Queues a broadcast's message for one of those that all get the same bytes: what the first of them was given, if there was one.
    private mutating func sendShared(_ payload: RawSpan, _ kind: WebSocketMessageKind, _ index: Int, _ sending: WebSocketDeflate.Sending) {
        guard peers[index].end == nil else { return }
        // (One that takes no more messages is passed by. As the first it leaves nothing for the others.)
        do throws(WebSocketSendError) {
            if let form = sharedForms.first(where: { $0.sending == sending }) {
                if let range = form.range { try peers[index].socket.send(shared.unread.extracting(range), as: kind, isCompressed: true) } else { try peers[index].socket.send(payload, as: kind) }
            } else if try peers[index].send(payload, as: kind, scratch: &compressed, lending: &coders) {
                let start = shared.unreadByteCount, byteCount = compressed.unreadByteCount
                if byteCount > shared.availableCapacity { shared.reserveCapacity(start + byteCount) }
                shared.append(copying: compressed.unread)
                sharedForms.append((sending, start..<start + byteCount))
            } else { sharedForms.append((sending, nil)) }
        } catch { return }
        list(index)
    }

    /// Queues a message of text for all.
    public mutating func sendToAll(_ text: String) { sendToAll(text.utf8Span.span.bytes, as: .text) }

    /// Queues a ping of at most 125 bytes.
    @discardableResult
    public mutating func sendPing(_ payload: RawSpan = RawSpan(), to id: WebSocketID) -> Bool {
        guard let index = index(of: id) else { return false }
        do throws(WebSocketSendError) { try peers[index].socket.sendPing(payload) } catch { return false }
        let time = clock
        peers[index].didPing(payload, at: time)
        list(index)
        return true
    }

    /// How long a peer took to answer the last ``sendPing(_:to:)``; `nil` until it has. One that's gone never does.
    public func roundTrip(for id: WebSocketID) -> Duration? {
        index(of: id).flatMap { peers[$0].roundTrip }
    }

    /// Begins to close a WebSocket. Its messages still come until the peer has closed too.
    public mutating func close(_ id: WebSocketID, _ code: WebSocketCloseCode = .normal, reason: String = "") {
        guard let index = index(of: id) else { return }
        peers[index].socket.close(code, reason: reason.utf8Span.span.bytes)
        if peers[index].closed == nil { peers[index].closed = clock }
        list(index)
    }

    /// How much waits for a peer to take it: for whoever sends faster than a peer may read.
    public func queuedByteCount(for id: WebSocketID) -> Int { index(of: id).map { peers[$0].queuedByteCount } ?? 0 }

    private func index(of id: WebSocketID) -> Int? {
        let index = Int(id.slot)
        guard index < peers.count else { return nil }
        let place = peers.at(index)
        return place.peer.generation == id.generation && place.peer.phase == .open && place.peer.end == nil ? index : nil
    }

    mutating func list(_ index: Int) {
        guard !peers[index].isListed else { return }
        peers[index].isListed = true
        waiting.append(UInt32(index))
    }

    /// Sends a server's message with its payload where it is, at once; what the system doesn't take is kept.
    ///
    /// - Returns: `false` if it must be queued after all.
    private mutating func sendInPlace(_ payload: RawSpan, _ kind: WebSocketMessageKind, _ index: Int) -> Bool {
        guard peers[index].socket.role == .server, !peers[index].awaitsWriting else { return false }
        if peers[index].socket.hasOutput { guard peers[index].push() == .sent else { return false } }
        guard (try? peers[index].socket.sendInPlace(byteCount: payload.byteCount, as: kind)) == true else { return false }
        let count = peers[index].sendOnce(payload), taken = count > 0 ? peers[index].socket.didSend(count) : 0
        if taken < payload.byteCount {
            peers[index].hold(payload.extracting(droppingFirst: taken))
            account(for: index)
        }
        if peers[index].socket.hasOutput { list(index) }
        return true
    }

    /// A place for another.
    mutating func add(_ descriptor: Int32, _ transport: Connection?, _ socket: consuming WebSocketConnection, _ phase: WebSocketPeer.Phase, at time: UInt64) -> Int {
        let index: Int
        if let last = free.popLast() { index = Int(last) } else {
            index = peers.count
            // (Never one that's in use: a wrong identifier would be another's.)
            peers.append(WebSocketPeer(socket: WebSocketConnection(role: .server)))
        }
        peers[index].socket = socket
        peers[index].deflate = nil
        peers[index].descriptor = descriptor
        peers[index].transport = transport
        peers[index].isThroughTransport = transport.map { !$0.isPlain } ?? false
        peers[index].phase = phase
        peers[index].generation &+= 1
        peers[index].heard = time
        peers[index].isPinged = false
        peers[index].pings = nil
        peers[index].closed = nil
        peers[index].awaitsWriting = false
        peers[index].isPaused = false
        peers[index].watchesReading = false
        peers[index].watchesWriting = false
        peers[index].end = nil
        return index
    }

    func id(_ index: Int) -> WebSocketID { WebSocketID(slot: UInt32(index), generation: peers[index].generation) }

    /// Ends a connection, and frees its place and its memory.
    mutating func remove(_ index: Int) {
        // (A transport closes its own.)
        if peers[index].transport == nil { Darwin.close(peers[index].descriptor) }
        peers[index].transport = nil
        peers[index].descriptor = -1
        peers[index].phase = .free
        // (With what it hadn't sent, which `releaseMemory()` would leave.)
        peers[index].socket = WebSocketConnection(role: .server)
        if var box = peers[index].deflate.take() { coders.give(&box.value) }
        peers[index].received = ByteBuffer(capacity: 0)
        peers[index].message = ByteBuffer(capacity: 0)
        peers[index].held = ByteBuffer(capacity: 0)
        peers[index].partialSince = 0
        account(for: index)
        free.append(UInt32(index))
    }
}

extension WebSocketPeer {
    enum Pushed {
        case sent, blocked, broken
    }

    /// Gives the system what's queued.
    mutating func push() -> Pushed {
        if isThroughTransport, let transport { return push(transport) }
        while socket.hasOutput {
            let count = sendOnce(held.unread)
            guard count >= 0 else {
                if errno == EINTR { continue }
                return errno == EAGAIN || errno == ENOBUFS ? .blocked : .broken
            }
            held.consume(socket.didSend(count))
        }
        if held.isEmpty, held.capacity > 0 { held = ByteBuffer(capacity: 0) }
        return .sent
    }

    private mutating func push(_ transport: Connection) -> Pushed {
        while socket.hasOutput || transport.hasUnsent {
            guard let count = try? transport.send(from: socket) else { return .broken }
            if count > 0 { socket.didSend(count) }
            if count < 0 {
                if errno == EINTR { continue }
                return errno == EAGAIN ? .blocked : .broken
            }
            if transport.hasUnsent { return .blocked }
        }
        return .sent
    }

    /// One `sendmsg` of the segments that wait, the callers' bytes among them taken from the front of `payloads`; -1 with `errno`.
    func sendOnce(_ payloads: RawSpan) -> Int {
        let count = Swift.min(socket.segmentCount, 8)
        if count == 1 {
            let segment = socket.segment(at: 0)
            return SocketCalls.send(segment.bytes, payloads.extracting(first: segment.callerByteCount), to: descriptor, MSG_DONTWAIT)
        }
        // Unsafe: the addresses of the queue's bytes and the payloads', read by `sendmsg`. Safe: both are borrowed for the whole of this call, each vector has
        // its bytes' size, and there are at most two for a segment.
        return withUnsafeTemporaryAllocation(of: iovec.self, capacity: 16) { vectors in
            var vectorCount = 0, offset = 0
            for index in 0..<count {
                let segment = socket.segment(at: index)
                segment.bytes.withUnsafeBytes { unsafe vectors.initializeElement(at: vectorCount, to: iovec(iov_base: UnsafeMutableRawPointer(mutating: $0.baseAddress), iov_len: $0.count)) }
                vectorCount += 1
                guard segment.callerByteCount > 0 else { continue }
                payloads.extracting(offset..<offset + segment.callerByteCount).withUnsafeBytes {
                    unsafe vectors.initializeElement(at: vectorCount, to: iovec(iov_base: UnsafeMutableRawPointer(mutating: $0.baseAddress), iov_len: $0.count))
                }
                offset += segment.callerByteCount
                vectorCount += 1
            }
            var message = unsafe msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectors.baseAddress, msg_iovlen: Int32(vectorCount), msg_control: nil, msg_controllen: 0, msg_flags: 0)
            return unsafe sendmsg(descriptor, &message, MSG_NOSIGNAL | MSG_DONTWAIT)
        }
    }

    /// How it compresses a message of so many bytes, if any other peer that does it so gets the same bytes.
    func commonSending(of byteCount: Int) -> WebSocketDeflate.Sending? {
        switch deflate {
        case let box?: box.value.sending.keepsHistory || !box.value.compresses(byteCount: byteCount) ? nil : box.value.sending
        case nil: nil
        }
    }

    /// - Returns: Whether it went compressed, as `scratch` has it.
    @discardableResult
    mutating func send(_ payload: RawSpan, as kind: WebSocketMessageKind, scratch: inout ByteBuffer, lending coders: inout WebSocketDeflateCoders) throws(WebSocketSendError) -> Bool {
        try deflate!.value.send(payload, as: kind, on: &socket, scratch: &scratch, lending: &coders)
    }

    mutating func open(_ part: WebSocketMessagePart, into message: inout ByteBuffer, lending coders: inout WebSocketDeflateCoders) throws(WebSocketError) -> Bool {
        try deflate!.value.open(part, into: &message, &socket, lending: &coders)
    }

    mutating func releaseMemory() {
        socket.releaseMemory()
        guard var box = deflate.take() else { return }
        box.value.releaseMemory()
        deflate = consume box
    }

    /// The bytes of the pong at hand.
    var pong: [UInt8] { [UInt8](copying: socket.controlPayload) }

    mutating func moveReceived(to buffer: inout ByteBuffer) {
        buffer.append(copying: received.unread)
        received = ByteBuffer(capacity: 0)
    }

    mutating func hold(_ payload: RawSpan) {
        if payload.byteCount > held.availableCapacity { held.reserveCapacity(Swift.max(held.unreadByteCount + payload.byteCount, held.capacity * 2)) }
        held.append(copying: payload)
    }
}

// MARK: - Other threads

/// What other threads tell a loop.
public final class WebSocketMailbox: Sendable {
    private struct State: Sendable {
        var descriptors: [Int32] = [], work: [@Sendable (inout WebSocketSet) -> Void] = []
        var isStopped = false, isClosed = false
    }

    private let state = Mutex(State())
    private let waker: EventQueue.Waker

    init(_ waker: EventQueue.Waker) { self.waker = waker }

    /// Has the loop call `body` on its thread: to send something.
    ///
    /// - Returns: Whether the loop is still there.
    @discardableResult
    public func perform(_ body: @escaping @Sendable (inout WebSocketSet) -> Void) -> Bool { put { $0.work.append(body) } }

    /// Has ``WebSocketLoop/run(until:_:)`` return.
    public func stop() { _ = put { $0.isStopped = true } }

    /// A connection to serve, accepted elsewhere.
    ///
    /// - Returns: Whether the loop takes it: if not, it's still the caller's.
    func take(_ descriptor: Int32) -> Bool { put { $0.descriptors.append(descriptor) } }

    private func put(_ change: (inout State) -> Void) -> Bool {
        state.withLock { state in
            guard !state.isClosed else { return false }
            // (Who put something in before has woken it, and it hasn't looked yet.)
            let isFirst = state.descriptors.isEmpty && state.work.isEmpty && !state.isStopped
            change(&state)
            // (With the lock: once it's closed, the queue may be gone.)
            if isFirst { waker.wake() }
            return true
        }
    }

    func empty(_ isStopping: inout Bool) -> (descriptors: [Int32], work: [@Sendable (inout WebSocketSet) -> Void]) {
        state.withLock { state in
            isStopping = state.isStopped
            state.isStopped = false
            defer { (state.descriptors, state.work) = ([], []) }
            return (state.descriptors, state.work)
        }
    }

    func close() {
        let left = state.withLock { state in
            state.isClosed = true
            defer { (state.descriptors, state.work) = ([], []) }
            return state.descriptors
        }
        for descriptor in left { Darwin.close(descriptor) }
    }
}

// MARK: - The loop

/// Many WebSockets on one thread: a server's, clients', or both.
///
/// ```swift
/// struct Echo: WebSocketHandler {
///     mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
///         sockets.send(message.bytes, as: message.kind, to: id)
///     }
/// }
/// var loop = try WebSocketLoop(), echo = Echo()
/// try loop.listen(on: .loopback(v6: false, port: 8080))
/// loop.run(&echo)
/// ```
///
/// All peers' bytes are received in one buffer, and messages given to the handler where they are in it. So a WebSocket that says nothing costs only what it must
/// remember, two kilobytes (three for a client's; `./footprint` measures them), and only a frame that's cut gets memory of its own, until the rest has come.
///
/// ``start(_:_:didEnd:)`` has it run on a thread of its own. For more than one core, start one for each, and have the one that listens share what it accepts
/// (``listen(on:backlog:sharingWith:)``).
///
/// A server's peers aren't encrypted: put it behind something that is.
public struct WebSocketLoop: ~Copyable {
    /// Its WebSockets.
    public var sockets: WebSocketSet
    /// For other threads.
    public let mailbox: WebSocketMailbox
    private var queue: EventQueue
    private var buffer: ByteBuffer
    /// The memory of the last large frame, for the next.
    private var spare = ByteBuffer(capacity: 0)
    /// What TLS needs for a peer's records: many are silent, or have nothing left when their turn is over. (Two buffers each for the server's TLS, an `https` proxy's,
    /// and the HTTP/2 between them.)
    private var spares = SpareBuffers(maximumCountPerSize: 6)
    /// Who had that last, and has it until it's another's turn: one that's heard again and again would only give it to have it back.
    private var borrower = (index: -1, generation: 0 as UInt32)
    private static let largestSpare = WebSocketSet.largestSpare
    /// Where messages that come compressed are opened.
    private var opened = ByteBuffer(capacity: 0)
    private var listener: Int32 = -1
    private var others: [WebSocketMailbox] = [], nextOther = 0
    /// Where each descriptor's peer is.
    private var places: [Int32] = []
    private var time: UInt64
    private var nextSweep: UInt64
    /// Why there are no more connections: too many descriptors are open. Tried again with the next sweep.
    private var isListening = false

    /// - Throws: ``WebSocketFailure/transfer(_:)`` if the process has no descriptor left.
    public init(_ options: WebSocketLoopOptions = WebSocketLoopOptions()) throws(WebSocketFailure) {
        guard let queue = EventQueue(eventCapacity: 256) else { throw .transfer(TransferError(.failedInitialization, "No event queue", systemError: errno)) }
        mailbox = WebSocketMailbox(queue.waker)
        self.queue = queue
        sockets = WebSocketSet(options)
        buffer = ByteBuffer(capacity: Swift.max(options.receiveByteCount, 4 << 10), compactingBelow: 0)
        time = now()
        nextSweep = time &+ Self.sweepInterval
        options.budget.join()
    }

    /// What peers have of their own for bytes on their way through TLS and HTTP/2, for tests.
    package var transitByteCount: Int {
        (0..<sockets.peers.count).reduce(0) { $0 + (sockets.peers[$1].transport?.transitByteCount ?? 0) }
    }

    deinit {
        mailbox.close()
        if listener >= 0 { close(listener) }
        sockets.options.budget.leave(holding: sockets.heldByteCount)
        for index in 0..<sockets.peers.count where sockets.peers[index].phase != .free && sockets.peers[index].transport == nil { close(sockets.peers[index].descriptor) }
    }

    // MARK: Setting up

    /// Listens for clients.
    ///
    /// - Parameters:
    ///   - address: Port 0 for any that's free.
    ///   - mailboxes: Other loops', which get their share of the connections in turn.
    /// - Returns: The port.
    @discardableResult
    public mutating func listen(on address: SocketAddress, backlog: Int32 = 1024, sharingWith mailboxes: [WebSocketMailbox] = []) throws(WebSocketFailure) -> UInt16 {
        precondition(listener < 0, "it listens already")
        guard let descriptor = Descriptors.openSocket(address.family, SOCK_STREAM) else { throw .transfer(TransferError(.failedInitialization, "No socket", systemError: errno)) }
        SocketOptions.set(descriptor, SOL_SOCKET, SO_REUSEADDR, true)
        guard address.bind(descriptor), Darwin.listen(descriptor, backlog) == 0, SocketOptions.setNonblocking(descriptor, true) else {
            let error = errno
            close(descriptor)
            throw .transfer(TransferError(.failedInitialization, "Can't listen: \(String(systemError: error))", systemError: error))
        }
        listener = descriptor
        others = mailboxes
        isListening = true
        queue.watchReading(descriptor, true)
        return UInt16(SocketAddress.described(descriptor, peer: false).port)
    }

    /// Takes a client's WebSocket over: from now on it's one of the loop's. The handler isn't told that it's open.
    ///
    /// - Precondition: It isn't one over HTTP/3 (``WebSocketClientOptions/offersHTTP3``), whose connection would need the loop's time besides its socket.
    public mutating func adopt(_ client: consuming WebSocketClient) -> WebSocketID {
        let transport = client.transport, closeCode = client.closeCode
        precondition(transport.http3Tunnel == nil, "A WebSocketLoop takes no WebSocket over HTTP/3")
        transport.sendFlags = 0
        transport.makeNonblocking()
        // (All peers' bytes come in the loop's own buffer. This may have been asked for long after the last turn.)
        transport.received = ByteBuffer(capacity: 0)
        transport.holdsWindow = false
        transport.giveMemory(to: &spares)
        time = sockets.clock
        let deflate = client.deflate.take(), hasReceived = !client.received.isEmpty, hasMessage = !client.message.isEmpty
        let index = sockets.add(transport.descriptor, transport, client.socket, .open, at: time)
        if hasReceived { sockets.peers[index].received = client.received }
        if hasMessage { sockets.peers[index].message = client.message }
        if let deflate { sockets.peers[index].deflate = UniqueBox(deflate) }
        sockets.count += 1
        place(index)
        if sockets.peers[index].socket.isClosed {
            // It's over already: the handler is told when the loop turns.
            sockets.peers[index].end = sockets.peers[index].socket.failure.map { .violation($0) } ?? .closed(closeCode)
            sockets.peers[index].closed = time
            sockets.list(index)
        } else if sockets.peers[index].socket.hasOutput || transport.hasUnsent { sockets.list(index) }
        // What came with the handshake, or while something was sent: no event tells of it.
        if !sockets.peers[index].received.isEmpty || transport.hasUntold { unheard.append(index) }
        return sockets.id(index)
    }

    /// Has it be so much later, or earlier, for tests of what happens when nothing does.
    package mutating func advanceClock(by nanoseconds: Int64) { sockets.clockOffset &+= nanoseconds }

    /// The system's time for one of the loop's.
    private func systemTime(_ time: UInt64) -> UInt64 { UInt64(clamping: Int64(clamping: time) &- sockets.clockOffset) }

    /// Peers with bytes nobody has looked at.
    private var unheard: [Int] = [], hearing: [Int] = []

    private mutating func place(_ index: Int) {
        let descriptor = Int(sockets.peers[index].descriptor)
        if descriptor >= places.count { places.append(contentsOf: repeatElement(-1, count: Swift.max(descriptor + 1 - places.count, places.count))) }
        places[descriptor] = Int32(index)
        watch(index)
    }

    /// Has the queue tell what's of interest of a peer, if that has changed.
    ///
    /// A stream of HTTP/2 can wait for its server's window, which comes with what's received: then there's nothing in the socket's having room, and it's listened to
    /// whatever is queued.
    private mutating func watch(_ index: Int) {
        let isPlain = !sockets.peers[index].isThroughTransport
        var seeksWindow = false, isProxyWaiting = false
        if !isPlain, let transport = sockets.peers[index].transport { (seeksWindow, isProxyWaiting) = (transport.isWaitingForWindow, transport.isProxyWaiting) }
        let descriptor = sockets.peers[index].descriptor
        let reads = !sockets.peers[index].isPaused || seeksWindow, writes = sockets.peers[index].awaitsWriting && (!seeksWindow || isProxyWaiting)
        if writes != sockets.peers[index].watchesWriting {
            sockets.peers[index].watchesWriting = writes
            queue.watchWriting(descriptor, writes)
        }
        if reads != sockets.peers[index].watchesReading {
            sockets.peers[index].watchesReading = reads
            queue.watchReading(descriptor, reads)
        }
    }

    // MARK: Running

    /// Runs until ``WebSocketMailbox/stop()``, or `deadline`.
    public mutating func run<Handler: WebSocketHandler & ~Copyable>(until deadline: Deadline = .none, _ handler: inout Handler) {
        while turn(until: deadline, &handler), deadline.isNone || systemTime(time) < deadline.time {}
    }

    /// Waits once, at most until `deadline`, and does what there is to do.
    ///
    /// - Returns: `false` if the loop was told to stop.
    @discardableResult
    public mutating func turn<Handler: WebSocketHandler & ~Copyable>(until deadline: Deadline = .none, _ handler: inout Handler) -> Bool {
        var isStopping = false
        // What was sent between two turns.
        flushWaiting(&handler)
        if !unheard.isEmpty {
            // (Those there are now: hearing one may leave more of it, which has to wait for the others' turn.)
            swap(&unheard, &hearing)
            for index in hearing where sockets.peers[index].phase == .open { hear(index, isReadable: false, &handler) }
            hearing.removeAll(keepingCapacity: true)
            flushWaiting(&handler)
        }
        let isBusy = !unheard.isEmpty
        let count = queue.wait(until: isBusy ? Deadline(time: 0) : deadline.earlier(Deadline(time: systemTime(nextSweep))))
        time = sockets.clock
        for event in 0..<count {
            switch queue.event(at: event) {
            case let .readable(descriptor):
                if descriptor == listener { accept() } else if let index = index(of: descriptor) { hear(index, isReadable: true, &handler) }
            case let .writable(descriptor):
                if let index = index(of: descriptor) { flush(index, &handler) }
            case .woken:
                let mail = mailbox.empty(&isStopping)
                for descriptor in mail.descriptors { greet(descriptor) }
                for body in mail.work { body(&sockets) }
            case .signal, nil: break
            }
        }
        flushWaiting(&handler)
        if sockets.exceedsBudget { relieve(&handler) }
        if time >= nextSweep { sweep(&handler) }
        return !isStopping
    }

    private func index(of descriptor: Int32) -> Int? {
        // (An event of this turn's may be of one that an earlier one closed.)
        let place = Int(descriptor) < places.count ? places[Int(descriptor)] : -1
        return place >= 0 ? Int(place) : nil
    }

    private mutating func accept() {
        for _ in 0..<64 {
            guard let descriptor = Descriptors.acceptSocket(from: listener) else {
                // Out of descriptors: the clients wait, and asking again at once would only burn time.
                if errno == EMFILE || errno == ENFILE {
                    queue.watchReading(listener, false)
                    isListening = false
                }
                return
            }
            let turn = nextOther
            nextOther = nextOther == others.count ? 0 : nextOther + 1
            if turn < others.count, others[turn].take(descriptor) { continue }
            greet(descriptor)
        }
    }

    /// A new client.
    private mutating func greet(_ descriptor: Int32) {
        SocketOptions.setNonblocking(descriptor, true)
        SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        place(sockets.add(descriptor, nil, WebSocketConnection(role: .server, options: sockets.options.socket), .greeting, at: time))
    }

    // MARK: Receiving

    /// Receives what a peer has sent, and gives it to the handler.
    ///
    /// - Parameter isReadable: Whether the socket has something, as opposed to what was received before.
    private mutating func hear<Handler: WebSocketHandler & ~Copyable>(_ index: Int, isReadable: Bool, _ handler: inout Handler) {
        let received: Received
        if sockets.peers[index].received.unreadByteCount > buffer.capacity / 4 || sockets.peers[index].socket.awaitedByteCount > buffer.capacity {
            // A large frame gathers in memory of its own.
            var own = ByteBuffer(capacity: 0)
            swap(&own, &sockets.peers[index].received)
            received = receive(index, isReadable, into: &own)
            attend(index, &own, &handler)
            keep(index, &own)
            if own.isEmpty, own.capacity > spare.capacity, own.capacity <= Self.largestSpare { swap(&own, &spare) }
        } else {
            buffer.removeAll()
            if !sockets.peers[index].received.isEmpty { sockets.peers[index].moveReceived(to: &buffer) }
            var shared = ByteBuffer(capacity: 0)
            swap(&shared, &buffer)
            received = receive(index, isReadable, into: &shared)
            attend(index, &shared, &handler)
            if !shared.isEmpty, sockets.peers[index].phase != .free { keep(index, copying: shared.unread) }
            swap(&shared, &buffer)
        }
        guard sockets.peers[index].phase != .free else { return }
        noteParts(index)
        if received == .end { return leave(index, sockets.peers[index].end ?? .cut, &handler) }
        if sockets.peers[index].isThroughTransport, let transport = sockets.peers[index].transport {
            if transport.hasUntold, !sockets.peers[index].isPaused { unheard.append(index) }
            // (What came may have been the window.)
            if transport.hasUnsent || sockets.peers[index].awaitsWriting { return flush(index, &handler) }
        }
        if sockets.peers[index].socket.hasOutput || sockets.peers[index].end != nil { flush(index, &handler) }
    }

    /// Gives a peer the memory for TLS' records that the last one had, unless it's the same. (What isn't empty stays with whom it is, who gives it after a later turn.)
    @inline(__always)
    private mutating func lend(to index: Int, _ transport: Connection) {
        let generation = sockets.peers[index].generation
        if borrower.index != index || borrower.generation != generation { move(to: index, generation, transport) }
    }

    @inline(never)
    private mutating func move(to index: Int, _ generation: UInt32, _ transport: Connection) {
        // (One that's gone freed it.)
        if borrower.index >= 0, sockets.peers[borrower.index].generation == borrower.generation { sockets.peers[borrower.index].transport?.giveMemory(to: &spares) }
        transport.takeMemory(from: &spares)
        borrower = (index, generation)
    }

    /// What's left of a peer's bytes is a message that isn't whole: counts its memory, and its time.
    ///
    /// (The connection is asked too: a first frame may be empty, or bring what nothing can be made of yet, and there's a decoder lent for it.)
    private mutating func noteParts(_ index: Int) {
        if sockets.peers[index].phase == .leaving { dropParts(index) }
        sockets.account(for: index)
        if sockets.peers[index].received.isEmpty, sockets.peers[index].message.isEmpty, !sockets.peers[index].socket.isWithinMessage {
            sockets.peers[index].partialSince = 0
        } else if sockets.peers[index].partialSince == 0 { sockets.peers[index].partialSince = time }
    }

    /// What has come of a peer's message isn't waited for any more.
    private mutating func dropParts(_ index: Int) {
        sockets.peers[index].received = ByteBuffer(capacity: 0)
        sockets.peers[index].message = ByteBuffer(capacity: 0)
    }

    private enum Received {
        case some, nothing, end
    }

    private mutating func receive(_ index: Int, _ isReadable: Bool, into bytes: inout ByteBuffer) -> Received {
        let count: Int
        if sockets.peers[index].isThroughTransport, let transport = sockets.peers[index].transport {
            // (Even when no event tells of it, for that's why it's asked.)
            swap(&bytes, &transport.received)
            lend(to: index, transport)
            count = transport.receiveOpenNow()
            let error = errno
            swap(&bytes, &transport.received)
            errno = error
        } else {
            guard isReadable else { return .nothing }
            // (Whoever kept the bytes made room for what was known to be missing. Of a handshake's head nothing is, and `recv` into no room says that the peer has ended.)
            if bytes.freeCapacity == 0, !bytes.compact() { bytes.reserveCapacity(Swift.max(bytes.capacity * 2, 4 << 10)) }
            count = bytes.receive(from: sockets.peers[index].descriptor, MSG_DONTWAIT)
        }
        if count > 0 { return .some }
        return count < 0 && (errno == EAGAIN || errno == EINTR) ? .nothing : .end
    }

    /// Keeps the rest of a frame in a buffer with room for all of it.
    private mutating func keep(_ index: Int, copying bytes: RawSpan) {
        let needed = Swift.max(sockets.peers[index].socket.awaitedByteCount, bytes.byteCount)
        var own = ByteBuffer(capacity: 0)
        // (The last one's, if it's not much too large.)
        if needed <= spare.capacity, needed > spare.capacity / 4 { swap(&own, &spare) } else { own = ByteBuffer(capacity: needed, compactingBelow: 0) }
        own.append(copying: bytes)
        sockets.peers[index].received = own
    }

    private mutating func keep(_ index: Int, _ own: inout ByteBuffer) {
        guard sockets.peers[index].phase != .free, !own.isEmpty else { return }
        let needed = Swift.max(sockets.peers[index].socket.awaitedByteCount, own.unreadByteCount)
        // (Room for the rest, at the end.)
        if needed > own.capacity { own.reserveCapacity(needed) } else if own.freeCapacity < needed - own.unreadByteCount { own.compact() }
        swap(&own, &sockets.peers[index].received)
    }

    /// Goes through a peer's bytes.
    private mutating func attend<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ bytes: inout ByteBuffer, _ handler: inout Handler) {
        switch sockets.peers[index].phase {
        case .free, .leaving: return bytes.removeAll()
        // (Neither of these has longer for saying something: a client could take for ever over its handshake.)
        case .greeting: guard greet(index, &bytes, &handler) else { return }
        case .open: break
        }
        let place = sockets.peers.at(index)
        place.peer.heard = time
        place.peer.isPinged = false
        guard place.peer.end == nil else { return bytes.removeAll() }
        let count = bytes.unreadByteCount
        var left = 0
        if place.peer.socket.role == .server {
            bytes.withMutableUnread { span in
                while place.peer.end == nil {
                    do throws(WebSocketError) {
                        switch try place.peer.socket.next(in: &span) {
                        case let .message(part): try give(part, index, place, &handler)
                        case .ping: break
                        case .pong: givePong(index, &handler)
                        case let .close(code): place.peer.end = .closed(code)
                        case .needsMore: return left = span.byteCount
                        }
                    } catch { place.peer.end = .violation(error) }
                }
            }
        } else {
            var span = bytes.unread
            reading: while place.peer.end == nil {
                do throws(WebSocketError) {
                    switch try place.peer.socket.next(in: &span) {
                    case let .message(part): try give(part, index, place, &handler)
                    case .ping: break
                    case .pong: givePong(index, &handler)
                    case let .close(code): place.peer.end = .closed(code)
                    case .needsMore:
                        left = span.byteCount
                        break reading
                    }
                } catch { place.peer.end = .violation(error) }
            }
        }
        bytes.consume(count - left)
        if place.peer.end != nil, place.peer.closed == nil { place.peer.closed = time }
    }

    @inline(__always)
    private mutating func give<Handler: WebSocketHandler & ~Copyable>(
        _ part: WebSocketMessagePart, _ index: Int, _ place: WebSocketPeers.Place, _ handler: inout Handler
    ) throws(WebSocketError) {
        let id = WebSocketID(slot: UInt32(index), generation: place.peer.generation)
        // (What's left after it is another's beginning.)
        if part.isLast { place.peer.partialSince = 0 }
        if part.isCompressed { return try giveOpened(part, index, &handler) }
        if part.isWhole { return handler.didReceive(WebSocketMessage(part.bytes, part.kind), from: id, &sockets) }
        // (Out of the set while the handler has that.)
        var message = ByteBuffer(capacity: 0)
        swap(&message, &sockets.peers[index].message)
        if message.append(part) {
            handler.didReceive(WebSocketMessage(message.unread, part.kind), from: id, &sockets)
        } else { swap(&message, &sockets.peers[index].message) }
    }

    /// A message that's compressed.
    private mutating func giveOpened<Handler: WebSocketHandler & ~Copyable>(_ part: WebSocketMessagePart, _ index: Int, _ handler: inout Handler) throws(WebSocketError) {
        var message = ByteBuffer(capacity: 0)
        // (One that's all here is opened in memory all peers share.)
        if part.isWhole { swap(&message, &opened) } else { swap(&message, &sockets.peers[index].message) }
        // (`allowsCompressedMessages` says that there's one.)
        let isMessage = try sockets.open(part, index, into: &message)
        if isMessage { handler.didReceive(WebSocketMessage(message.unread, part.kind), from: sockets.id(index), &sockets) }
        // (Once it's given nothing of it is left: a peer that has something owes the rest.)
        if part.isWhole { if message.capacity <= Self.largestSpare { swap(&message, &opened) } } else if !isMessage { swap(&message, &sockets.peers[index].message) }
    }

    private mutating func givePong<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ handler: inout Handler) {
        let payload = sockets.peers[index].pong, time = sockets.clock
        sockets.peers[index].pings?.value.didReceive(payload.span.bytes, at: time)
        handler.didReceivePong(payload.span.bytes, from: sockets.id(index), &sockets)
    }

    // MARK: Handshakes

    /// Answers a client's handshake, once it's all here.
    ///
    /// - Returns: Whether the WebSocket is open: what follows is frames.
    private mutating func greet<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ bytes: inout ByteBuffer, _ handler: inout Handler) -> Bool {
        var handshake = WebSocketServerHandshake(), answer: [UInt8] = [], accepted: WebSocketUpgradeRequest?, refusal = HTTPStatus.badRequest, agreed: PerMessageDeflate?
        do throws(WebSocketUpgradeError) {
            guard let request = try handshake.request(in: bytes.unread) else { return false }
            bytes.consume(request.headByteCount)
            switch handler.answer(request) {
            case let .accept(subprotocol, fields):
                agreed = sockets.options.compression?.answer(to: request)
                answer = Self.written(768 + (subprotocol?.utf8.count ?? 0) + fields.byteCount + 4 * fields.count) { writer throws(WebSocketUpgradeWriterError) in
                    try request.writeResponse(subprotocol: subprotocol, extensions: agreed.map { [$0.response] } ?? [], fields: fields, to: &writer)
                }
                if !answer.isEmpty { accepted = request }
            case let .refuse(status): refusal = status
            }
        } catch { refusal = error.status }
        if accepted == nil { answer = Self.written(512) { writer throws(WebSocketUpgradeWriterError) in try WebSocketServerHandshake.writeRefusal(refusal, to: &writer) } }
        // (It has said nothing before: there's room for this.)
        let isSent = SocketCalls.send(answer.span.bytes, to: sockets.peers[index].descriptor, MSG_DONTWAIT) == answer.count
        guard let accepted, isSent else {
            bytes.removeAll()
            shut(index)
            return false
        }
        if let agreed {
            var options = sockets.options.socket
            options.allowsCompressedMessages = true
            sockets.peers[index].deflate = UniqueBox(WebSocketDeflate(agreed, role: .server, maximumMessageByteCount: options.maximumMessageByteCount))
            // (Nothing has happened on the one it was made with.)
            sockets.peers[index].socket = WebSocketConnection(role: .server, options: options)
        }
        sockets.peers[index].phase = .open
        sockets.count += 1
        handler.didOpen(sockets.id(index), accepted, &sockets)
        return true
    }

    private static func written(_ byteCount: Int, _ body: (inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) -> Void) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: byteCount), count = 0
        do throws(WebSocketUpgradeWriterError) {
            var span = bytes.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try body(&writer)
            count = writer.byteOffset
        } catch {}
        bytes.removeLast(byteCount - count)
        return bytes
    }

    // MARK: Sending, and ending

    private mutating func flushWaiting<Handler: WebSocketHandler & ~Copyable>(_ handler: inout Handler) {
        // (A handler that's told of an end may send something to another.)
        while let index = sockets.waiting.popLast() {
            sockets.peers[Int(index)].isListed = false
            if sockets.peers[Int(index)].phase == .open { flush(Int(index), &handler) }
        }
    }

    /// Sends what's queued for a peer, as much as the system takes.
    private mutating func flush<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ handler: inout Handler) {
        guard sockets.peers[index].phase == .open else { return }
        let hadToWait = sockets.peers[index].awaitsWriting, before = sockets.peers[index].queuedByteCount
        if sockets.peers[index].isThroughTransport, let transport = sockets.peers[index].transport { lend(to: index, transport) }
        let pushed = sockets.peers[index].push()
        sockets.account(for: index)
        // One that takes what it had no room for is there, however long it takes over all of it.
        if hadToWait, sockets.peers[index].queuedByteCount < before {
            sockets.peers[index].heard = time
            sockets.peers[index].isPinged = false
            if sockets.peers[index].closed != nil { sockets.peers[index].closed = time }
        }
        switch pushed {
        case .broken: leave(index, sockets.peers[index].end ?? .cut, &handler)
        case .blocked:
            let queued = sockets.peers[index].queuedByteCount
            if queued > sockets.options.maximumQueuedByteCount { return leave(index, .tooSlow, &handler) }
            sockets.peers[index].awaitsWriting = true
            if queued >= sockets.options.pausingByteCount { sockets.peers[index].isPaused = true }
            watch(index)
        case .sent:
            if let end = sockets.peers[index].end {
                tell(index, end, &handler)
                return shut(index)
            }
            guard hadToWait else { return }
            let wasPaused = sockets.peers[index].isPaused
            sockets.peers[index].awaitsWriting = false
            sockets.peers[index].isPaused = false
            watch(index)
            // (It wasn't listened to: whatever it's about to say, it couldn't before.)
            if wasPaused, sockets.peers[index].partialSince > 0 { sockets.peers[index].partialSince = time }
            if wasPaused, sockets.peers[index].transport?.hasUntold ?? false { unheard.append(index) }
            handler.didDrain(sockets.id(index), &sockets)
        }
    }

    private mutating func tell<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ end: WebSocketEnd, _ handler: inout Handler) {
        guard sockets.peers[index].phase == .open else { return }
        sockets.peers[index].phase = .leaving
        sockets.count -= 1
        handler.didClose(sockets.id(index), end, &sockets)
    }

    /// This end is done: once the peer is too, the connection goes.
    private mutating func shut(_ index: Int) {
        sockets.peers[index].phase = .leaving
        sockets.peers[index].heard = time
        // (Its descriptor's own events end with it. A client leaves at once: what a server still sends is nothing it waits for.)
        guard sockets.peers[index].transport == nil, shutdown(sockets.peers[index].descriptor, SHUT_WR) == 0 else { return forget(index) }
        sockets.peers[index].isPaused = false
        sockets.peers[index].awaitsWriting = false
        dropParts(index)
        sockets.peers[index].releaseMemory()
        sockets.account(for: index)
        watch(index)
    }

    /// The connection is over.
    private mutating func leave<Handler: WebSocketHandler & ~Copyable>(_ index: Int, _ end: WebSocketEnd, _ handler: inout Handler) {
        tell(index, end, &handler)
        forget(index)
    }

    private mutating func forget(_ index: Int) {
        let descriptor = sockets.peers[index].descriptor
        queue.forget(descriptor)
        places[Int(descriptor)] = -1
        sockets.remove(index)
    }

    /// Has those go that hold the most, until the budget is met, or others' loops hold what's too much: they see to it, once a second at the latest.
    private mutating func relieve<Handler: WebSocketHandler & ~Copyable>(_ handler: inout Handler) {
        // (What's only kept for the next message goes first.)
        var holders: [(index: Int, generation: UInt32, byteCount: Int)] = []
        for index in 0..<sockets.peers.count where sockets.peers[index].countedByteCount > 0 {
            sockets.peers[index].releaseMemory()
            sockets.account(for: index)
            if sockets.peers[index].countedByteCount > 0 { holders.append((index, sockets.peers[index].generation, sockets.peers[index].countedByteCount)) }
        }
        holders.sort { $0.byteCount > $1.byteCount }
        for (index, generation, _) in holders {
            guard sockets.exceedsBudget else { return }
            // (The handler, told of one's end, may have ended another.)
            guard isHolder(index, generation) else { continue }
            guard !sockets.peers[index].isSlow, sockets.peers[index].end == nil else {
                leave(index, sockets.peers[index].end ?? .tooSlow, &handler)
                continue
            }
            dropParts(index)
            sockets.peers[index].socket.close(.tryAgainLater, reason: RawSpan())
            sockets.peers[index].end = .overBudget
            sockets.peers[index].closed = time
            flush(index, &handler)
            // (It doesn't take what's before the Close, and that's too much, too.)
            if sockets.exceedsBudget, isHolder(index, generation) { leave(index, .overBudget, &handler) }
        }
    }

    /// Whether it's still that peer, with something that's counted.
    private func isHolder(_ index: Int, _ generation: UInt32) -> Bool {
        sockets.peers[index].generation == generation && sockets.peers[index].phase == .open && sockets.peers[index].countedByteCount > 0
    }

    // MARK: Time

    private static let sweepInterval: UInt64 = 1_000_000_000
    /// How long a peer may take to end a connection that's closed, or without taking any of what it's sent before that.
    private static let leavingTime: UInt64 = 5_000_000_000
    /// After this long without a word a peer's queue gives its memory back.
    private static let restingTime: UInt64 = 5_000_000_000

    /// Once a second: whoever has been silent for too long.
    private mutating func sweep<Handler: WebSocketHandler & ~Copyable>(_ handler: inout Handler) {
        nextSweep = time &+ Self.sweepInterval
        if listener >= 0, !isListening {
            isListening = true
            queue.watchReading(listener, true)
        }
        let instant = ContinuousClock.now + .nanoseconds(sockets.clockOffset)
        // (Never is longer than anybody has been silent.)
        let options = sockets.options, handshakeTimeout = options.handshakeTimeout?.wholeNanoseconds ?? .max, idleTimeout = options.idleTimeout?.wholeNanoseconds ?? .max,
            messageTimeout = options.messageTimeout?.wholeNanoseconds ?? .max
        for index in 0..<sockets.peers.count {
            // (Heard in this very turn, it may seem to have been later.)
            let silence = time > sockets.peers[index].heard ? time - sockets.peers[index].heard : 0
            switch sockets.peers[index].phase {
            case .free: continue
            case .greeting: if silence > handshakeTimeout { forget(index) }
            case .leaving: if silence > Self.leavingTime { forget(index) }
            case .open:
                if let closed = sockets.peers[index].closed, time > closed, time - closed > Self.leavingTime {
                    leave(index, sockets.peers[index].end ?? .cut, &handler)
                    continue
                }
                if sockets.peers[index].partialSince > 0, !sockets.peers[index].isPaused, time > sockets.peers[index].partialSince,
                   time - sockets.peers[index].partialSince > messageTimeout {
                    leave(index, .tooSlow, &handler)
                    continue
                }
                sockets.peers[index].socket.passTime(to: instant)
                if silence > Self.restingTime {
                    sockets.peers[index].releaseMemory()
                    sockets.account(for: index)
                }
                if silence > idleTimeout {
                    leave(index, .silent, &handler)
                } else if silence > idleTimeout / 2, !sockets.peers[index].isPinged {
                    sockets.peers[index].isPinged = true
                    // (Not `sendPing(_:to:)`: whoever uses that is told of its own pings' times.)
                    if (try? sockets.peers[index].socket.sendPing(RawSpan())) != nil { sockets.list(index) }
                }
            }
        }
        flushWaiting(&handler)
    }
}

// MARK: - On a thread of its own

/// What a loop's thread takes with it, once.
private protocol WebSocketThreadWork: Sendable { func run() }

private final class WebSocketThread<Handler: WebSocketHandler & ~Copyable>: WebSocketThreadWork {
    private struct Parts: ~Copyable {
        var loop: WebSocketLoop, handler: Handler
        let didEnd: (consuming WebSocketLoop, consuming Handler) -> Void

        consuming func run() {
            loop.run(&handler)
            didEnd(loop, handler)
        }
    }

    private let parts: Mutex<Parts?>

    init(_ loop: consuming sending WebSocketLoop, _ handler: consuming sending Handler, _ didEnd: sending @escaping (consuming WebSocketLoop, consuming Handler) -> Void) {
        parts = Mutex(Parts(loop: loop, handler: handler, didEnd: didEnd))
    }

    func run() { parts.withLock { $0.take() }?.run() }
}

public extension WebSocketLoop {
    /// Runs a loop on a thread of its own, until ``WebSocketMailbox/stop()``: it goes on whether or not anybody has the mailbox.
    ///
    /// ```swift
    /// var loop = try WebSocketLoop()
    /// let port = try loop.listen(on: .loopback(v6: false, port: 0))
    /// let mailbox = try WebSocketLoop.start(loop, Echo())
    /// …
    /// mailbox.stop()
    /// ```
    ///
    /// - Parameter didEnd: Called on that thread once the loop has been told to stop, with the loop and the handler: to go on with ``turn(until:_:)`` until the clients are gone, or to take
    ///   what the handler has gathered. What's still open when it lets go of the loop is cut.
    /// - Returns: The loop's mailbox.
    /// - Throws: ``WebSocketFailure/transfer(_:)`` if there's no thread to be had; the loop is gone then.
    @discardableResult
    static func start<Handler: WebSocketHandler & ~Copyable>(
        _ loop: consuming sending WebSocketLoop, _ handler: consuming sending Handler,
        didEnd: sending @escaping (_ loop: consuming WebSocketLoop, _ handler: consuming Handler) -> Void = { _, _ in }
    ) throws(WebSocketFailure) -> WebSocketMailbox {
        let mailbox = loop.mailbox, work: any WebSocketThreadWork = WebSocketThread(loop, handler, didEnd)
        // (A stack like the main thread's: what the handler does is anybody's guess.)
        guard startDetachedThread(quality: QOS_CLASS_USER_INITIATED, stackByteCount: 8 << 20, { work.run() }) else { throw .transfer(.noThread) }
        return mailbox
    }
}
