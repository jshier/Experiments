public import Bytes
internal import BytesWaiting
internal import Synchronization

/// A request's body written by tasks, as fast as the server takes it: what isn't sent yet waits in a buffer, and ``write(_:)`` waits for room there.
///
/// ```swift
/// let body = AsyncBody()
/// options.request.body = .source(body, byteCount: nil)
/// async let response = …
/// for try await piece in pieces { try await body.write(piece.span.bytes) }
/// body.finish()
/// ```
///
/// (A sequence that gives the pieces is a body itself: ``RequestBody/pieces(_:byteCount:)``.)
///
/// It's one request's, and can't be sent twice: a redirect that asks for the body again after some of it was sent is an error, and so is a kept connection that turns out to be closed after
/// some of it was taken.
public final class AsyncBody: BodySource {
    /// Why nothing more can be written.
    public enum Failure: Error, CustomStringConvertible {
        /// The request is over, or its answer came without all of the body being needed: a refusal, for instance. Its response, or its error, says why.
        case notWanted
        /// The task was cancelled. (The request fails: nobody knows how much of the bytes it has.)
        case cancelled
        /// ``AsyncBody/finish()`` or ``AsyncBody/fail(_:)`` was called.
        case finished

        public var description: String {
            switch self {
            case .notWanted: "The request doesn't need its body any more: its response, or its error, says why"
            case .cancelled: "The task that wrote the request's body was cancelled"
            case .finished: "The request's body was ended before"
            }
        }
    }

    private struct State: ~Copyable {
        var buffer: ByteBuffer
        var waker: BodyWaker?
        var isFinished = false, isEnded = false
        var failure: any Error?
        /// Tasks that wait for room, first come first.
        var writers = WaiterQueue<Writer>()
        var nextNumber = 0
    }

    private struct Writer: ~Copyable {
        let number: Int, continuation: Continuation<Void, Never>
    }

    /// What leaves the lock: tasks are resumed without it.
    private struct Woken: ~Copyable {
        var writers = WaiterQueue<Writer>()

        consuming func resume() { while let writer = writers.popFirst() { writer.continuation.resume() } }
    }

    private let state: Mutex<State>
    private let capacity: Int

    /// - Parameter capacity: How many bytes wait to be sent at most.
    public init(capacity: Int = 64 << 10) {
        precondition(capacity > 0, "A body's buffer without room")
        self.capacity = capacity
        state = Mutex(State(buffer: ByteBuffer(capacity: 0)))
    }

    // MARK: Writing

    /// Adds `bytes` to the body, and returns once all of them are in its buffer: before they're sent.
    ///
    /// One task's bytes stay together only if nobody else writes meanwhile.
    public func write(_ bytes: RawSpan) async throws(Failure) {
        var written = 0
        while true {
            // (Though there may be room: with a fast server there always is, and the task would never hear of it.)
            if Task.isCancelled {
                fail(CancellationError())
                throw .cancelled
            }
            let (count, waker, failure) = state.withLock { state -> (Int, BodyWaker?, Failure?) in
                if state.isEnded { return (0, nil, .notWanted) }
                if state.isFinished || state.failure != nil { return (0, nil, .finished) }
                let count = min(capacity &- state.buffer.unreadByteCount, bytes.byteCount &- written)
                guard count > 0 else { return (0, nil, nil) }
                // (Only the first bytes are news: whoever sends them asks on until there are none.)
                let isNews = state.buffer.isEmpty
                // (All of it at once: whoever writes a little now writes more soon.)
                state.buffer.reserveCapacity(capacity)
                state.buffer.append(copying: bytes.extracting(written..<(written &+ count)))
                return (count, isNews ? state.waker : nil, nil)
            }
            if let failure { throw failure }
            waker?.wake()
            written &+= count
            if written == bytes.byteCount { return }
            await waitForRoom()
        }
    }

    /// How many tasks wait for room.
    package var waitingCount: Int { state.withLock { $0.writers.count } }

    /// Until there's room, or it's of no use to wait for it.
    private func waitForRoom() async {
        let number = state.withLock { state in
            state.nextNumber &+= 1
            return state.nextNumber
        }
        await withTaskCancellationHandler {
            await wait(in: state) { state, continuation -> Void? in
                // (Cancelled before this: the handler has found nobody.)
                guard state.buffer.unreadByteCount >= capacity, !state.isEnded, !state.isFinished, state.failure == nil, !Task.isCancelled else { return () }
                state.writers.append(Writer(number: number, continuation: continuation.take()!))
                return nil
            }
        } onCancel: {
            if let writer = state.withLock({ $0.writers.removeFirst { $0.number == number } }) { writer.continuation.resume() }
        }
    }

    /// Says that all of it was written.
    public func finish() { end(nil) }

    /// Gives the request up: it fails with `error` (``TransferError/underlying``), and the server never sees a body that looks whole.
    public func fail(_ error: any Error) { end(error) }

    private func end(_ error: any Error?) {
        var waker: BodyWaker?
        let woken = state.withLock { state in
            guard !state.isEnded, !state.isFinished, state.failure == nil else { return Woken() }
            if let error { state.failure = error } else { state.isFinished = true }
            waker = state.waker
            return Woken(writers: state.writers.removeAll())
        }
        waker?.wake()
        woken.resume()
    }

    // MARK: Being read

    public func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState {
        var result = BodySourceState.notYet
        let woken = try state.withLock { state throws(BodySourceFailure) in
            if let failure = state.failure { throw BodySourceFailure(failure) }
            let count = min(bytes.freeCapacity, state.buffer.unreadByteCount)
            bytes.append(copying: state.buffer.unread.extracting(first: count))
            state.buffer.consume(count)
            result = !state.buffer.isEmpty ? .more : state.isFinished ? .end : .notYet
            // (Not for every byte: a writer that's woken has half of the buffer to fill.)
            return state.buffer.unreadByteCount <= capacity / 2 ? Woken(writers: state.writers.removeAll()) : Woken()
        }
        woken.resume()
        return result
    }

    public func rewind() -> Bool { false }

    public func attach(_ wake: BodyWaker) -> Bool {
        state.withLock { state in
            guard state.waker == nil else { return false }
            state.waker = wake
            return true
        }
    }

    public func didEnd() {
        let woken = state.withLock { state in
            state.isEnded = true
            state.buffer = ByteBuffer(capacity: 0)
            return Woken(writers: state.writers.removeAll())
        }
        woken.resume()
    }
}

// MARK: - From a sequence

public extension RequestBody {
    /// The pieces of a sequence, as it gives them: what a stream of events or another response's body has is sent on without all of it ever being in memory.
    ///
    /// ```swift
    /// options.request.body = .pieces(otherResponse.body)
    /// ```
    ///
    /// A task reads the sequence, as fast as the server takes it. It's started once the request can send something, with the priority of who calls this, and cancelled when the request is over. An
    /// error that the sequence throws is the request's (``TransferError/underlying``). It can't be sent twice: see ``AsyncBody``.
    ///
    /// - Parameter byteCount: How many bytes they have together, if that's known; without it they're sent in chunks.
    static func pieces<Pieces: AsyncSequence & Sendable>(_ pieces: Pieces, byteCount: Int? = nil) -> RequestBody where Pieces.Element == [UInt8] {
        .source(PiecesBody(Task.currentPriority) { body in
            do {
                for try await piece in pieces {
                    do throws(AsyncBody.Failure) { try await body.write(piece.span.bytes) } catch { return }
                }
                body.finish()
            } catch { body.fail(error) }
        }, byteCount: byteCount)
    }
}

/// An ``AsyncBody`` that a task of its own writes.
///
/// (What it writes is a closure's, which knows the sequence: this needn't be generic.)
private final class PiecesBody: BodySource {
    typealias Write = @Sendable (AsyncBody) async -> Void

    private struct State {
        /// Until the task has it.
        var write: Write?
        var task: Task<Void, Never>?
    }

    private let body = AsyncBody(), priority: TaskPriority
    private let state: Mutex<State>

    init(_ priority: TaskPriority, _ write: @escaping Write) {
        self.priority = priority
        state = Mutex(State(write: write))
    }

    func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState {
        // (Not before: a request may be given up before it's made, and the sequence would have been read for nobody.)
        state.withLock { state in
            guard let write = state.write.take() else { return }
            state.task = Task(priority: priority) { [body] in await write(body) }
        }
        return try body.read(into: &bytes)
    }

    func rewind() -> Bool { false }
    func attach(_ wake: BodyWaker) -> Bool { body.attach(wake) }

    func didEnd() {
        body.didEnd()
        let task = state.withLock { state in
            state.write = nil
            return state.task.take()
        }
        task?.cancel()
    }
}
