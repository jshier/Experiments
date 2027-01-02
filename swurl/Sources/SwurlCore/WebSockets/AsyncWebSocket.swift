internal import Bytes
public import BytesSockets
internal import BytesSocketsAsync
internal import Darwin
internal import Synchronization
public import WebSocket
internal import WebSocketDeflate

/// A WebSocket to a server, for tasks.
///
/// ```swift
/// let socket = try await AsyncWebSocket.connect(to: "wss://example.com/feed")
/// try await socket.send("hello")
/// for try await message in socket { print(message.text) }
/// ```
///
/// Whichever task calls does the work itself: a message is framed and sent before ``send(_:as:until:)`` returns, without another thread, and received by the task that waits for
/// it. Tasks that wait take no thread. Any number of them may send and receive at once; each message goes to one.
///
/// Pings are answered, and the server's Close is seen, only while somebody receives.
public final class AsyncWebSocket: @unchecked Sendable {
    // (`@unchecked`: `state` is only used with the lock. Not in a `Mutex`: what a message is given to runs with the lock, and is told apart by its thread.)
    /// From this much waiting for the server on, whoever sends waits too.
    private static let highWater = 1 << 20

    private struct State: ~Copyable {
        var client: WebSocketClient
        /// The connection is of no more use, for this reason.
        var failure: WebSocketFailure?
        /// All that had come was read, as far as is known.
        var isDrained = false
        /// Those that wait for something to come, or are about to.
        var waitingReceiverCount = 0
        /// Whether somebody waits for less to be queued.
        var hasWaitingSenders = false
        /// Whether the shared thread was asked to look at the memory.
        var isRestAwaited = false
        /// Whether the shared thread was asked to look at what comes over HTTP/3.
        var isLookAwaited = false
        /// Who's to be woken once the lock is let go of.
        var wakes: Wakes = []
    }

    private struct Wakes: OptionSet {
        let rawValue: UInt8
        static var receivers: Self { Self(rawValue: 1) }
        static var senders: Self { Self(rawValue: 2) }
        /// Everybody, for good.
        static var end: Self { Self(rawValue: 4) }
    }

    private struct DueCalls: OptionSet {
        let rawValue: UInt8
        static var ready: Self { Self(rawValue: 1) }
        static var time: Self { Self(rawValue: 2) }
    }

    /// How long what comes over HTTP/3 may wait to be acknowledged while nobody receives, in nanoseconds: less than the 25 ms that QUIC allows by default.
    private static let lookDelay: UInt64 = 10_000_000

    /// The most receives in a row without a message, before others have their turn.
    private static let maximumFruitlessCount = 100

    private let lock = ThreadLock()
    private var state: State
    private let readiness: SocketReadiness
    /// The thread that a message is given to its closure on, for that long: whoever calls from there has the lock already.
    private let givingThread = Atomic<UInt>(0)
    /// What the shared thread came with (``DueCalls``), for whoever has the lock: it doesn't wait for one WebSocket, whose closure may take its time with a message, as all
    /// others wait for it. Set before looking whether the lock is free, and looked at after letting go of it, so that one of the two sees the other.
    private let dueCalls = Atomic<UInt8>(0)
    /// What the server agreed to.
    public let response: WebSocketUpgradeResponse

    /// Connects, and does the handshake.
    ///
    /// - Parameters:
    ///   - url: A `ws:` or `wss:` URL.
    ///   - deadline: By when it must be done.
    /// - Throws: ``WebSocketFailure``; ``WebSocketFailure/cancelled`` as soon as the task is.
    public static func connect(to url: String, _ options: WebSocketClientOptions = WebSocketClientOptions(), until deadline: Deadline = .none) async throws(WebSocketFailure) -> AsyncWebSocket {
        let noThread = WebSocketFailure.transfer(.noThread)
        return try await connectOnThread(cancelled: .cancelled, noThread: noThread) { abort throws(WebSocketFailure) in
            try AsyncWebSocket(WebSocketClient(url, options, by: Client(context: options.context), until: deadline, abort: abort))
        }
    }

    /// Takes a client over that calls that wait were made with.
    ///
    /// - Throws: ``WebSocketFailure/transfer(_:)`` if the process has no descriptor or no thread left to wait with.
    public init(_ client: consuming WebSocketClient) throws(WebSocketFailure) {
        let descriptor = client.transport.descriptor
        response = client.response
        client.transport.sendFlags = 0
        client.transport.makeNonblocking()
        let holder = WeakHolder()
        guard let readiness = SocketReadiness(descriptor, onCall: { holder.socket?.act(on: $0) }) else {
            throw .transfer(.unwatchable(errno))
        }
        self.readiness = readiness
        state = State(client: client)
        holder.socket = self
        withState { state in
            awaitTime(state)
            awaitArrival(&state)
            // (What the handshake needed is the next one's: a WebSocket may be silent for long, and there may be many.)
            state.client.transport.releaseMemory()
        }
    }

    deinit { readiness.end() }

    /// - Precondition: Not called from the closure that's given a message, which has the lock.
    @inline(__always)
    private func withState<Value, Failure: Error>(_ body: (inout State) throws(Failure) -> Value) throws(Failure) -> Value {
        precondition(!isGivingHere, "A WebSocket is used from the closure it gives a message to, which has to return first")
        lock.lock()
        // (When `body` throws, too.)
        defer {
            unlock()
            atomicMemoryFence(ordering: .sequentiallyConsistent)
            if dueCalls.load(ordering: .relaxed) != 0 { takeDueCalls() }
        }
        return try body(&state)
    }

    /// Lets go of the lock, and wakes those who are to be. (After it: a task may go on at once, or its cancellation handler need what the resuming has.)
    @inline(__always)
    private func unlock() {
        let wakes = state.wakes
        state.wakes = []
        lock.unlock()
        if !wakes.isEmpty { wake(wakes) }
    }

    @inline(never)
    private func wake(_ wakes: Wakes) {
        if wakes.contains(.end) { return readiness.end() }
        if wakes.contains(.receivers) { readiness.wake() }
        if wakes.contains(.senders) { readiness.wakeSenders() }
    }

    /// Whether the caller is in a closure that's given a message.
    @inline(__always)
    private var isGivingHere: Bool { givingThread.load(ordering: .relaxed) == Self.currentThread }

    // (Unsafe: a thread as a number. Safe: it's only compared.)
    @inline(__always)
    private static var currentThread: UInt { unsafe UInt(bitPattern: pthread_self()) }

    /// The connection is of no more use: whoever waits is told.
    private func fail(_ state: inout State, _ failure: WebSocketFailure) {
        guard state.failure == nil else { return }
        state.failure = failure
        state.wakes.insert(.end)
    }

    // MARK: - Sending

    /// Sends a message.
    ///
    /// It returns when the system has it; or, if the server doesn't take messages as fast as they're sent, once less than a megabyte waits for it, which then goes by itself.
    /// - Parameter payload: The message: text must be UTF-8.
    /// - Throws: ``WebSocketFailure``. After ``WebSocketFailure/timedOut`` the message is still going; after ``WebSocketFailure/cancelled`` too, unless the task was cancelled
    ///   before: then nothing was sent. (`withTaskCancellationShield` is for a last word.)
    public func send(_ payload: RawSpan, as kind: WebSocketMessageKind, until deadline: Deadline = .none) async throws(WebSocketFailure) {
        if Task.isCancelled { throw .cancelled }
        try await waitUntilTaken(since: withState { state throws(WebSocketFailure) in
            if let failure = state.failure { throw failure }
            try state.client.queue(payload, as: kind)
            try push(&state)
            return Self.turnToWait(&state, readiness)
        }, until: deadline)
    }

    /// Waits until there isn't too much queued.
    private func waitUntilTaken(since turn: UInt?, until deadline: Deadline) async throws(WebSocketFailure) {
        var turn = turn
        while let since = turn {
            try await check(readiness.waitForSending(since: since, until: deadline))
            turn = try withState { state throws(WebSocketFailure) in
                // (What was queued is dropped then.)
                if let failure = state.client.sendingFailure { throw failure }
                let turn = Self.turnToWait(&state, readiness)
                if turn != nil, let failure = state.failure { throw failure }
                return turn
            }
        }
    }

    /// Which turn to wait for, if there's too much queued.
    private static func turnToWait(_ state: inout State, _ readiness: SocketReadiness) -> UInt? {
        guard state.client.socket.outputByteCount > highWater else { return nil }
        state.hasWaitingSenders = true
        return readiness.sendingTurn
    }

    /// Sends a message of text.
    public func send(_ text: String, until deadline: Deadline = .none) async throws(WebSocketFailure) {
        // (Contiguous, whatever it came from.)
        try await send(text.utf8Span.span.bytes, as: .text, until: deadline)
    }

    /// How long the server took to answer the last ping; `nil` until its answer was seen, which it is while somebody receives. A server that's gone never answers.
    public var roundTrip: Duration? { isGivingHere ? nil : withState { $0.client.roundTrip } }

    /// Sends a ping of at most 125 bytes, as a message is sent. The server's pong is seen while somebody receives, and shows in ``roundTrip``.
    public func sendPing(_ payload: RawSpan = RawSpan(), until deadline: Deadline = .none) async throws(WebSocketFailure) {
        if Task.isCancelled { throw .cancelled }
        try await waitUntilTaken(since: withState { state throws(WebSocketFailure) in
            if let failure = state.failure { throw failure }
            try state.client.queuePing(payload)
            try push(&state)
            return Self.turnToWait(&state, readiness)
        }, until: deadline)
    }

    private func check(_ outcome: SocketReadiness.Outcome) throws(WebSocketFailure) {
        switch outcome {
        case .ready: return
        case .timedOut: throw .timedOut
        case .cancelled:
            // (Another task's, perhaps, which waited too.)
            if Task.isCancelled { throw .cancelled }
        }
    }

    /// Gives the system what's queued, and has the rest sent when there's room.
    private func push(_ state: inout State) throws(WebSocketFailure) {
        do throws(WebSocketFailure) { if try !state.client.pushNow() { try pushLater(&state) } } catch {
            // (Receiving goes on, and finds the end, or what came before it.)
            state.client.giveUpSending(error)
            state.isDrained = false
            if state.waitingReceiverCount > 0 { state.wakes.insert(.receivers) }
            if state.hasWaitingSenders {
                state.hasWaitingSenders = false
                state.wakes.insert(.senders)
            }
            awaitTime(state)
            throw error
        }
        if state.hasWaitingSenders, state.client.socket.outputByteCount <= Self.highWater {
            state.hasWaitingSenders = false
            state.wakes.insert(.senders)
        }
        awaitRest(&state)
        awaitTime(state)
    }

    /// Has the shared thread go on when there's room; or, on a stream of HTTP/2, once the server's window is open. That only comes with what's received, which perhaps nobody
    /// else does.
    private func pushLater(_ state: inout State) throws(WebSocketFailure) {
        repeat {
            guard state.client.isWaitingForWindow else { return readiness.watchWriting() }
            if state.client.transport.isProxyWaiting { readiness.watchWriting() }
            let count = state.client.receiveMeanwhile()
            if count > 0 {
                state.isDrained = false
                if state.waitingReceiverCount > 0 { state.wakes.insert(.receivers) }
            } else if count < 0, errno == EAGAIN {
                // (The socket has room, so that's at once; but others have the lock meanwhile.)
                if state.client.transport.hasUntold { return readiness.watchWriting() }
                if state.client.isWaitingForWindow, readiness.watchReading() { return }
            } else if count == 0 || errno != EINTR { throw .cut }
        } while try !state.client.pushNow()
    }

    /// The shared thread's turn, or that of whoever has the lock.
    private func act(on call: SocketReadiness.Call) {
        dueCalls.bitwiseOr((call == .time ? DueCalls.time : .ready).rawValue, ordering: .relaxed)
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        takeDueCalls()
    }

    /// As the shared thread does once a time has come, for tests.
    package func actOnTime() { act(on: .time) }
    /// Whether it came with something that nobody has done yet, for tests.
    package var hasDueCalls: Bool { dueCalls.load(ordering: .relaxed) != 0 }

    /// Does what the shared thread came with, unless somebody has the lock: they do it once they're done.
    @inline(never)
    private func takeDueCalls() {
        while dueCalls.load(ordering: .relaxed) != 0, lock.lockIfFree() {
            let calls = DueCalls(rawValue: dueCalls.exchange(0, ordering: .relaxed))
            if calls.contains(.ready), state.failure == nil {
                if state.client.hasUnsent { try? push(&state) }
                if state.waitingReceiverCount == 0 { lookLater(&state) }
            }
            if calls.contains(.time) {
                rest(&state, at: now())
                tick(&state)
            }
            unlock()
            atomicMemoryFence(ordering: .sequentiallyConsistent)
        }
    }

    /// Over HTTP/3, has the shared thread do what's to be done when nothing comes: send again what was lost, and say that this end is there.
    @inline(__always)
    private func awaitTime(_ state: borrowing State) { if let tunnel = state.client.transport.http3Tunnel, state.failure == nil { readiness.call(at: tunnel.wakeTime) } }

    /// Has the shared thread look in a moment, unless somebody receives by then: QUIC's server is to hear that its packets came, whether or not anybody wants what's in them.
    @inline(__always)
    private func lookLater(_ state: inout State) {
        guard state.client.transport.http3Tunnel != nil, !state.isLookAwaited, state.failure == nil else { return }
        state.isLookAwaited = true
        readiness.call(at: now() &+ Self.lookDelay)
    }

    /// Has the shared thread told of the next thing that comes, if nobody waits for it.
    private func awaitArrival(_ state: inout State) {
        guard let tunnel = state.client.transport.http3Tunnel, state.failure == nil, state.waitingReceiverCount == 0, tunnel.wakeTime < .max else { return }
        if !readiness.watchReading() { lookLater(&state) }
    }

    private func tick(_ state: inout State) {
        state.isLookAwaited = false
        guard let tunnel = state.client.transport.http3Tunnel, state.failure == nil else { return }
        // (What has come stays where it is, and the server waits, unless somebody receives.)
        if tunnel.tick() {
            state.isDrained = false
            if state.waitingReceiverCount > 0 { state.wakes.insert(.receivers) }
        }
        if state.client.hasUnsent { try? push(&state) } else { awaitTime(state) }
        awaitArrival(&state)
    }

    // MARK: - Memory

    /// The memory it has for messages, in bytes.
    package var messageCapacity: Int { withState { $0.client.messageCapacity } }

    /// As if it were `time`.
    package func rest(at time: UInt64) { withState { rest(&$0, at: time) } }

    private func rest(_ state: inout State, at time: UInt64) {
        state.isRestAwaited = false
        if let next = state.client.rest(at: time) { awaitRest(&state, at: next) }
    }

    /// Has the shared thread look at what messages needed, a while after they came or went.
    @inline(__always)
    private func awaitRest(_ state: inout State) {
        if state.client.largeTime > 0, !state.isRestAwaited { awaitRest(&state, at: state.client.largeTime &+ state.client.restingTime) }
    }

    private func awaitRest(_ state: inout State, at time: UInt64) {
        state.isRestAwaited = true
        readiness.call(at: time)
    }

    // MARK: - Receiving

    /// Waits for the next message, and gives it to `body` where it was received: nothing is copied. While `body` runs, nobody else can use the WebSocket: keep it short. Nor can `body` itself: a call from there ends the program, as it would wait for itself.
    ///
    /// - Returns: What `body` returned, or `nil` once the server has closed (``closeCode``).
    /// - Throws: ``WebSocketFailure``. After ``WebSocketFailure/timedOut`` and ``WebSocketFailure/cancelled`` it can be called again; what has come of a message is kept.
    public func receive<Value>(until deadline: Deadline = .none, _ body: (WebSocketMessage) -> Value) async throws(WebSocketFailure) -> Value? {
        // (Though there may be a message: a server that always has one would keep the task for ever.)
        if Task.isCancelled { throw .cancelled }
        var hasWaited = false
        while true {
            var value: Value?
            let step = try withState { state throws(WebSocketFailure) in
                if hasWaited {
                    state.waitingReceiverCount -= 1
                    // (What woke this task is news, and told once: another that came by meanwhile, without having waited, may have noted that there was nothing.)
                    state.isDrained = false
                }
                let step = try receive(&state) { value = body($0) }
                if step == .wait { state.waitingReceiverCount += 1 } else { lookLater(&state) }
                return step
            }
            hasWaited = step == .wait
            switch step {
            case .message: return value
            case .closed: return nil
            case .wait:
                let outcome = await readiness.waitUntilReadable(until: deadline)
                do throws(WebSocketFailure) { try check(outcome) } catch {
                    withState { state in
                        state.waitingReceiverCount -= 1
                        lookLater(&state)
                    }
                    throw error
                }
            case .again:
                if Task.isCancelled { throw .cancelled }
                if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            }
        }
    }

    /// The next message, as a value of its own; `nil` once the server has closed.
    public func receive(until deadline: Deadline = .none) async throws(WebSocketFailure) -> WebSocketMessage.Owned? {
        try await receive(until: deadline) { $0.owned }
    }

    /// How many turns the shared thread has had over HTTP/3, for tests.
    package var tickCount: Int { withState { $0.client.transport.http3Tunnel?.tickCount ?? 0 } }

    /// How many tasks wait for a message, or are about to: for tests of what wakes them.
    package var waitingReceiverCount: Int { withState { $0.waitingReceiverCount } }

    private enum Step {
        case message, closed, wait
        /// It goes on, but others are to have their turn.
        case again
    }

    private func receive(_ state: inout State, _ body: (WebSocketMessage) -> Void) throws(WebSocketFailure) -> Step {
        var fruitless = 0
        while true {
            switch try give(&state, body) {
            case .message:
                awaitRest(&state)
                wakeOthers(&state)
                return .message
            case .other: continue
            case .closed:
                // (Its answer, or what it did wrong.)
                if state.failure == nil { try? push(&state) }
                wakeOthers(&state)
                if let failure = state.client.socket.failure { throw .violation(failure) }
                return .closed
            case .needsMore:
                if let failure = state.failure { throw failure }
                let count = state.client.received.unreadByteCount
                if state.client.hasUnsent { try? push(&state) }
                // (That may have received something.)
                if state.client.received.unreadByteCount > count { continue }
                if state.isDrained {
                    state.isDrained = false
                    awaitRest(&state)
                    awaitTime(state)
                    return .wait
                }
                fruitless += 1
                if fruitless > Self.maximumFruitlessCount { return .again }
                let isDrained = state.client.receiveNow(), error = errno
                // (What came may be the window that sending waits for.)
                if state.client.transport.tunnel != nil || state.client.transport.http3Tunnel != nil, state.client.hasUnsent { try? push(&state) }
                if let isDrained {
                    state.isDrained = isDrained
                    continue
                }
                if error == EAGAIN {
                    if state.client.received.unreadByteCount > count { continue }
                    awaitRest(&state)
                    awaitTime(state)
                    return state.client.transport.hasUntold ? .again : .wait
                } else if error != EINTR {
                    fail(&state, .cut)
                    throw .cut
                }
            }
        }
    }

    @inline(__always)
    private func give(_ state: inout State, _ body: (WebSocketMessage) -> Void) throws(WebSocketFailure) -> WebSocketClient.Step {
        givingThread.store(Self.currentThread, ordering: .relaxed)
        defer { givingThread.store(0, ordering: .relaxed) }
        return try state.client.step(body)
    }

    /// Tells others that wait of what this one has received and not used: no event does.
    @inline(__always)
    private func wakeOthers(_ state: inout State) {
        if state.waitingReceiverCount > 0, state.client.socket.isClosed || !state.isDrained || !state.client.received.isEmpty { state.wakes.insert(.receivers) }
    }

    // MARK: - Closing

    /// Why the server closed, once it has.
    public var closeCode: WebSocketCloseCode? { withState { $0.client.closeCode } }
    public var closeReason: String { withState { $0.client.closeReason } }

    /// Closes: says so, and waits for the server's answer. Messages that still come are dropped.
    ///
    /// What was sent before goes first. So it waits in a task that was cancelled, too, which is where it's mostly called: until the server has answered, or `deadline`.
    ///
    /// - Parameter deadline: By when the answer must have come. In five seconds, unless it's given.
    public func close(_ code: WebSocketCloseCode = .normal, reason: String = "", until deadline: Deadline? = nil) async {
        let deadline = Deadline.closing(deadline)
        withState { state in
            state.client.socket.close(code, reason: reason.utf8Span.span.bytes)
            if state.failure == nil { try? push(&state) }
        }
        // (By then, whatever the server still has to say.)
        await withTaskCancellationShield { while now() < deadline.time, await (try? receive(until: deadline) { _ in true }) == true {} }
        withState { state in
            guard state.failure == nil else { return }
            fail(&state, .closing)
            // (Whoever keeps this keeps its descriptor; the server needn't wait for that.)
            state.client.transport.http3?.session.finish()
            state.client.transport.socketKeeper = nil
            shutdown(state.client.transport.descriptor, SHUT_RDWR)
        }
    }
}

extension AsyncWebSocket: AsyncSequence {
    public struct AsyncIterator: AsyncIteratorProtocol {
        let socket: AsyncWebSocket

        public mutating func next() async throws(WebSocketFailure) -> WebSocketMessage.Owned? { try await socket.receive() }
        public mutating func next(isolation _: isolated any Actor?) async throws(WebSocketFailure) -> WebSocketMessage.Owned? { try await socket.receive() }
    }

    /// The messages, until the server closes.
    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(socket: self) }
}

/// The socket as the shared thread sees it, which doesn't keep it.
private final class WeakHolder: @unchecked Sendable {
    // (`@unchecked`: set once, before anybody waits for room.)
    weak var socket: AsyncWebSocket?
}
