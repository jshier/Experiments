import BytesAsync
import Darwin
import Dispatch
import Synchronization

/// What a writer lends a lane for one job (a pointer into its buffers or its path): the writer waits for the job, so the
/// memory stays valid and nothing else uses it until the job returns.
@unsafe
struct Lent<Value>: @unchecked Sendable {
    // Unchecked: used by the lane only while the writer that made it waits for the job (the queue and the job's
    // continuation order the two).
    let value: Value

    init(_ value: Value) {
        unsafe self.value = value
    }
}

/// A writer's scratch (``WriterCore``) where a file system lane can reach it: the writer hands it to a lane's job and
/// waits, so one thread at a time uses it.
final class WriterScratch: @unchecked Sendable {
    // Unchecked: `core` is used by the writer, or by a lane running a job the writer submitted and waits for (the
    // lane's queue and the job's continuation order the two); never by both at once.
    var core: WriterCore

    init(_ core: consuming WriterCore) {
        self.core = core
    }
}

/// The extraction's file system calls, off the cooperative pool: a writer hands a lane its work and the lane runs it at
/// once, on a dispatch thread, while the writer goes on (or waits for the result).
///
/// Writers are tasks on Swift's cooperative pool, which they share with the source's decoders: a writer resumed to make
/// its files (a permit handed to it) waited for a pool thread first, and with the cores busy decoding and compressing
/// that wait left the file system idle. A lane is a drain of this queue on a global dispatch queue's thread (a pool of
/// its own, which grows while its threads block in the kernel), at the quality of service of the task that started it.
/// Work submitted starts a lane while fewer than the extraction's file system width run; a lane ends when the queue is
/// empty. An extraction makes no thread: dispatch's are reused (a thread of the extraction's own made a one-file
/// extraction 40% slower), and its first jobs run on the caller (``inlineJobs``).
///
/// Each lane has a ``WriterCore`` of its own (its path buffer, which work names files from), kept for the next lane
/// when it ends. Work never waits for anything but the file system.
@safe
final class FileSystemLanes: @unchecked Sendable {
    // Unchecked: `state` is a `Mutex`; the rest is immutable.
    typealias Work = @Sendable (inout WriterCore) -> Void

    private struct State: ~Copyable {
        var jobs: WaiterQueue<Work>
        /// Lanes running.
        var running = 0
        /// The cores of lanes that ended, for the next ones.
        var cores: [WriterScratch] = []
        /// Jobs left to run on the caller instead (``inlineJobs``).
        var inlineLeft = FileSystemLanes.inlineJobs
        var closed = false
    }

    private let state: Mutex<State>
    private let destination: Destination
    /// The most lanes running at once.
    let count: Int

    /// Lanes for files in `destination`, at most `count` running at once.
    init(count: Int, destination: Destination) {
        self.count = max(1, count)
        self.destination = destination
        state = Mutex(State(jobs: WaiterQueue(capacity: 16)))
    }

    /// Runs `work` on a lane (starting one if fewer than `count` run).
    func submit(_ work: @escaping Work) {
        var work = work
        #if DEBUG
        // The submitting task's injected faults and descriptor audit go with its work: a task-local isn't a lane's.
        if let faults = SyscallFaults.current {
            let inner = work
            work = { core in faults.run { inner(&core) } }
        }
        if let scope = DescriptorAudit.scope {
            let inner = work
            work = { core in DescriptorAudit.$scope.withValue(scope) { inner(&core) } }
        }
        #endif
        let start = state.withLock { state -> (Bool, WriterScratch?) in
            precondition(!state.closed, "file system lane work submitted after the lanes closed")
            state.jobs.append(work)
            guard state.running < count else { return (false, nil) }
            state.running += 1
            return (true, state.cores.popLast())
        }
        guard start.0 else { return }
        let scratch = start.1 ?? WriterScratch(WriterCore(destination, stagingCapacity: 1))
        DispatchQueue.global(qos: Self.currentQualityOfService).async { [self] in drain(scratch) }
    }

    /// A lane: runs jobs until the queue is empty, then keeps its core for the next lane.
    private func drain(_ scratch: WriterScratch) {
        while let work = state.withLock({ state -> Work? in
            if let work = state.jobs.popFirst() { return work }
            state.running -= 1
            state.cores.append(scratch)
            return nil
        }) {
            work(&scratch.core)
        }
    }

    /// Runs `work` on a lane (with the lane's own core) and waits for it: what it returns, or throws.
    nonisolated(nonsending) func run<R: Sendable>(_ work: @escaping @Sendable (inout WriterCore) throws(DiskError) -> R) async throws(DiskError) -> R {
        if let scratch = takeInline() {
            defer { state.withLock { $0.cores.append(scratch) } }
            return try work(&scratch.core)
        }
        // Unsafe: an unchecked continuation (a checked one allocates its checker per call). Safe: resumed exactly once,
        // by the job, after `work` returns or throws (lanes run every job submitted, and nothing is submitted after
        // `close`: `submit` checks).
        let result: Result<R, DiskError> = await unsafe withUnsafeContinuation { continuation in
            submit { core in
                do throws(DiskError) {
                    try unsafe continuation.resume(returning: .success(work(&core)))
                } catch {
                    unsafe continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }

    /// The first jobs of an extraction run on the caller: a one-file extraction's one job then costs no hop to a lane
    /// and back (3,000 one-file extractions, release: 119–130 µs each through a lane, 101–107 µs with this, 100–104 µs
    /// before the lanes).
    static var inlineJobs: Int { 4 }

    /// A core for a job run on the caller, while the first ``inlineJobs`` last.
    private func takeInline() -> WriterScratch? {
        let taken = state.withLock { state -> (Bool, WriterScratch?) in
            guard state.inlineLeft > 0 else { return (false, nil) }
            state.inlineLeft -= 1
            return (true, state.cores.popLast())
        }
        guard taken.0 else { return nil }
        return taken.1 ?? WriterScratch(WriterCore(destination, stagingCapacity: 1))
    }

    /// Nothing is submitted after this (the lanes running end once the queue is empty).
    func close() {
        state.withLock { $0.closed = true }
    }

    /// The current task's priority as a quality of service (Swift's priorities are QoS classes' values; the thread's
    /// own outside a task).
    private static var currentQualityOfService: DispatchQoS.QoSClass {
        let priority = Task.currentPriority.rawValue
        return if priority > TaskPriority.high.rawValue {
            .userInteractive
        } else if priority >= TaskPriority.high.rawValue {
            .userInitiated
        } else if priority >= TaskPriority.medium.rawValue {
            .default
        } else if priority >= TaskPriority.low.rawValue {
            .utility
        } else {
            .background
        }
    }
}
