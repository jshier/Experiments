internal import Darwin
internal import Synchronization

/// A call that can take as long as it likes and can't be told to stop (`getaddrinfo`, `open` of a pipe nobody writes to), on a thread of its own: whoever made it
/// waits for ``descriptor`` along with everything else, and leaves it behind when something else comes first.
///
/// ```swift
/// guard let lookup = BlockingCall({ gethostbyname(name) }) else { … }
/// if waitUntilReady(lookup.descriptor, for: Int16(POLLIN), deadline) != 0 { use(lookup.takeResult()!) }
/// ```
///
/// It may go on for long after whoever made it has lost interest: so it has nothing of theirs that isn't `Sendable`.
public final class BlockingCall<Result: Sendable>: Sendable {
    /// Readable once the call has returned. It's this value's, and goes with it.
    public let descriptor: Int32
    private let result = Mutex<Result?>(nil)

    /// Starts `work`.
    ///
    /// - Returns: `nil` when the process can't have another thread or pipe.
    public init?(_ work: @escaping @Sendable () -> Result) {
        // (A child that had the writing end would keep the reading one from ever ending.)
        let ends = Descriptors.openPipe(), writer = ends?.writer ?? -1
        descriptor = ends?.reader ?? -1
        guard ends != nil else { return nil }
        // (The thread keeps this value for as long as it runs. Somebody waits for it: behind work that nobody waits for, it would keep them on a busy machine.)
        guard startDetachedThread(quality: QOS_CLASS_USER_INITIATED, { [self] in
            let value = work()
            result.withLock { $0 = value }
            close(writer)
        }) else {
            close(writer)
            return nil
        }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// What it returned, once: `nil` before it has, which ``descriptor`` tells of, and after somebody took it.
    public func takeResult() -> Result? { result.withLock { $0.take() } }
}
