#if DEBUG
#if canImport(Darwin)
import Darwin
#endif
import Synchronization
#endif

/// Finds file system calls made on the main thread, in debug builds: an app's main thread draws, and a call there waits
/// for a disk or a server (a folder on a share that doesn't answer stops the app).
///
/// Every call Disk makes is noted (``SyscallKind``), and clients note their own with ``note(_:)-(StaticString)``. An app
/// says once, as it launches, what to do with those on the main thread (``report(to:)``: a debugger's warning, a test's
/// failure); a program that doesn't (a command-line tool, whose main thread is its own) hears nothing. In release builds
/// nothing is compiled in.
public enum MainThreadCalls {
    /// Notes that the caller is about to make a file system call that isn't Disk's own (Foundation's, `access`).
    @inlinable
    @inline(__always)
    public static func note(_ call: StaticString) {
        #if DEBUG
        check { "\(call)" }
        #endif
    }

    /// Notes one of Disk's.
    @inline(__always)
    static func note(_ kind: SyscallKind) {
        #if DEBUG
        check { "\(kind)" }
        #endif
    }

    #if DEBUG
    /// What's told of each call: the process's, and a scope's in its place.
    private static let handler = Mutex<(@Sendable (String) -> Void)?>(nil)
    @TaskLocal private static var scoped: (@Sendable (String) -> Void)?

    /// Calls `handler` with the name of each file system call made on the main thread from now on, on that thread before
    /// the call. For the process: set once, by an app as it launches.
    public static func report(to handler: @escaping @Sendable (String) -> Void) {
        Self.handler.withLock { $0 = handler }
    }

    /// Runs `body`, its calls on the main thread (and those of the tasks it starts) reported to `handler` alone.
    public static func reporting<Result>(
        to handler: @escaping @Sendable (String) -> Void, _ body: () async throws -> Result
    ) async rethrows -> Result {
        try await $scoped.withValue(handler) { try await body() }
    }

    @usableFromInline
    static func check(_ call: () -> String) {
        guard isMainThread, let report = scoped ?? handler.withLock({ $0 }) else { return }
        report(call())
    }

    private static var isMainThread: Bool {
        #if canImport(Darwin)
        pthread_main_np() != 0
        #else
        // The apps it's for are Apple's platforms'.
        false
        #endif
    }
    #endif
}
