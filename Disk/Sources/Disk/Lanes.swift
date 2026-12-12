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
    // lane's queue and the job's continuation order the two); never by both at once. `nextIdle` only under the lanes'
    // lock, while the scratch is a lane's that ended.
    var core: WriterCore
    /// The next idle lane core (``FileSystemLanes``' list of them).
    fileprivate var nextIdle: WriterScratch?

    init(_ core: consuming WriterCore) {
        self.core = core
    }
}

/// The extraction's file system calls, off the cooperative pool: a writer hands a lane its work and the lane runs it at
/// once, on a dispatch thread, while the writer waits for the result.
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
///
/// Nothing is allocated per job (``run(_:_:)``): a job is a ``LaneJob`` node from the lanes' own list, reused, holding
/// the submitter's values and a body that captures nothing, and a lane is started with `dispatch_async_f` (no block).
/// Closures cost 3 allocations a job (the submitter's captures, the wrapper resuming it, and a reabstraction box in a
/// generic queue), and `DispatchQueue.async` 2 a lane start.
@safe
final class FileSystemLanes: @unchecked Sendable {
    // Unchecked: `state` is a `Mutex`; the rest is immutable. Jobs and cores in the state's lists are reached only under
    // its lock.

    private struct State: ~Copyable {
        /// Jobs submitted and not yet taken by a lane, oldest first (linked through ``LaneJob/next``).
        var first: LaneJob?
        var last: LaneJob?
        /// Nodes not in use (linked through ``LaneJob/next``).
        var free: LaneJob?
        /// Lanes running.
        var running = 0
        /// The cores of lanes that ended, for the next ones (linked through `nextIdle`).
        var idleCores: WriterScratch?
        /// Jobs left to run on the caller instead (``inlineJobs``).
        var inlineLeft = FileSystemLanes.inlineJobs
        var closed = false

        /// Takes the oldest job, or `nil`.
        mutating func popFirst() -> LaneJob? {
            guard let job = first else { return nil }
            first = job.next.take()
            if first == nil { last = nil }
            return job
        }

        mutating func append(_ job: LaneJob) {
            if let last { last.next = job } else { first = job }
            last = job
        }

        mutating func popCore() -> WriterScratch? {
            guard let core = idleCores else { return nil }
            idleCores = core.nextIdle.take()
            return core
        }

        mutating func pushCore(_ core: WriterScratch) {
            core.nextIdle = idleCores
            idleCores = core
        }
    }

    private let state: Mutex<State>
    private let destination: Destination
    /// The most lanes running at once.
    let count: Int

    /// Lanes for files in `destination`, at most `count` running at once.
    init(count: Int, destination: Destination) {
        self.count = max(1, count)
        self.destination = destination
        state = Mutex(State())
    }

    /// Runs `body` with `values` on a lane (with the lane's own core), and waits for it: what it returns, or throws.
    ///
    /// `body` must capture nothing (a closure literal whose every input comes in `values`): it's stored with the values
    /// in a reused node, with no allocation, where a capturing closure would allocate its context for every job.
    /// `values` and the result are copied into the node, which holds ``LaneJob/valueCapacity`` and
    /// ``LaneJob/resultCapacity`` bytes.
    nonisolated(nonsending) func run<Values: Sendable, R: Sendable>(
        _ values: Values, _ body: @escaping @Sendable (Values, inout WriterCore) throws(DiskError) -> R
    ) async throws(DiskError) -> R {
        // First, so a call that only ever runs inline (an extraction's first jobs) is checked too; constant once
        // specialized.
        LaneJob.check(LaneCall<Values, R>.self, result: R.self)
        if let scratch = takeInline() {
            defer { state.withLock { $0.pushCore(scratch) } }
            return try body(values, &scratch.core)
        }
        let job = state.withLock { state in
            if let job = state.free {
                state.free = job.next.take()
                return job
            }
            return nil
        } ?? LaneJob.make()
        // Unsafe: initializes the node's value storage with the call. Safe: the node is this task's alone until it's
        // queued below (taken from the free list, or new); its storage is uninitialized (a lane moved the last call out),
        // and holds the call (`check`).
        unsafe job.values.initializeMemory(as: LaneCall<Values, R>.self, to: LaneCall(values: values, body: body))
        job.call = LaneCall<Values, R>.self
        #if DEBUG
        // The submitting task's injected faults and descriptor audit go with its work: a task-local isn't a lane's.
        job.faults = SyscallFaults.current
        job.scope = DescriptorAudit.scope
        #endif
        // Unsafe: an unchecked continuation (a checked one allocates its checker per call). Safe: resumed exactly once,
        // by the lane that runs the job (lanes run every job submitted, and nothing is submitted after `close`:
        // `submit` checks).
        await unsafe withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
            unsafe job.continuation = continuation
            submit(job)
        }
        // Unsafe: moves the result out of the node. Safe: the lane initialized it (`LaneCall.run`) before resuming this
        // task, and touches the node no more; it's a `Result<R, DiskError>` (this call's type).
        let result = unsafe job.result.assumingMemoryBound(to: Result<R, DiskError>.self).move()
        state.withLock { state in
            job.next = state.free
            state.free = job
        }
        return try result.get()
    }

    /// Queues `job` (its call, continuation, and task-locals set), starting a lane if fewer than `count` run.
    private func submit(_ job: LaneJob) {
        let starts = state.withLock { state -> Bool in
            precondition(!state.closed, "file system lane work submitted after the lanes closed")
            state.append(job)
            guard state.running < count else { return false }
            state.running += 1
            return true
        }
        guard starts else { return }
        let queue = DispatchQueue.global(qos: Self.currentQualityOfService)
        guard let asyncFunction = unsafe Self.asyncFunction else {
            queue.async { [self] in drain() }
            return
        }
        // Unsafe: `dispatch_async_f` with this object, retained, as its context. Safe: the function takes the context
        // back exactly once (`takeRetainedValue`), on the lane's thread; the queue is a global one (never freed).
        unsafe asyncFunction(Unmanaged.passUnretained(queue).toOpaque(), Unmanaged.passRetained(self).toOpaque()) { context in
            // Unsafe: the context passed above. Safe: this object, retained for this call, released here.
            unsafe Unmanaged<FileSystemLanes>.fromOpaque(context!).takeRetainedValue().drain()
        }
    }

    /// A lane: runs jobs until the queue is empty, with a core of the lanes' own (an idle one, or made), which it keeps
    /// for the next lane.
    private func drain() {
        // Another lane may have taken the job this one was started for: then it ends at once.
        let (first, idle) = state.withLock { state -> (LaneJob?, WriterScratch?) in
            guard let job = state.popFirst() else {
                state.running -= 1
                return (nil, nil)
            }
            return (job, state.popCore())
        }
        guard var job = first else { return }
        let scratch = idle ?? makeCore()
        while true {
            Self.perform(job, core: &scratch.core)
            guard let next = state.withLock({ state -> LaneJob? in
                if let next = state.popFirst() { return next }
                state.running -= 1
                state.pushCore(scratch)
                return nil
            }) else { return }
            job = next
        }
    }

    /// Runs a job: its call, with its submitter's task-locals in debug builds; then clears the node and resumes the
    /// submitter, after which it touches the node no more (the submitter takes the result and frees it).
    private static func perform(_ job: LaneJob, core: inout WriterCore) {
        let call = job.call.take()!
        // Unsafe: takes the continuation. Safe: set by the submitter before it queued the job, taken once, here.
        let continuation = unsafe job.continuation.take()!
        #if DEBUG
        let faults = job.faults.take(), scope = job.scope.take()
        DescriptorAudit.$scope.withValue(scope) {
            SyscallFaults.$current.withValue(faults) {
                // Unsafe: the node's storage to its call. Safe: `run` initialized it with a call of this type.
                unsafe call.run(job.values, result: job.result, core: &core)
            }
        }
        #else
        // Unsafe: the node's storage to its call. Safe: `run` initialized it with a call of this type.
        unsafe call.run(job.values, result: job.result, core: &core)
        #endif
        unsafe continuation.resume()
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
            return (true, state.popCore())
        }
        guard taken.0 else { return nil }
        return taken.1 ?? makeCore()
    }

    /// A lane's core, when no idle one is left: out of line, the rare path (once per lane running at once).
    @inline(never)
    private func makeCore() -> WriterScratch {
        WriterScratch(WriterCore(destination, stagingCapacity: 1))
    }

    /// Nothing is submitted after this (the lanes running end once the queue is empty).
    func close() {
        state.withLock { $0.closed = true }
    }

    /// The current task's priority as a quality of service (Swift's priorities are QoS classes' values; the thread's
    /// own outside a task). Also ``Removal/wait()``'s.
    static var currentQualityOfService: DispatchQoS.QoSClass {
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

    /// `dispatch_async_f(queue, context, function)`.
    private typealias AsyncFunction = @convention(c) (
        UnsafeMutableRawPointer, UnsafeMutableRawPointer?, @convention(c) (UnsafeMutableRawPointer?) -> Void
    ) -> Void

    /// libdispatch's `dispatch_async_f`, which Swift's Dispatch marks unavailable ("Use DispatchQueue.async"): a
    /// function and a context, where `DispatchQueue.async` copies a block for every call (2 allocations a lane start).
    /// Looked up once; `nil` (never, on Darwin) falls back to `async`.
    private static let asyncFunction: AsyncFunction? = unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -2), "dispatch_async_f").map {
        // Unsafe: the symbol's address as the function's C type. Safe: `dispatch_async_f`'s declaration in
        // `<dispatch/queue.h>`, a queue (an object pointer), a context, and a function of the context.
        unsafe unsafeBitCast($0, to: AsyncFunction.self)
    }
}

/// One job for a file system lane, reused: the submitter's call (its values and a body that captures nothing), its
/// result, and the continuation the lane resumes. The submitter takes a node from the lanes' free list (or makes one:
/// at most one per task waiting on a lane at once), the lane runs it and clears it, and the submitter moves the result
/// out and gives it back.
@safe
final class LaneJob: @unchecked Sendable {
    // Unchecked: the submitter's from the free list until it queues the node; the lane's that takes it until it resumes
    // the continuation; the submitter's again until it frees it. The lanes' lock and the continuation order the three.

    /// Bytes for a call's values and body (``LaneCall``).
    static var valueCapacity: Int { 160 }
    /// Bytes for a call's result (`Result<R, DiskError>`).
    static var resultCapacity: Int { 64 }

    /// The call's storage, then the result's: one allocation, aligned to 16 bytes.
    let values: UnsafeMutableRawPointer
    /// The call's type (which moves it out and runs it), while it's queued.
    var call: any LaneCallable.Type?
    var continuation: UnsafeContinuation<Void, Never>?
    /// The next job in the queue, or the next free node.
    var next: LaneJob?
    #if DEBUG
    var faults: SyscallFaults?
    var scope: DescriptorAudit.Scope?
    #endif

    /// A new node, when none is free: out of line, the rare path (once per task waiting on a lane at once).
    @inline(never)
    static func make() -> LaneJob {
        LaneJob()
    }

    private init() {
        // Unsafe: a raw allocation. Safe: owned by the node, freed in `deinit`; typed memory only while a call or a
        // result is in it.
        unsafe values = .allocate(byteCount: Self.valueCapacity + Self.resultCapacity, alignment: 16)
    }

    deinit {
        // Unsafe: frees the storage. Safe: `init`'s allocation; nothing is in it (every call is moved out by its lane,
        // every result by its submitter, before the node is freed).
        unsafe values.deallocate()
    }

    /// Where the result goes.
    var result: UnsafeMutableRawPointer {
        // Unsafe: a pointer into the storage. Safe: `resultCapacity` bytes after the values', within the allocation.
        unsafe values + Self.valueCapacity
    }

    /// Checks that a call of type `call` and its result fit a node (sizes known at compile time: folded away).
    @inline(__always)
    static func check<Call, R>(_ call: Call.Type, result: R.Type) {
        precondition(
            MemoryLayout<Call>.size <= valueCapacity && MemoryLayout<Call>.alignment <= 16
                && MemoryLayout<Result<R, DiskError>>.size <= resultCapacity && MemoryLayout<Result<R, DiskError>>.alignment <= 16,
            "a file system lane's call larger than its node"
        )
    }
}

/// A call's type, which runs one from a node's storage.
protocol LaneCallable {
    /// Moves the call out of `values`, runs it with `core`, and initializes `result` with what it returned or threw.
    static func run(_ values: UnsafeMutableRawPointer, result: UnsafeMutableRawPointer, core: inout WriterCore)
}

/// A job's values and its body, as a lane runs them.
struct LaneCall<Values: Sendable, R: Sendable>: LaneCallable {
    let values: Values
    let body: @Sendable (Values, inout WriterCore) throws(DiskError) -> R

    static func run(_ values: UnsafeMutableRawPointer, result: UnsafeMutableRawPointer, core: inout WriterCore) {
        // Unsafe: moves the call out. Safe: `FileSystemLanes.run` initialized `values` with a call of this type, once.
        let call = unsafe values.assumingMemoryBound(to: Self.self).move()
        let outcome: Result<R, DiskError>
        do throws(DiskError) {
            outcome = try .success(call.body(call.values, &core))
        } catch {
            outcome = .failure(error)
        }
        // Unsafe: initializes the result. Safe: `resultCapacity` bytes, uninitialized (the last result was moved out),
        // which hold it (`LaneJob.check`).
        unsafe result.initializeMemory(as: Result<R, DiskError>.self, to: outcome)
    }
}
