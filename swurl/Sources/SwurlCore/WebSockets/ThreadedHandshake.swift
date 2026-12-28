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
    let result: Result<Made, Failure> = await withTaskCancellationHandler {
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
    return try result.get()
}

/// Ends the making of a connection from another thread.
///
/// While addresses are tried, whoever tries them polls ``pollEntry`` along with their sockets, which stay its own. Once there's a connection, which is waited for in
/// many places, its socket is shut down instead: ``begin(_:of:)``. Only the system's looking up of a name can't be ended.
package final class HandshakeAbort: @unchecked Sendable {
    // (`@unchecked`: all is used with the lock, and the owner is only kept.)
    private let lock = ThreadLock()
    private var hasAborted = false
    /// A pipe, made when it's first polled, whose writing end ``abort()`` closes.
    private var readingEnd: Int32 = -1, writingEnd: Int32 = -1
    /// Whoever closes the descriptor, kept while it may be aborted: it's no other's until then.
    private var owner: AnyObject?, descriptor: Int32 = -1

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
            var ends: (reading: Int32, writing: Int32) = (-1, -1)
            // Unsafe: `pipe` writes two descriptors. Safe: the tuple is two of them, next to each other.
            let result = withUnsafeMutableBytes(of: &ends) { unsafe pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }
            if result == 0 {
                (readingEnd, writingEnd) = ends
                SocketOptions.setCloseOnExec(ends.reading)
                SocketOptions.setCloseOnExec(ends.writing)
            }
            // (Aborted since the caller last asked: that's news too.)
            if hasAborted { tell() }
        }
        return pollfd(fd: readingEnd, events: Int16(POLLIN), revents: 0)
    }

    /// From here on ``abort()`` shuts the socket down, which ends every wait for it.
    ///
    /// - Parameter owner: Closes `descriptor` when it goes, and not before.
    /// - Returns: `false` if it's aborted already.
    func begin(_ descriptor: Int32, of owner: AnyObject) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        (self.owner, self.descriptor) = (owner, descriptor)
        return !hasAborted
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        owner = nil
    }

    /// Has the handshake fail, now or once it begins.
    package func abort() {
        lock.lock()
        defer { lock.unlock() }
        hasAborted = true
        if owner != nil { shutdown(descriptor, SHUT_RDWR) }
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
        /// `ended` until the continuation comes, `over` once it has the result: that isn't kept here, nor by whoever calls ``end(_:)``. (The thread
        /// may go on a while after the task does, and what the task lets go of in the meantime, a session, ends with its last reference.)
        case idle, waiting(CheckedContinuation<Result<Made, Failure>, Never>), ended(Result<Made, Failure>), over
    }

    private let state = Mutex(State.idle)

    func begin(_ continuation: CheckedContinuation<Result<Made, Failure>, Never>) {
        let result: Result<Made, Failure>? = state.withLock { state in
            if case let .ended(result) = state {
                state = .over
                return result
            }
            state = .waiting(continuation)
            return nil
        }
        if let result { continuation.resume(returning: result) }
    }

    func end(_ result: consuming Result<Made, Failure>) {
        let continuation: CheckedContinuation<Result<Made, Failure>, Never>? = state.withLock { state in
            switch state {
            case .idle: state = .ended(copy result)
            case let .waiting(continuation):
                state = .over
                return continuation
            case .ended, .over: break
            }
            return nil
        }
        continuation?.resume(returning: consume result)
    }
}
