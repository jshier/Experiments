public import Dispatch

// The two ways BytesAsync moves synchronous work off the calling task's executor:
//
// - `@concurrent` functions (`concurrently()`, `ConcurrentTransform`): the work runs on Swift's global concurrent
//   executor, in the calling task. Structured: it inherits the task's priority and task-locals, and a caller that is
//   already on the global executor (any nonisolated task) doesn't change threads at all. The default.
// - A Dispatch queue (`offloaded(to:)`; BytesCompressionAsync's `compressAll(_:into:on:)`,
//   `decompressAll(_:into:on:)`): the calling task suspends and the work runs on the queue; two thread switches per
//   call, whatever the caller. Kept for callers that must keep long work off the cooperative pool's threads (or on a
//   queue of their own QoS), and for the parallel codecs' `concurrentPerform` form, which Dispatch runs on its own
//   worker threads.
//
// Neither can stop a synchronous stage midway: cancellation is seen between calls, by the caller's loop.

/// Runs `work` on the global concurrent executor, in the calling task: off the caller's actor, if it has one,
/// and without a thread switch if it hasn't.
///
/// - Parameter work: The synchronous work. Non-escaping: no allocation.
/// - Returns: What `work` returns.
@concurrent
func perform<T: Sendable>(_ work: @Sendable () -> T) async -> T {
    work()
}

/// Runs `work` on `queue`, suspending the calling task until it returns.
///
/// The one Dispatch hop BytesAsync's queue forms share (and BytesCompressionAsync's, the parallel codecs': public for
/// that package). `work` runs exactly once, and the calling task resumes only after it has returned, so `work` may use
/// memory the caller lends for the call.
///
/// - Parameters:
///   - queue: Where `work` runs.
///   - work: The synchronous work.
/// - Returns: What `work` returns.
@export(implementation)
public nonisolated(nonsending) func perform<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> T) async -> T {
    // Unsafe: an unchecked continuation (a checked one allocates its checker per call). Safe: resumed exactly once,
    // by the block, after `work` returns.
    await unsafe withUnsafeContinuation { continuation in
        queue.async { unsafe continuation.resume(returning: work()) }
    }
}

/// Runs `operation` in the calling task at `priority` or higher, and returns its result: for work that must run at
/// least at a priority of its own whatever the caller's, such as a command-line tool's main task (which runs at the
/// default priority, not user-initiated) or a GUI app that may be in the background (where its work would run at
/// background QoS, on the efficiency cores).
///
/// ```swift
/// func run() async throws {
///     try await withPriority(.userInitiated) { try await command.work() }
/// }
/// ```
///
/// A caller below `priority` is escalated to it, for the rest of its life: escalation is never undone. Child tasks
/// `operation` starts, and the jobs it runs after its first suspension, run at the raised priority. A caller already at
/// `priority` or above runs `operation` as it is: this never lowers a priority. Being the calling task, `operation`
/// keeps its cancellation, task-locals, and task executor preference; its error type passes through.
///
/// - Parameters:
///   - priority: The least priority to run at.
///   - operation: The work.
/// - Returns: What `operation` returns.
/// - Throws: What `operation` throws.
@export(implementation)
public nonisolated(nonsending) func withPriority<T, E: Error>(
    _ priority: TaskPriority, operation: nonisolated(nonsending) () async throws(E) -> T
) async throws(E) -> T {
    // The calling task escalated (SE-0462), not a task started at `priority`. A task group's child can't be raised
    // above its parent: `addTask(priority: .userInitiated)` under a command-line tool's `.medium` main task reported a
    // base priority of `.userInitiated` but ran at `.medium`, its threads at default QoS (Unwrap/RESULTS.md,
    // 2026-12-11, "priority"). An unstructured `Task(priority:)` did run at it, but lost the caller's task executor
    // preference and needed its cancellation forwarded.
    if Task.currentPriority < priority {
        // Unsafe: the current task's handle, used only inside the closure (never stored). Safe: escalating the task
        // running this code, which is alive for the call.
        unsafe withUnsafeCurrentTask { task in unsafe task?.escalatePriority(to: priority) }
    }
    return try await operation()
}
