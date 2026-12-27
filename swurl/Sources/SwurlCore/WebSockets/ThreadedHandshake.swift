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

/// Ends a connection's handshake from another thread.
package final class HandshakeAbort: @unchecked Sendable {
    // (`@unchecked`: all is used with the lock, and the owner is only kept.)
    private let lock = ThreadLock()
    private var isAborted = false
    /// Whoever closes the descriptor, kept while it may be aborted: it's no other's until then.
    private var owner: AnyObject?, descriptor: Int32 = -1

    package init() {}

    /// From here on ``abort()`` shuts the socket down, which ends every wait for it.
    ///
    /// - Parameter owner: Closes `descriptor` when it goes, and not before.
    /// - Returns: `false` if it's aborted already.
    func begin(_ descriptor: Int32, of owner: AnyObject) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        (self.owner, self.descriptor) = (owner, descriptor)
        return !isAborted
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
        isAborted = true
        if owner != nil { shutdown(descriptor, SHUT_RDWR) }
    }
}

/// A connection being made: whoever ends it first, the thread or a cancellation.
private final class Connecting<Made: Sendable, Failure: Error>: Sendable {
    private enum State {
        case idle, waiting(CheckedContinuation<Result<Made, Failure>, Never>), ended(Result<Made, Failure>)
    }

    private let state = Mutex(State.idle)

    func begin(_ continuation: CheckedContinuation<Result<Made, Failure>, Never>) {
        let result: Result<Made, Failure>? = state.withLock { state in
            if case let .ended(result) = state { return result }
            state = .waiting(continuation)
            return nil
        }
        if let result { continuation.resume(returning: result) }
    }

    func end(_ result: Result<Made, Failure>) {
        let continuation: CheckedContinuation<Result<Made, Failure>, Never>? = state.withLock { state in
            switch state {
            case .idle: state = .ended(result)
            case let .waiting(continuation):
                state = .ended(result)
                return continuation
            case .ended: break
            }
            return nil
        }
        continuation?.resume(returning: result)
    }
}
