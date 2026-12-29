public import Bytes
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
/// It's one request's, and can't be sent twice: a redirect that asks for the body again after some of it was sent is an error, and so is a kept connection that turns out to be closed after
/// some of it was taken.
public final class AsyncBody: BodySource {
    /// Why nothing more can be written.
    public enum Failure: Error {
        /// The request is over, or its answer came without all of the body being needed: a refusal, for instance. Its response, or its error, says why.
        case notWanted
        /// The task was cancelled. (The request fails: nobody knows how much of the bytes it has.)
        case cancelled
        /// ``AsyncBody/finish()`` or ``AsyncBody/fail(_:)`` was called.
        case finished
    }

    private struct State: ~Copyable {
        var buffer: ByteBuffer
        var waker: BodyWaker?
        var isFinished = false, isEnded = false
        var failure: any Error?
        /// Tasks that wait for room, first come first.
        var writers: [(number: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var nextNumber = 0

        /// Those that can go on.
        mutating func takeWriters() -> [CheckedContinuation<Void, Never>] {
            guard !writers.isEmpty else { return [] }
            defer { writers = [] }
            return writers.map(\.continuation)
        }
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
            if Task.isCancelled {
                fail(CancellationError())
                throw .cancelled
            }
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
            await withCheckedContinuation { continuation in
                let waits = state.withLock { state in
                    // (Cancelled before this: the handler has found nobody.)
                    guard state.buffer.unreadByteCount >= capacity, !state.isEnded, !state.isFinished, state.failure == nil, !Task.isCancelled else { return false }
                    state.writers.append((number, continuation))
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            let writer = state.withLock { state in state.writers.firstIndex { $0.number == number }.map { state.writers.remove(at: $0).continuation } }
            writer?.resume()
        }
    }

    /// Says that all of it was written.
    public func finish() { end(nil) }

    /// Gives the request up: it fails with `error` (``TransferError/underlying``), and the server never sees a body that looks whole.
    public func fail(_ error: any Error) { end(error) }

    private func end(_ error: any Error?) {
        let (waker, writers) = state.withLock { state -> (BodyWaker?, [CheckedContinuation<Void, Never>]) in
            guard !state.isEnded, !state.isFinished, state.failure == nil else { return (nil, []) }
            if let error { state.failure = error } else { state.isFinished = true }
            return (state.waker, state.takeWriters())
        }
        waker?.wake()
        for writer in writers { writer.resume() }
    }

    // MARK: Being read

    public func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState {
        let (result, writers) = state.withLock { state -> (Result<BodySourceState, BodySourceFailure>, [CheckedContinuation<Void, Never>]) in
            if let failure = state.failure { return (.failure(BodySourceFailure(failure)), []) }
            let count = min(bytes.freeCapacity, state.buffer.unreadByteCount)
            bytes.append(copying: state.buffer.unread.extracting(first: count))
            state.buffer.consume(count)
            let isEmpty = state.buffer.isEmpty
            // (Not for every byte: a writer that's woken has half of the buffer to fill.)
            let writers = state.buffer.unreadByteCount <= capacity / 2 ? state.takeWriters() : []
            return (.success(!isEmpty ? .more : state.isFinished ? .end : .notYet), writers)
        }
        for writer in writers { writer.resume() }
        return try result.get()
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
        let writers = state.withLock { state in
            state.isEnded = true
            state.buffer = ByteBuffer(capacity: 0)
            return state.takeWriters()
        }
        for writer in writers { writer.resume() }
    }
}
