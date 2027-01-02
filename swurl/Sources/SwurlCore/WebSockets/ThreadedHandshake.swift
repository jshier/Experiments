internal import BytesSockets
internal import Darwin
internal import Synchronization

/// Runs `make` on a thread of its own, for a task: names, addresses, and TLS are asked for by calls that wait, and a task's threads aren't there for that.
///
/// When the task is cancelled it goes on with `cancelled` at once. `make` is told by its ``HandshakeAbort``, and what it still makes is let go.
///
/// - Parameters:
///   - cancelled: What's thrown when the task is cancelled.
///   - noThread: What's thrown if there's no thread to be had.
func connectOnThread<Made: Sendable, Failure: Error>(
    cancelled: Failure, noThread: Failure, _ make: @escaping @Sendable (HandshakeAbort) throws(Failure) -> Made
) async throws(Failure) -> Made {
    let connecting = Connecting<Made, Failure>(), abort = HandshakeAbort()
    await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            connecting.begin(continuation)
            let isStarted = startDetachedThread(quality: QOS_CLASS_USER_INITIATED) {
                do throws(Failure) { try connecting.end(.success(make(abort))) } catch { connecting.end(.failure(error)) }
            }
            if !isStarted { connecting.end(.failure(noThread)) }
        }
    } onCancel: {
        connecting.end(.failure(cancelled))
        abort.abort()
    }
    return try connecting.takeResult().get()
}

/// Ends the making of a connection from another thread.
///
/// While addresses are tried, whoever tries them polls ``pollEntry`` along with their sockets, which stay its own. Once there's a connection, which is waited for in
/// many places, it's shut down instead: ``begin(_:)``. Only the system's looking up of a name can't be ended.
package final class HandshakeAbort: @unchecked Sendable {
    // (`@unchecked`: all is used with the lock. Not in a `Mutex`: the connection is shared with who makes it and goes on using it, which is what this is for; here it's only kept and shut down.)
    private let lock = ThreadLock()
    private var hasAborted = false
    /// A pipe, made when it's first polled, whose writing end ``abort()`` closes.
    private var readingEnd: Int32 = -1, writingEnd: Int32 = -1
    /// Kept while it may be aborted: its descriptor is no other's until then.
    private var connection: Connection?
    /// Woken when it's aborted.
    private var waker: EventQueue.Waker?

    package init() {}

    deinit {
        if readingEnd >= 0 { close(readingEnd) }
        if writingEnd >= 0 { close(writingEnd) }
    }

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasAborted
    }

    /// For `poll`: it has news once this is aborted. (Without a descriptor to be had, `poll` passes over it.)
    var pollEntry: pollfd {
        lock.lock()
        defer { lock.unlock() }
        if readingEnd < 0 {
            if let ends = Descriptors.openPipe() { (readingEnd, writingEnd) = ends }
            // (Aborted since the caller last asked: that's news too.)
            if hasAborted { tell() }
        }
        return pollfd(fd: readingEnd, events: Int16(POLLIN), revents: 0)
    }

    /// From here on ``abort()`` shuts the connection down, which ends every wait for it.
    ///
    /// - Returns: `false` if it's aborted already.
    func begin(_ connection: Connection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.connection = connection
        return !hasAborted
    }

    /// From here on ``abort()`` wakes the client that `waker` is of, whose supply asks ``isAborted``: at once if it's aborted already.
    func begin(waking waker: EventQueue.Waker) {
        lock.lock()
        defer { lock.unlock() }
        self.waker = waker
        if hasAborted { waker.wake() }
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        (connection, waker) = (nil, nil)
    }

    /// Has the handshake fail, now or once it begins.
    package func abort() {
        lock.lock()
        defer { lock.unlock() }
        hasAborted = true
        connection?.shutDown()
        waker?.wake()
        tell()
    }

    /// (A byte, not only the end: a child process made in the meantime may have a copy of the writing end.)
    private func tell() {
        guard writingEnd >= 0 else { return }
        var byte: UInt8 = 0
        // Unsafe: `write` reads a byte. Safe: it's told that it's one.
        _ = unsafe write(writingEnd, &byte, 1)
        close(writingEnd)
        writingEnd = -1
    }
}

/// A connection being made: whoever ends it first, the thread or a cancellation.
private final class Connecting<Made: Sendable, Failure: Error>: Sendable {
    private enum State {
        /// `over` once the task has the result: it isn't kept here then, nor by whoever calls ``end(_:)``. (The thread may go on a while after the task
        /// does, and what the task lets go of in the meantime, a session, ends with its last reference.)
        case idle, waiting(CheckedContinuation<Void, Never>), ended(Result<Made, Failure>), over
    }

    private let state = Mutex(State.idle)

    func begin(_ continuation: CheckedContinuation<Void, Never>) {
        let hasEnded = state.withLock { state in
            if case .ended = state { return true }
            state = .waiting(continuation)
            return false
        }
        if hasEnded { continuation.resume() }
    }

    func end(_ result: consuming Result<Made, Failure>) {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            switch state {
            case .idle: state = .ended(copy result)
            case let .waiting(continuation):
                state = .ended(copy result)
                return continuation
            case .ended, .over: break
            }
            return nil
        }
        // (Let go of first: the task may be done with it before this thread goes on.)
        _ = consume result
        continuation?.resume()
    }

    /// Once the task has been resumed. (Through the lock, not with the continuation: a task that's resumed before it has suspended goes on without anything that
    /// ThreadSanitizer sees, which then took the thread's writes and the task's reads for a race.)
    func takeResult() -> Result<Made, Failure> {
        state.withLock { state in
            guard case let .ended(result) = state else { preconditionFailure("Resumed without a result") }
            state = .over
            return result
        }
    }
}
