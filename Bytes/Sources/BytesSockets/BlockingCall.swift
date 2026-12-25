internal import Darwin

/// A call that can take as long as it likes and can't be told to stop (`getaddrinfo`, `open` of a pipe nobody writes to), on a thread of its own: whoever made it
/// waits for ``descriptor`` along with everything else, and leaves it behind when something else comes first.
///
/// ```swift
/// guard let lookup = BlockingCall({ gethostbyname(name) }) else { … }
/// if waitUntilReady(lookup.descriptor, for: Int16(POLLIN), deadline) != 0 { use(lookup.result!) }
/// ```
public final class BlockingCall<Result>: @unchecked Sendable {
    /// Readable once the call has returned. It's this value's, and goes with it.
    public let descriptor: Int32
    private let work: () -> Result
    /// What it returned; `nil` until ``descriptor`` is readable.
    ///
    /// The thread writes it before it closes the pipe's other end, and it may be read only after a wait has seen that: the pipe orders them (hence `@unchecked`; a
    /// `Mutex` would load another library on every launch).
    public private(set) var result: Result?

    /// Starts `work`.
    ///
    /// - Returns: `nil` when the process can't have another thread or pipe.
    public init?(_ work: @escaping () -> Result) {
        var ends: (Int32, Int32) = (-1, -1)
        // Unsafe: `pipe` writes two descriptors. Safe: a pair of `Int32` is that array.
        _ = withUnsafeMutableBytes(of: &ends) { unsafe pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }
        let writer = ends.1
        descriptor = ends.0
        self.work = work
        guard writer >= 0 else { return nil }
        // (The thread keeps this value for as long as it runs.)
        guard startDetachedThread({ [self] in
            result = self.work()
            close(writer)
        }) else {
            close(writer)
            return nil
        }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }
}
