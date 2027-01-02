internal import Bytes
public import BytesSockets
internal import BytesSocketsAsync
internal import Darwin
public import HTTP3
internal import Synchronization
internal import WebTransport

/// A WebTransport session with a server, for tasks.
///
/// ```swift
/// let session = try await AsyncWebTransport.connect(to: "https://example.com/game")
/// try await session.sendDatagram(position)
/// let stream = try await session.openStream()
/// try await stream.write(request, isLast: true)
/// let answer = try await stream.readToEnd()
/// for try await stream in session.streams { … }            // the server's
/// ```
///
/// Whoever sends does so itself: what's written is on its way when the call returns, without another thread. Only what's sent within microseconds of something else leaves
/// a few microseconds later, with all that's written until then. What comes is taken by one task of the session's own, which wakes who waits for it. Tasks that wait take no thread, and any number of them may use a session at once.
///
/// The session closes with ``close(code:message:until:)``, or when neither it nor a stream of it is kept any more.
public final class AsyncWebTransport: Sendable {
    fileprivate let core: Core
    /// Which of ``WebTransportOptions/protocols`` the server chose.
    public let selectedProtocol: String?

    /// Connects, and has the server open a session.
    ///
    /// - Parameters:
    ///   - url: An `https:` URL.
    ///   - deadline: By when it must be done.
    public static func connect(
        to url: String, _ options: WebTransportClientOptions = WebTransportClientOptions(), until deadline: Deadline = .none
    ) async throws(WebTransportFailure) -> AsyncWebTransport {
        // (Names, addresses, and TLS are asked for by calls that wait: on a thread that's there for that.)
        let noThread = WebTransportFailure.transfer(.noThread), isOnSharedThread = prefersSharedThread
        return try await connectOnThread(cancelled: .cancelled, noThread: noThread) { abort throws(WebTransportFailure) in
            try AsyncWebTransport(
                WebTransportClient.connect(to: url, options, by: Client(context: options.context), until: deadline, abort: abort), isOnSharedThread: isOnSharedThread
            )
        }
    }

    /// Takes a session over that was made by calls that wait. Do it before any stream is used: one that was told of or opened there has no ``Stream`` here.
    ///
    /// - Throws: ``WebTransportFailure/transfer(_:)`` if the process has no descriptor or no thread left to wait with.
    public convenience init(_ client: consuming WebTransportClient) throws(WebTransportFailure) { try self.init(client, isOnSharedThread: Self.prefersSharedThread) }

    private init(_ client: consuming WebTransportClient, isOnSharedThread: Bool) throws(WebTransportFailure) {
        selectedProtocol = client.selectedProtocol
        core = try Core(client)
        core.start(isOnSharedThread: isOnSharedThread)
    }

    /// Runs tasks on the thread that waits for all sockets, between what it does for them.
    ///
    /// ```swift
    /// try await withTaskExecutorPreference(AsyncWebTransport.executor) {
    ///     let session = try await AsyncWebTransport.connect(to: url)
    ///     await withDiscardingTaskGroup { group in … }                  // these too
    /// }
    /// ```
    ///
    /// For many tasks that do little but send and receive, on sessions that were connected by such a task: no thread is woken for any of them, and none waits for another's lock. With a
    /// hundred streams at a time that's most of the CPU time. What they do holds up every other session's and WebSocket's news, so anything that computes for more than some
    /// microseconds belongs elsewhere, and so does a call that blocks: ``WebTransportClient``'s over a shared socket may wait for this very thread, and never end.
    public static var executor: any TaskExecutor { SocketReadiness.executor }

    /// Whether the calling task runs there.
    private static var prefersSharedThread: Bool {
        // Unsafe: the task may only be used in the closure, and what's compared may be gone. Safe: it is, and the shared thread's executor never goes.
        unsafe withUnsafeCurrentTask { unsafe $0?.unownedTaskExecutor == executor.asUnownedTaskExecutor() }
    }

    deinit { core.abandon() }

    // MARK: - Datagrams

    /// Whether its TLS session is an earlier connection's.
    public var isResumed: Bool { core.withLock { $0.client.isResumed } }
    /// Whether its socket is a new one, was handed on by an earlier connection, or is shared.
    public var socketUse: DatagramSocketUse { core.withLock { $0.client.socketUse } }

    /// The most bytes a datagram may have now: it follows what the path carries.
    public var maximumDatagramByteCount: Int { core.withLock { $0.client.maximumDatagramByteCount } }

    /// Sends a datagram, which arrives whole or not at all. When the network takes no more for now, it waits until there's room.
    ///
    /// - Parameter dropsOldest: Not to wait, but to drop those that have waited longest: as fits what's only of use while it's new.
    /// - Returns: `false` for one that's larger than ``maximumDatagramByteCount``.
    @discardableResult
    public func sendDatagram(_ payload: [UInt8], dropsOldest: Bool = false, until deadline: Deadline = .none) async throws(WebTransportFailure) -> Bool {
        try await sendDatagram(payload.span.bytes, dropsOldest: dropsOldest, until: deadline)
    }

    /// The same, of bytes that are somewhere already.
    @discardableResult
    public func sendDatagram(_ payload: RawSpan, dropsOldest: Bool = false, until deadline: Deadline = .none) async throws(WebTransportFailure) -> Bool {
        if Task.isCancelled { throw .cancelled }
        while true {
            let (result, turn) = core.send { ($0.client.sendDatagram(payload, dropsOldest: dropsOldest), $0.turnCount) }
            switch result {
            case .queued: return true
            case .tooLarge: return false
            case .over: throw core.endReason
            case .full: try await core.wait(for: .datagramRoom, since: turn, until: deadline)
            }
        }
    }

    /// Reads a datagram, the oldest there is, or waits for one. Each goes to one task.
    ///
    /// - Parameter body: Gets it where it lies, and mustn't use the session: it has the session's lock.
    public func readDatagram<Value>(until deadline: Deadline = .none, _ body: (RawSpan) -> Value) async throws(WebTransportFailure) -> Value {
        // (Though there may be one: a server that always has another would keep the task for ever. So it is with streams, and with what comes on them.)
        if Task.isCancelled { throw .cancelled }
        while true {
            var value: Value?
            let (failure, turn) = core.withLock { core in
                core.client.readDatagram { value = body($0) }
                return (core.client.failure, core.turnCount)
            }
            if let value { return value }
            if let failure { throw failure }
            try await core.wait(for: .datagram, since: turn, until: deadline)
        }
    }

    /// The next datagram, as bytes of one's own.
    public func readDatagram(until deadline: Deadline = .none) async throws(WebTransportFailure) -> [UInt8] {
        try await readDatagram(until: deadline) { [UInt8](copying: $0) }
    }

    /// The datagrams that come, until the session is over.
    public var datagrams: Datagrams { Datagrams(session: self) }

    // MARK: - Streams

    /// Opens a stream, once the server allows one more.
    ///
    /// - Parameter bidirectional: Whether the server sends on it too.
    public func openStream(bidirectional: Bool = true, until deadline: Deadline = .none) async throws(WebTransportFailure) -> Stream {
        while true {
            let (id, turn) = try core.withLock { core throws(WebTransportFailure) in
                let id = try core.client.openStream(bidirectional: bidirectional)
                core.flushLater(id)
                return (id, core.turnCount)
            }
            if let id { return Stream(id, self) }
            try await core.wait(for: .streamRoom, since: turn, until: deadline)
        }
    }

    /// The next stream the server opens. Each goes to one task.
    public func acceptStream(until deadline: Deadline = .none) async throws(WebTransportFailure) -> Stream {
        if Task.isCancelled { throw .cancelled }
        while true {
            // (Those that came before the session's end are still given.)
            let (id, failure, turn) = core.withLock { ($0.takeAccepted(), $0.client.failure, $0.turnCount) }
            if let id { return Stream(id, self) }
            if let failure { throw failure }
            try await core.wait(for: .stream, since: turn, until: deadline)
        }
    }

    /// The streams the server opens, until the session is over.
    public var streams: Streams { Streams(session: self) }

    // MARK: - For tests

    /// How many of the server's streams nobody has taken yet.
    package var untakenStreamCount: Int { core.withLock { $0.accepted.count } }
    /// How many tasks wait for something, how many streams something is kept for, and when the next turn is due though nothing comes.
    package var waits: (tasks: Int, streams: Int, nextTurn: UInt64) { core.withLock { ($0.sleeperCount, $0.waiting.count, $0.armed) } }

    // MARK: - The end

    /// Whether the server has asked for the session to end when it suits.
    public var isDraining: Bool { core.withLock { $0.isDraining } }

    /// Waits until the server asks for the session to end when it suits.
    ///
    /// - Throws: Why the session is over, if it is before that.
    public func waitUntilDraining(until deadline: Deadline = .none) async throws(WebTransportFailure) {
        while true {
            let (isDraining, failure, turn) = core.withLock { ($0.isDraining, $0.client.failure, $0.turnCount) }
            if isDraining { return }
            if let failure { throw failure }
            try await core.wait(for: .draining, since: turn, until: deadline)
        }
    }

    /// Why the session is over, or `nil` while it isn't.
    public var failure: WebTransportFailure? { core.failure }

    /// Waits until the session is over, and says why: ``WebTransportFailure/closed(code:message:)`` if somebody closed it.
    public func waitUntilClosed() async -> WebTransportFailure {
        while true {
            let (failure, turn) = core.withLock { ($0.client.failure, $0.turnCount) }
            if let failure { return failure }
            do throws(WebTransportFailure) { try await core.wait(for: .closed, since: turn) } catch { return error }
        }
    }

    /// Tells the server that this end would like to finish: nothing else changes.
    public func drain() { core.send { $0.client.drain() } }

    /// Ends the session, telling the server's application why. What's on its way on streams is lost: wait for the server's answers first, if they matter.
    ///
    /// It returns when the server has got it, or at the deadline: in a task that was cancelled, too, which is where it's mostly called.
    ///
    /// - Parameters:
    ///   - message: At most 1,024 bytes of UTF-8; the rest is cut off.
    ///   - deadline: By when the server must have got it. In five seconds, unless it's given.
    public func close(code: UInt32 = 0, message: String = "", until deadline: Deadline? = nil) async {
        core.close(code: code, message: message, until: .closing(deadline))
        _ = await withTaskCancellationShield { await waitUntilClosed() }
    }
}

public extension AsyncWebTransport {
    /// The datagrams of a session, each with its bytes copied.
    struct Datagrams: AsyncSequence, AsyncIteratorProtocol, Sendable {
        fileprivate let session: AsyncWebTransport

        public func makeAsyncIterator() -> Self { self }
        public mutating func next() async throws(WebTransportFailure) -> [UInt8]? { try await next(isolation: nil) }
        public mutating func next(isolation _: isolated any Actor?) async throws(WebTransportFailure) -> [UInt8]? {
            do throws(WebTransportFailure) { return try await session.readDatagram() } catch {
                if case .closed = error { return nil }
                throw error
            }
        }
    }

    /// The streams the server opens.
    struct Streams: AsyncSequence, AsyncIteratorProtocol, Sendable {
        fileprivate let session: AsyncWebTransport

        public func makeAsyncIterator() -> Self { self }
        public mutating func next() async throws(WebTransportFailure) -> Stream? { try await next(isolation: nil) }
        public mutating func next(isolation _: isolated any Actor?) async throws(WebTransportFailure) -> Stream? {
            do throws(WebTransportFailure) { return try await session.acceptStream() } catch {
                if case .closed = error { return nil }
                throw error
            }
        }
    }

    /// Why a stream can't be read or written any more.
    enum StreamFailure: Error, Sendable {
        /// The server gave up sending, with its application's code; `nil` if it gave none.
        case reset(code: UInt32?)
        /// The server wants no more, with its application's code.
        case stopped(code: UInt32?)
        /// This end has ended the stream, or given it up: a read after ``Stream/stop(code:)`` throws this, as what's missing isn't the server's end.
        case ended
        /// More came than ``Stream/readToEnd(atMost:until:)`` was to read.
        case tooLong
        /// The session is over, or the task was cancelled, or its time (``WebTransportFailure/timedOut``), after which the stream can still be used.
        case session(WebTransportFailure)
    }

    /// A stream of a session. One task reads and one writes at a time.
    ///
    /// Give it up by letting go of it: what wasn't ended is reset, and what the server still sends stopped, both with code 0.
    final class Stream: Sendable, Identifiable {
        public let id: WebTransportStreamID
        private let session: AsyncWebTransport
        private var core: Core { session.core }
        // What's known without the lock, which many streams share: whether each half has come to its proper end, and whether all that had come was read when somebody last
        // looked. (Then there's no use in looking again before waiting.)
        private let isWritten: Atomic<Bool>, isRead: Atomic<Bool>, isDrained: Atomic<Bool>
        // Whether this end stopped it before its end was read, and whether a task ever had to wait, for which the session keeps a place.
        private let isStopped = Atomic(false), hasWaited = Atomic(false)

        fileprivate init(_ id: WebTransportStreamID, _ session: AsyncWebTransport) {
            (self.id, self.session) = (id, session)
            isWritten = Atomic(id.isServerInitiated && !id.isBidirectional)
            isRead = Atomic(!id.isServerInitiated && !id.isBidirectional)
            isDrained = Atomic(!id.isServerInitiated)
        }

        deinit {
            // (Nothing to tell anybody, then, and nobody waits.)
            if isWritten.load(ordering: .relaxed), isRead.load(ordering: .relaxed) {
                if hasWaited.load(ordering: .relaxed) { core.withLock { [id] in $0.waiting[id] = nil } }
                return
            }
            core.send { [id] core in
                core.client.reset(id)
                core.client.stop(id)
                core.waiting[id] = nil
            }
        }

        /// Whether both ends send on it.
        public var isBidirectional: Bool { id.isBidirectional }

        // MARK: Writing

        /// Sends bytes. It returns when they're all on their way, or kept to be.
        ///
        /// - Parameters:
        ///   - isLast: Whether the stream ends with them.
        ///   - deadline: Until when to wait for room. What there was room for before goes out all the same: a stream whose write timed out has a part of the bytes.
        public func write(_ bytes: RawSpan, isLast: Bool = false, until deadline: Deadline = .none) async throws(StreamFailure) {
            if Task.isCancelled { throw .session(.cancelled) }
            var offset = 0
            while true {
                let (count, turn) = core.send { core -> (Int?, UInt) in
                    guard core.client.isSending(id) else { return (nil, 0) }
                    let rest = bytes.extracting(droppingFirst: offset), count = core.client.write(rest, to: id, isLast: isLast)
                    // (More than there's room for: others may be about to write too, and full packets are better than soon ones.)
                    if count < rest.byteCount { core.lastFlush = now() }
                    return (count, core.turnCount)
                }
                guard let count else { throw core.writingFailure(of: id) }
                offset += count
                if offset == bytes.byteCount {
                    if isLast { isWritten.store(true, ordering: .relaxed) }
                    return
                }
                hasWaited.store(true, ordering: .relaxed)
                try await core.waitToWrite(id, since: turn, until: deadline)
            }
        }

        /// Sends text.
        public func write(_ text: String, isLast: Bool = false, until deadline: Deadline = .none) async throws(StreamFailure) {
            try await write(text.utf8Span.span.bytes, isLast: isLast, until: deadline)
        }

        /// Ends this end's half: the server sees the end after what was written.
        public func finish() {
            core.send { core in
                // (One that was reset or stopped still has that to forget.)
                if core.client.isSending(id) { isWritten.store(true, ordering: .relaxed) }
                core.client.finish(id)
                core.wakeWriter(of: id)
            }
        }

        /// Gives up sending, telling the server's application why: what it hasn't got yet it may never get.
        public func reset(code: UInt32 = 0) {
            core.send { [id] core in
                core.client.reset(id, code: code)
                core.wakeWriter(of: id)
            }
        }

        // MARK: Reading

        /// Reads what has come, or waits for something.
        ///
        /// - Parameter body: Gets the next bytes where they lie, and says how many of them it's done with, at least one. It mustn't use the session: it has the session's lock.
        /// - Returns: What `body` did; `nil` at the stream's end.
        public func read(until deadline: Deadline = .none, _ body: (RawSpan) -> Int) async throws(StreamFailure) -> Int? {
            if isRead.load(ordering: .relaxed) { return nil }
            if Task.isCancelled { throw .session(.cancelled) }
            while true {
                if isDrained.load(ordering: .relaxed) {
                    hasWaited.store(true, ordering: .relaxed)
                    try await core.waitToRead(id, until: deadline)
                }
                let (count, isOver) = core.withLock { core in
                    let count = core.client.read(from: id, body), isWorthReading = core.client.isWorthReading(id)
                    isDrained.store(!isWorthReading, ordering: .relaxed)
                    // The end is seen by the read that finds nothing before it: done here, and the next one needs no lock.
                    if count > 0, isWorthReading, core.client.readableByteCount(of: id) == 0, core.waiting[id]?.reset == nil, core.client.failure == nil {
                        core.client.read(from: id) { _ in 0 }
                        if core.client.isOver(id) {
                            core.waiting[id]?.reader = Sleepers()
                            isRead.store(true, ordering: .relaxed)
                        }
                    }
                    // (Room for more is worth a packet: nobody else would send it.)
                    if count > 0, core.client.hasLimitsToSend { core.flush() }
                    return (count, count == 0 && (core.client.isOver(id) || core.client.failure != nil))
                }
                if count > 0 { return count }
                if isOver {
                    if let failure = core.readingFailure(of: id) { throw failure }
                    if isStopped.load(ordering: .relaxed) { throw .ended }
                    isRead.store(true, ordering: .relaxed)
                    return nil
                }
            }
        }

        /// The next bytes, as many as have come, up to a limit; `nil` at the stream's end.
        public func read(upTo byteCount: Int = 65536, until deadline: Deadline = .none) async throws(StreamFailure) -> [UInt8]? {
            var bytes: [UInt8] = []
            let count = try await read(until: deadline) { source in
                let count = Swift.min(source.byteCount, Swift.max(1, byteCount))
                bytes = [UInt8](copying: source.extracting(first: count))
                return count
            }
            return count == nil ? nil : bytes
        }

        /// All that comes until the stream's end.
        ///
        /// - Parameters:
        ///   - limit: When more than that comes, the rest is stopped, and this throws ``StreamFailure/tooLong``.
        ///   - deadline: By when the end must have come. What had come before isn't given.
        public func readToEnd(atMost limit: Int = .max, until deadline: Deadline = .none) async throws(StreamFailure) -> [UInt8] {
            var bytes: [UInt8] = []
            while try await read(until: deadline, { bytes.append(copying: $0); return $0.byteCount }) != nil {
                guard bytes.count <= limit else {
                    stop()
                    throw .tooLong
                }
            }
            return bytes
        }

        /// Asks the server to stop sending, telling its application why, and drops what came: a read throws ``StreamFailure/ended`` from then on, unless the end was read before.
        public func stop(code: UInt32 = 0) {
            core.send { core in
                guard !core.client.isOver(id) else { return }
                isStopped.store(true, ordering: .relaxed)
                core.client.stop(id, code: code)
                core.wakeReader(of: id)
            }
        }
    }
}

extension AsyncWebTransport.Stream: AsyncSequence {
    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let stream: AsyncWebTransport.Stream

        public mutating func next() async throws(AsyncWebTransport.StreamFailure) -> [UInt8]? { try await stream.read() }
        public mutating func next(isolation _: isolated any Actor?) async throws(AsyncWebTransport.StreamFailure) -> [UInt8]? { try await stream.read() }
    }

    /// The bytes that come, in the pieces they come in.
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(stream: self) }
}

// MARK: - What tasks share

/// A task that waits.
@safe private struct Sleeper: Sendable {
    // Unsafe: it must be resumed, and only once. Safe: whoever takes a sleeper out of the list it's in wakes it, and nobody else has it.
    private let continuation: UnsafeContinuation<Void, Never>

    init(_ continuation: UnsafeContinuation<Void, Never>) { unsafe self.continuation = continuation }
    func wake() { unsafe continuation.resume() }
}

/// Tasks that wait for one thing. Being woken is no answer: each looks again.
private struct Sleepers {
    // (Nearly always there's one.)
    private var first: Sleeper?
    private var others: [Sleeper] = []

    mutating func append(_ sleeper: Sleeper) {
        if first == nil { first = sleeper } else { others.append(sleeper) }
    }

    var count: Int { (first == nil ? 0 : 1) + others.count }

    mutating func move(to woken: inout [Sleeper]) {
        guard let sleeper = first else { return }
        woken.append(sleeper)
        first = nil
        if !others.isEmpty {
            woken += others
            others.removeAll(keepingCapacity: true)
        }
    }
}

/// A session with its lock, which the handles keep.
///
/// What comes is taken in turns (``turn(_:)``), by whoever is there, one at a time:
/// - the thread that waits for all sockets, which has the least to do for it: nobody else has to be woken but those it's for;
/// - whoever has the lock when that thread comes with something: it doesn't wait for a session, as others' are waiting for it. They take a turn once they're done;
/// - when much comes, a task of the session's own, so that many sessions get many cores.
private final class Core: @unchecked Sendable {
    // (`@unchecked`: everything that changes is only used with the lock. Not in a `Mutex`: a turn begins where the lock is taken and ends in another function.)
    struct StreamSleepers {
        var reader = Sleepers(), writer = Sleepers()
        /// The codes the server gave a stream up with.
        var reset: UInt32??, stopped: UInt32??
    }

    /// What a task may wait for, beside a stream.
    enum Event: Int, CaseIterable { case datagram, datagramRoom, stream, streamRoom, draining, closed }

    private let lock = ThreadLock()
    private let readiness: SocketReadiness
    /// Whether somebody is to take a turn: set before looking whether the lock is free, and looked at after letting go of it, so that one of the two sees the other.
    private let isTurnDue = Atomic(false)
    /// Whether the session's task takes the turns now, and where it waits otherwise. (The task keeps the session, and ends with it.)
    private let isDriving = Atomic(false)
    private var driver: Sleeper?, isDriverCalled = false
    /// How many tasks are about to send, or doing it: the last of those that do so at once sends for all.
    private let senders = Atomic(0)

    var client: WebTransportClient
    /// The server's streams that nobody has taken yet.
    private(set) var accepted: [WebTransportStreamID] = []
    var isDraining: Bool
    /// How often events have come. An event tells of a change since somebody last tried in vain, once, and another may have used it up before they're asleep: whoever
    /// tries takes this with the lock, and only goes to sleep if it's the same then, or else tries again. (Not whether what they want is there: that would miss both.)
    private(set) var turnCount: UInt = 0
    /// Those who wait, by ``Event``.
    private var sleepers = [Sleepers](repeating: Sleepers(), count: Event.allCases.count)
    var waiting: [WebTransportStreamID: StreamSleepers] = [:]
    /// Those woken, until the lock is let go of.
    private var woken: [Sleeper] = []
    /// When there's a turn though nothing came.
    private(set) var armed: UInt64 = 0
    /// The first time that one of those who wait has given; `.max` while none has.
    private var firstDeadline = UInt64.max
    /// When something was last sent right away, and whether a turn will send what was written since.
    var lastFlush: UInt64 = 0
    private var isFlushAwaited = false
    /// Whether anybody but a turn has sent something since the last one.
    private var isUsed = false
    /// The stream opened last, while nothing was sent since: the server doesn't know of it.
    private var unsaid: WebTransportStreamID?
    /// By when the server must have got that the session is closed.
    private var closeDeadline: UInt64?
    /// Whether everybody was told that the session is over.
    private var isOver = false

    init(_ client: consuming WebTransportClient) throws(WebTransportFailure) {
        let holder = CoreHolder(), onCall: @Sendable (SocketReadiness.Call) -> Void = { _ in holder.core?.turnIfFree() }, line = client.transport.line
        // (Of a socket that others have, too, its line says when something came.)
        guard let readiness = line == nil ? SocketReadiness(client.transport.descriptor, onCall: onCall) : SocketReadiness(onCall: onCall) else {
            throw .transfer(.unwatchable(errno))
        }
        guard line?.wait(telling: { readiness.tell() }) ?? true else {
            let error = errno
            readiness.end()
            throw .transfer(.unwatchable(error))
        }
        self.readiness = readiness
        isDraining = client.isDraining
        self.client = client
        self.client.sendsAtEnds = false
        self.client.releaseMemory()
        holder.core = self
    }

    @inline(__always)
    func withLock<Value, Failure: Error>(_ body: (Core) throws(Failure) -> Value) throws(Failure) -> Value {
        lock.lock()
        defer { unlock() }
        return try body(self)
    }

    /// Lets go of the lock, and takes the turn that came in the meantime.
    @inline(__always)
    private func unlock() {
        // (What a call has caused itself, no socket tells of: news for others, or the session's end.)
        if client.hasNews || !woken.isEmpty || client.failure != nil && !isOver { isTurnDue.store(true, ordering: .relaxed) }
        lock.unlock()
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if isTurnDue.load(ordering: .relaxed) { takeTurns() }
    }

    var failure: WebTransportFailure? { withLock { $0.client.failure } }
    /// Why nothing can be sent any more: also while the session is being closed.
    var endReason: WebTransportFailure { withLock { $0.client.failure ?? $0.client.closingReason } ?? .cut }

    /// The next of the server's streams. That makes room for another of them.
    func takeAccepted() -> WebTransportStreamID? {
        guard !accepted.isEmpty else { return nil }
        let id = accepted.removeFirst()
        client.didTake(id)
        if client.hasLimitsToSend { flush() }
        return id
    }

    /// Does something that leaves something to send, and sends it, unless somebody else is about to.
    @discardableResult @inline(__always)
    func send<Value>(_ body: (Core) -> Value) -> Value {
        senders.add(1, ordering: .relaxed)
        lock.lock()
        defer { unlock() }
        let value = body(self)
        if senders.subtract(1, ordering: .relaxed).newValue == 0 { flushSoon() }
        return value
    }

    /// Sends right away what was written after a while without any, and what's written again and again within microseconds together: a system call for each would take
    /// longer than all else. Then the thread that waits for all does it, which is there in a few microseconds, and until then others add theirs.
    private func flushSoon() {
        guard !isFlushAwaited else { return }
        let time = now()
        if time &- lastFlush >= Self.pause {
            lastFlush = time
            return flush()
        }
        isFlushAwaited = true
        readiness.call(at: 0)
    }

    /// Sends what there is to send, as far as the network allows.
    func flush() {
        guard client.failure == nil else { return }
        try? client.flush()
        if client.isBlocked { readiness.watchWriting() }
        (isUsed, unsaid) = (true, nil)
        // (Only for what comes a good while before the next turn that's asked for: ``turn(_:)``.)
        let time = client.wakeTime
        if time &+ Self.slack < armed {
            armed = time
            readiness.call(at: time)
        }
    }

    /// Has what isn't worth a packet of its own sent with the next, if there's one soon: that a stream was opened, or that more of them are wanted. It goes in a while, or when
    /// somebody waits to read the stream, who wrote nothing to it.
    func flushLater(_ stream: WebTransportStreamID?) {
        unsaid = stream
        let time = now() &+ Self.interval
        if time < armed {
            armed = time
            readiness.call(at: time)
        }
    }

    /// How long after one send the next is sent right away too, in nanoseconds: longer than a system call takes, and shorter than any trip to a server and back.
    private static let pause: UInt64 = 25_000
    /// How much later than it's asked for a timer may go off, in nanoseconds.
    private static let slack: UInt64 = 1_000_000
    /// How long until the next turn at most while the session is in use: no longer than QUIC's shortest timer after a packet is sent (25 ms, and a round trip or
    /// more), so that sending needn't ask for one.
    private static let interval: UInt64 = 25_000_000

    // MARK: Turns

    /// - Parameter isOnSharedThread: Whether the tasks run on the thread that waits for all sockets: then the session's own does too, which would only be in their way on another.
    func start(isOnSharedThread: Bool) {
        Task(executorPreference: isOnSharedThread ? SocketReadiness.executor : nil) { [self] in
            var woken: [Sleeper] = []
            while await waitToDrive() {
                while true {
                    lock.lock()
                    let hasMore = turn(&woken)
                    guard hasMore else { break }
                    // (Those it has woken have their turn before its next, on a thread that's theirs too.)
                    if isOnSharedThread { await Task.yield() }
                }
                isDriving.store(false, ordering: .relaxed)
                atomicMemoryFence(ordering: .sequentiallyConsistent)
                if isTurnDue.load(ordering: .relaxed) { takeTurns() }
            }
        }
        turnIfFree()
    }

    /// The task's wait until there's much to do.
    ///
    /// - Returns: `false` once the session is over.
    private func waitToDrive() async -> Bool {
        // Unsafe: it must be resumed, once. Safe: it's kept in one place, and taken from there to be woken, or it's woken here.
        await unsafe withUnsafeContinuation { continuation in
            let sleeper = unsafe Sleeper(continuation)
            lock.lock()
            let isKept = !isDriverCalled && client.failure == nil
            if isKept { driver = sleeper }
            isDriverCalled = false
            unlock()
            if !isKept { sleeper.wake() }
        }
        return failure == nil
    }

    /// Something came, or the time has: takes a turn, or has whoever has the lock do it.
    private func turnIfFree() {
        isTurnDue.store(true, ordering: .relaxed)
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        takeTurns()
    }

    @inline(never)
    private func takeTurns() {
        var woken: [Sleeper] = []
        while isTurnDue.load(ordering: .relaxed), !isDriving.load(ordering: .relaxed), lock.lockIfFree() {
            // (It may have been called between the two looks: then the turns are its own, and this one would take from it what it was called for.)
            if isDriving.load(ordering: .relaxed) { return lock.unlock() }
            // (Much to do: the task goes on.)
            if turn(&woken) { return }
            atomicMemoryFence(ordering: .sequentiallyConsistent)
        }
    }

    /// Takes all that has come, answers it, and wakes those it's for.
    ///
    /// - Precondition: The caller has the lock, and hasn't afterwards.
    /// - Returns: Whether there's more, which the session's task is called for. It takes the turns until there isn't.
    private func turn(_ woken: inout [Sleeper]) -> Bool {
        isTurnDue.store(false, ordering: .relaxed)
        // Whatever comes from here on is told. (The first answer may be of what's taken now.)
        if !readiness.watchReading() { _ = readiness.watchReading() }
        if isFlushAwaited { (isFlushAwaited, lastFlush) = (false, now()) }
        let wasUsed = isUsed
        var hasMore = client.failure == nil && client.receiveNow()
        dispatch()
        // (All of them, and each looks at its own: those whose time hasn't come say again when it does.)
        if firstDeadline != .max, now() >= firstDeadline {
            firstDeadline = .max
            wakeAll()
        }
        if client.failure == nil { flush() }
        if let closeDeadline, client.failure == nil, client.isCloseDelivered || now() >= closeDeadline { client.end(client.closingReason!) }
        if client.failure != nil {
            (hasMore, isOver) = (false, true)
            wakeAll()
            readiness.end()
        } else if hasMore {
            isDriving.store(true, ordering: .relaxed)
            isDriverCalled = driver == nil
        } else {
            var next = client.wakeTime
            if let closeDeadline { next = min(next, closeDeadline) }
            if wasUsed { next = min(next, now() &+ Self.interval) }
            next = min(next, firstDeadline)
            (armed, isUsed) = (next, false)
            readiness.call(at: next)
            // (If it was called, this was its turn.)
            isDriverCalled = false
        }
        if hasMore || client.failure != nil, let driver {
            self.driver = nil
            self.woken.append(driver)
        }
        swap(&woken, &self.woken)
        lock.unlock()
        // (After the lock: they'd wait for it at once.)
        for sleeper in woken {
            sleeper.wake()
        }
        woken.removeAll(keepingCapacity: true)
        return hasMore
    }

    private func wake(_ event: Event) { sleepers[event.rawValue].move(to: &woken) }

    private func dispatch() {
        while let event = client.nextEvent() {
            turnCount &+= 1
            switch event {
            case .datagrams: wake(.datagram)
            case .datagramsWritable: wake(.datagramRoom)
            case .streamsAvailable: wake(.streamRoom)
            case let .streamOpened(id):
                client.willKeep(id)
                accepted.append(id)
                wake(.stream)
            case let .readable(id): waiting[id]?.reader.move(to: &woken)
            case let .writable(id): waiting[id]?.writer.move(to: &woken)
            case let .reset(id, code):
                waiting[id, default: StreamSleepers()].reset = .some(code)
                waiting[id]?.reader.move(to: &woken)
            case let .stopped(id, code):
                waiting[id, default: StreamSleepers()].stopped = .some(code)
                waiting[id]?.writer.move(to: &woken)
            case .draining:
                isDraining = true
                wake(.draining)
            }
        }
    }

    /// What a stream's own task waits for won't come, by this end's doing: it's woken when the lock is let go of.
    func wakeReader(of id: WebTransportStreamID) { waiting[id]?.reader.move(to: &woken) }
    func wakeWriter(of id: WebTransportStreamID) { waiting[id]?.writer.move(to: &woken) }

    private func wakeAll() {
        for event in Event.allCases {
            wake(event)
        }
        for id in waiting.keys {
            waiting[id]?.reader.move(to: &woken)
            waiting[id]?.writer.move(to: &woken)
        }
    }

    var sleeperCount: Int { sleepers.reduce(0) { $0 + $1.count } + waiting.values.reduce(0) { $0 + $1.reader.count + $1.writer.count } }

    // MARK: Waiting

    /// Waits until what was missing may be there, or the session is over: the caller looks which, as something may have come right before its end.
    ///
    /// - Parameter turn: ``turnCount`` when the caller saw that it's missing.
    /// - Throws: ``WebTransportFailure/cancelled``; ``WebTransportFailure/timedOut`` when `deadline` is past and nothing has changed.
    func wait(for event: Event, since turn: UInt, until deadline: Deadline = .none) async throws(WebTransportFailure) {
        guard mayWait(until: deadline, unless: { $0.turnCount != turn }) else { throw .timedOut }
        await park(until: deadline, unless: { $0.turnCount != turn }) { self.sleepers[event.rawValue].append($0) } onCancel: { [self] in
            let woken = withLock { core in
                var woken: [Sleeper] = []
                core.sleepers[event.rawValue].move(to: &woken)
                return woken
            }
            for sleeper in woken { sleeper.wake() }
        }
        if Task.isCancelled { throw .cancelled }
    }

    /// The same for room for a stream's bytes.
    func waitToWrite(_ id: WebTransportStreamID, since turn: UInt, until deadline: Deadline) async throws(AsyncWebTransport.StreamFailure) {
        try await wait(for: id, isReading: false, until: deadline) { $0.turnCount != turn }
    }

    /// The same for what comes on a stream. (One task reads: what's there is there until it does.)
    func waitToRead(_ id: WebTransportStreamID, until deadline: Deadline) async throws(AsyncWebTransport.StreamFailure) {
        try await wait(for: id, isReading: true, until: deadline) { $0.client.isWorthReading(id) }
    }

    private func wait(for id: WebTransportStreamID, isReading: Bool, until deadline: Deadline, unless hasChanged: (Core) -> Bool) async throws(AsyncWebTransport.StreamFailure) {
        guard mayWait(until: deadline, unless: hasChanged) else { throw .session(.timedOut) }
        await park(until: deadline, unless: hasChanged) {
            if isReading { self.waiting[id, default: StreamSleepers()].reader.append($0) } else { self.waiting[id, default: StreamSleepers()].writer.append($0) }
            if self.unsaid == id { self.flush() }
        } onCancel: { [self] in
            let woken = withLock { core in
                var woken: [Sleeper] = []
                if isReading { core.waiting[id]?.reader.move(to: &woken) } else { core.waiting[id]?.writer.move(to: &woken) }
                return woken
            }
            for sleeper in woken { sleeper.wake() }
        }
        if Task.isCancelled { throw .session(.cancelled) }
    }

    /// Whether there's time left, or something to look at whatever the time.
    private func mayWait(until deadline: Deadline, unless hasChanged: (Core) -> Bool) -> Bool {
        deadline.isNone || now() < deadline.time || withLock { $0.client.failure != nil || hasChanged($0) }
    }

    /// - Parameters:
    ///   - deadline: When the task is woken though nothing has changed.
    ///   - hasChanged: Asked with the lock, right before the task sleeps.
    private func park(until deadline: Deadline, unless hasChanged: (Core) -> Bool, _ keep: (Sleeper) -> Void, onCancel: @escaping @Sendable () -> Void) async {
        await withTaskCancellationHandler {
            // Unsafe: it must be resumed, once. Safe: it's in a list, from which it's taken to be woken, or it's woken here.
            await unsafe withUnsafeContinuation { continuation in
                let sleeper = unsafe Sleeper(continuation)
                let isKept = withLock { core in
                    // (Asked with the lock: a cancellation before this finds an empty list, and one after it this.)
                    if Task.isCancelled || core.client.failure != nil || hasChanged(core) { return false }
                    keep(sleeper)
                    if !deadline.isNone { core.expect(deadline.time) }
                    return true
                }
                if !isKept { sleeper.wake() }
            }
        } onCancel: { onCancel() }
    }

    /// Has a turn at the time one of those who wait has given.
    private func expect(_ time: UInt64) {
        guard time < firstDeadline else { return }
        firstDeadline = time
        guard time < armed else { return }
        armed = time
        readiness.call(at: time)
    }

    // MARK: Ends

    func readingFailure(of id: WebTransportStreamID) -> AsyncWebTransport.StreamFailure? {
        withLock { core in
            if let code = core.waiting[id]?.reset { return .reset(code: code) }
            // (A stream that ended has: what came of it is whole, whatever became of the session.)
            return core.client.isOver(id) ? nil : core.client.failure.map { .session($0) }
        }
    }

    func writingFailure(of id: WebTransportStreamID) -> AsyncWebTransport.StreamFailure {
        withLock { core in
            if let code = core.waiting[id]?.stopped { return .stopped(code: code) }
            return core.client.failure.map { .session($0) } ?? .ended
        }
    }

    func close(code: UInt32, message: String, until deadline: Deadline) {
        send { core in
            guard core.closeDeadline == nil, core.client.beginClosing(code: code, message: message) else { return }
            core.closeDeadline = deadline.time
            // (There's a new time to look at.)
            core.isTurnDue.store(true, ordering: .relaxed)
        }
    }

    /// Nobody uses it any more.
    func abandon() {
        withLock { core in
            guard core.client.failure == nil else { return }
            if core.closeDeadline == nil { _ = core.client.beginClosing(code: 0, message: "") }
            // (What closes the session goes first, then the connection's end.)
            try? core.client.flush()
            core.client.end(.closed(code: 0, message: ""))
        }
    }
}

/// The session as the shared thread sees it, which doesn't keep it.
private final class CoreHolder: @unchecked Sendable {
    // (`@unchecked`: set once, before anybody waits for room.)
    weak var core: Core?
}
