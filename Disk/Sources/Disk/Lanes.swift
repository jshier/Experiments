import Bytes
import BytesAsync
import Dispatch
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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
        /// The nodes' value storage, ``LaneJob/byteCount`` bytes for each of the first `submitters`, made with the first.
        var values: RawStorage?
        /// Nodes made.
        var nodes = 0
        /// Lanes running.
        var running = 0
        /// The cores of lanes that ended, for the next ones (linked through `nextIdle`).
        var idleCores: WriterScratch?
        /// Cores made.
        var cores = 0
        /// Jobs left to run on the caller instead (``inlineJobs``).
        var inlineLeft = FileSystemLanes.inlineJobs
        var closed = false
        /// Whether the lanes are queued in the pool for a slot (at most once).
        var isQueuedForSlot = false
        /// The quality of service of the work that last started a lane or queued for a slot: a lane started from a slot
        /// offer runs at it, not at the releasing thread's (another extraction's lane).
        var quality = DispatchQoS.QoSClass.default
        /// When jobs began waiting for a lane, while they do (counted in the pool's ``VolumeSlots/backlogTime()``).
        var backlogStart: UInt64?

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
    /// The tasks expected to wait on a lane at once: a node's storage for each comes in one allocation.
    private let submitters: Int
    /// Where the first `count` cores' path buffers are: the extraction's writers' come before them.
    private let paths: RawStorage
    private let firstPath: Int
    /// The container's slots, one per lane running, shared with every extraction there.
    let slots: VolumeSlots
    /// When these lanes were made among the container's extractions: an older extraction is offered slots first.
    package let seniority = VolumeSlots.nextSeniority()

    /// Lanes for files in `destination`, at most `count` running at once, each holding one of `slots`.
    /// `submitters` tasks wait on them at once (more may: their nodes' storage is allocated apart).
    /// `paths` has room for `count` path buffers (``WriterCore/pathCapacity`` bytes each) after its first `firstPath`.
    init(count: Int, submitters: Int, destination: Destination, slots: VolumeSlots, paths: RawStorage, from firstPath: Int) {
        self.paths = paths
        self.firstPath = firstPath
        // No wider than the pool: lanes past it would queue the extraction behind itself, handing its slots over to
        // itself every ``handOverJobs`` jobs.
        self.count = max(1, min(count, slots.width))
        self.submitters = max(1, submitters)
        self.destination = destination
        self.slots = slots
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
        } ?? makeJob()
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

    /// A new node, when none is free: out of line, the rare path (once per task waiting on a lane at once).
    @inline(never)
    private func makeJob() -> LaneJob {
        let (storage, index) = state.withLock { state -> (RawStorage, Int) in
            let index = state.nodes
            state.nodes += 1
            guard index < submitters else { return (RawStorage(byteCount: LaneJob.byteCount, alignment: 16), 0) }
            if let values = state.values { return (values, index) }
            let values = RawStorage(byteCount: submitters * LaneJob.byteCount, alignment: 16)
            state.values = values
            return (values, index)
        }
        return LaneJob(storage, at: index * LaneJob.byteCount)
    }

    /// Queues `job` (its call, continuation, and task-locals set), starting a lane if fewer than `count` run and the
    /// container has a slot free; without one, the lanes wait in the pool's queue and start when offered one.
    private func submit(_ job: LaneJob) {
        let starts = state.withLock { state -> DispatchQoS.QoSClass? in
            precondition(!state.closed, "file system lane work submitted after the lanes closed")
            state.append(job)
            guard state.running < count else {
                markBacklog(&state)
                return nil
            }
            // Queued in the pool already: no slot is free (a release frees one only when its queue is empty).
            guard !state.isQueuedForSlot else {
                markBacklog(&state)
                return nil
            }
            // The pool's lock nests inside this one: the failed acquire and joining its queue are one step, so no slot
            // is released between them unseen.
            state.quality = Self.currentQualityOfService
            guard slots.acquireOrEnqueue(self) else {
                state.isQueuedForSlot = true
                markBacklog(&state)
                return nil
            }
            state.running += 1
            return state.quality
        }
        if let starts { startLane(at: starts) }
    }

    /// Jobs now wait for a lane: counted in the container's saturation until the queue empties.
    private func markBacklog(_ state: inout State) {
        guard state.backlogStart == nil else { return }
        state.backlogStart = slots.backlogBegan()
    }

    /// The queue emptied: the backlog, if any, is over.
    private func endBacklog(_ state: inout State) {
        guard let start = state.backlogStart, state.first == nil else { return }
        state.backlogStart = nil
        slots.backlogEnded(startedAt: start)
    }

    /// Starts a lane at `quality` (`running` already counts it, and it holds a slot).
    private func startLane(at quality: DispatchQoS.QoSClass) {
        let queue = DispatchQueue.global(qos: quality)
        #if canImport(Darwin)
        // Unsafe: `dispatch_async_f` with this object, retained, as its context. Safe: the function takes the context
        // back exactly once (`takeRetainedValue`), on the lane's thread; the queue is a global one (never freed).
        unsafe dispatchAsyncF(Unmanaged.passUnretained(queue).toOpaque(), Unmanaged.passRetained(self).toOpaque()) { context in
            // Unsafe: the context passed above. Safe: this object, retained for this call, released here.
            unsafe Unmanaged<FileSystemLanes>.fromOpaque(context!).takeRetainedValue().drain()
        }
        #else
        // Linux: Dispatch's `DispatchQueue` is a Swift object wrapping the C queue, not the queue itself, so it can't be
        // passed to `dispatch_async_f`: a block (2 allocations a lane start, not a job).
        queue.async { self.drain() }
        #endif
    }

    /// A lane: runs jobs until the queue is empty, with a core of the lanes' own (an idle one, or made), which it keeps
    /// for the next lane; then gives its slot back. After ``handOverJobs`` jobs it gives the slot back early if an older
    /// extraction waits for one, and queues these lanes again behind it if jobs are left.
    private func drain() {
        // Another lane may have taken the job this one was started for: then it ends at once.
        let (first, idle) = state.withLock { state -> (LaneJob?, WriterScratch?) in
            guard let job = state.popFirst() else {
                state.running -= 1
                return (nil, nil)
            }
            endBacklog(&state)
            return (job, state.popCore())
        }
        guard var job = first else {
            slots.release()
            return
        }
        let scratch = idle ?? makeCore()
        var jobs = 0
        while true {
            Self.perform(job, core: &scratch.core)
            jobs += 1
            let handsOver = jobs >= Self.handOverJobs && slots.hasWaiter(olderThan: seniority)
            guard let next = state.withLock({ state -> LaneJob? in
                if !handsOver, let next = state.popFirst() {
                    endBacklog(&state)
                    return next
                }
                state.running -= 1
                state.pushCore(scratch)
                // Handing over with jobs left: queued again for a slot, behind the waiters. The release below offers
                // this lane's slot to the oldest of them (these lanes again, if the others were served meanwhile), so
                // the queue never holds a waiter while a slot is free.
                if state.first != nil {
                    slots.noteHandOver()
                    if !state.isQueuedForSlot {
                        slots.enqueue(self)
                        state.isQueuedForSlot = true
                    }
                }
                return nil
            }) else {
                slots.release()
                return
            }
            job = next
        }
    }

    /// Jobs a lane runs before it gives its slot to an older extraction waiting for one.
    static var handOverJobs: Int { 64 }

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
        let index = state.withLock { state -> Int in
            state.cores += 1
            return state.cores - 1
        }
        // (More than `count` when jobs run on their callers beside the lanes: with a path buffer of their own.)
        guard index < count else { return WriterScratch(WriterCore(destination, stagingCapacity: 1)) }
        // Unsafe: a path buffer's pointer to the core's initializer, which keeps it. Safe: `pathCapacity` bytes within `paths` (at most
        // `count` after the first `firstPath`: `init`), this core's alone (its index is taken once), and the core keeps `paths`.
        return unsafe WriterScratch(WriterCore(
            destination, stagingCapacity: 1, path: paths.base + (firstPath + index) * WriterCore.pathCapacity, in: paths
        ))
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
}

/// libdispatch's `dispatch_async_f(queue, context, function)`, which Swift's Dispatch marks unavailable ("Use
/// DispatchQueue.async"): a function and a context, where `DispatchQueue.async` copies a block for every call (2
/// allocations a lane start). Declared as `<dispatch/queue.h>` does: a queue (an object pointer), a context, and a
/// function of the context (`dispatch_function_t`); called directly, the C calling convention (`@_extern(c)`).
#if canImport(Darwin)
@_extern(c, "dispatch_async_f")
private func dispatchAsyncF(
    _ queue: UnsafeMutableRawPointer, _ context: UnsafeMutableRawPointer?, _ work: @convention(c) (UnsafeMutableRawPointer?) -> Void
)
#endif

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

    /// Bytes of storage a node needs: a multiple of 16.
    static var byteCount: Int { valueCapacity + resultCapacity }

    /// Holds `values`: shared by the lanes' nodes, each its own part.
    private let storage: RawStorage
    /// The call's storage, then the result's, aligned to 16 bytes.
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

    /// A node whose call and result go in the ``byteCount`` bytes at `offset` in `storage`, a multiple of 16, which are
    /// this node's alone.
    init(_ storage: RawStorage, at offset: Int) {
        self.storage = storage
        // Unsafe: a pointer into the storage, kept. Safe: within it (the caller's contract), and the node keeps it
        // allocated; typed memory only while a call or a result is in it (every call is moved out by its lane, every
        // result by its submitter, before the node is freed).
        unsafe values = storage.base + offset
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

extension FileSystemLanes: SlotWaiter {
    /// A slot from the container's pool: a lane starts with it if jobs wait and fewer than `count` lanes run.
    /// Declined otherwise: the lanes running take the jobs left (and hand their slots over, queuing these again, while
    /// others wait).
    package func slotOffered() -> Bool {
        let takes = state.withLock { state -> DispatchQoS.QoSClass? in
            state.isQueuedForSlot = false
            guard state.first != nil, state.running < count else { return nil }
            state.running += 1
            return state.quality
        }
        guard let takes else { return false }
        startLane(at: takes)
        return true
    }
}
