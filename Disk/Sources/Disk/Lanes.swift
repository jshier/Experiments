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
/// Small files nobody waits for come as **published records** (``PreparedFile``) in their writers' blocks
/// (``PreparedBlock``): lanes make them one at a time, after the jobs somebody waits for, and the writers go on. What may
/// wait is bounded by the blocks (`blockLimit`): past it a writer waits for one to be free (``block(after:)``). That wait
/// ends: a waiting writer has given its block up, the other writers have at most one open each, and there are more blocks
/// than writers, so one is free or has nothing but records in it that lanes make, which wait for nothing but the file
/// system.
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

    /// Records of a block a lane has taken: `count`, one after another from `start`.
    private struct Files {
        var block: PreparedBlock
        var start: Int
        var count: Int
    }

    private struct State: ~Copyable {
        /// Whether the last lane running waits a moment for more before it ends (``lingerTurns``).
        var isLingering = false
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

        // Prepared files, published:
        /// The blocks with records no lane has taken, in the order they got their first (linked through `next`).
        var firstReady: PreparedBlock?
        var lastReady: PreparedBlock?
        /// Waits for a file that may be among the records (``awaitingFile(_:)``): while there are any, lanes take records first.
        var fileWaits = 0
        /// Whether what was taken last, while somebody waited for a file, was prepared files.
        var tookFiles = false
        /// Records published that no lane has taken, and those not made yet.
        var readyFiles = 0
        var unfinishedFiles = 0
        /// Blocks nobody uses, the last used first (linked through `next`).
        var freeBlocks: PreparedBlock?
        /// Blocks made, and the slabs they're in.
        var blocks = 0
        var slabs: PreparedSlab?
        /// Writers waiting for a free block.
        var blockWaiters: WaiterQueue<Continuation<PreparedBlock, Never>>
        /// The extraction, waiting until every record is made.
        var finishWaiter: Continuation<Void, Never>?
        /// Files left to make on their writers instead (``inlineFiles``), and whether one is being made so.
        var inlineFilesLeft = FileSystemLanes.inlineFiles
        var isMakingInline = false

        init(writers: Int) {
            blockWaiters = WaiterQueue(capacity: writers)
        }

        /// Whether anything waits for a lane.
        var hasWork: Bool { first != nil || readyFiles > 0 }

        /// Whether more waits than `lanes` lanes take in the next moment: a job somebody waits for, or several files for each.
        func isBacklogged(lanes: Int) -> Bool { first != nil || readyFiles > 2 * lanes }

        /// Takes the oldest records of the block that has had records ready the longest, or `nil`: one, or where many wait several for a
        /// lane to make one after another, so that it comes back to the lock less often.
        mutating func popFiles(lanes: Int) -> Files? {
            guard let block = firstReady else { return nil }
            let start = block.takeOffset, most = max(1, min(8, readyFiles / (4 * lanes)))
            var count = 0
            repeat {
                block.takeOffset = block.file(at: block.takeOffset).end
                count += 1
            } while count < most && count < block.ready && block.takeOffset - start < 128 << 10
            block.ready -= count
            readyFiles -= count
            if block.ready == 0 {
                firstReady = block.takeNext()
                if firstReady == nil { lastReady = nil }
            }
            return Files(block: block, start: start, count: count)
        }

        mutating func pushFree(_ block: PreparedBlock) {
            block.next = freeBlocks
            freeBlocks = block
        }

        /// A block of a new slab, which holds as many as there are, up to `limit` in all; `nil` at the limit. The others are free, behind every one that's given
        /// back later: memory that has been written to is used first. (Called when none is free. Under the lock: ten times in the largest extraction.)
        mutating func makeBlock(limit: Int) -> PreparedBlock? {
            let count = min(max(1, blocks), limit - blocks, PreparedSlab.maximumCount)
            guard count > 0 else { return nil }
            let slab = PreparedSlab(count: count, next: slabs)
            slabs = slab
            blocks += count
            for index in 1..<max(count, 1) {
                pushFree(slab.block(index))
            }
            return slab.block(0)
        }

        mutating func popFree() -> PreparedBlock? {
            guard let block = freeBlocks else { return nil }
            freeBlocks = block.takeNext()
            block.isOpen = true
            return block
        }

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
    /// Jobs submitted and files published, counted under the lock: a lane that lingers sees one come.
    private let arrivals = Atomic<Int>(0)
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
    /// The most blocks of prepared files (``PreparedBlock``).
    let blockLimit: Int
    /// Tests' observer of a writer that waits for a block (``ExtractionSettings/onBlockWait``).
    private let onBlockWait: (@Sendable () -> Void)?
    /// What makes prepared files: the extraction's context, which owns these lanes and outlives every record published
    /// (``finishFiles()``). Set once, before any writer starts.
    unowned(unsafe) var maker: any PreparedMaking?
    /// When these lanes were made among the container's extractions: an older extraction is offered slots first.
    package let seniority = VolumeSlots.nextSeniority()

    /// Lanes for files in `destination`, at most `count` running at once, each holding one of `slots`.
    /// `submitters` tasks wait on them at once (more may: their nodes' storage is allocated apart).
    /// `paths` has room for `count` path buffers (``WriterCore/pathCapacity`` bytes each) after its first `firstPath`.
    /// Prepared files wait in up to `waitingBytes` of blocks, and at least two blocks more than the submitters.
    init(count: Int, submitters: Int, destination: Destination, slots: VolumeSlots, paths: RawStorage, from firstPath: Int, waitingBytes: Int = 0,
         onBlockWait: (@Sendable () -> Void)? = nil) {
        self.onBlockWait = onBlockWait
        self.paths = paths
        self.firstPath = firstPath
        // No wider than the pool: lanes past it would queue the extraction behind itself, handing its slots over to
        // itself every ``handOverJobs`` jobs.
        self.count = max(1, min(count, slots.width))
        self.submitters = max(1, submitters)
        self.destination = destination
        self.slots = slots
        blockLimit = max(self.submitters + 2, waitingBytes / PreparedBlock.byteCount)
        state = Mutex(State(writers: self.submitters))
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
            arrivals.store(arrivals.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
            // The lane that lingers takes it.
            if state.isLingering {
                state.isLingering = false
                return nil
            }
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

    /// More waits than the lanes take soon: counted in the container's saturation until it doesn't. (Prepared files wait by design, and
    /// a few say nothing: a lane takes the next one in microseconds.)
    private func markBacklog(_ state: inout State) {
        guard state.backlogStart == nil, state.isBacklogged(lanes: count) else { return }
        state.backlogStart = slots.backlogBegan()
    }

    /// The queue emptied: the backlog, if any, is over.
    private func endBacklog(_ state: inout State) {
        guard let start = state.backlogStart, !state.isBacklogged(lanes: count) else { return }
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

    /// What a lane does next.
    private enum Work {
        case job(LaneJob)
        case files(Files)
    }

    /// The next work, under the lock: a job somebody waits for, else the oldest prepared files; the two in turns while somebody waits for a
    /// file, which may be either's (writers that go on with large files, or with small ones, would keep it waiting).
    private func take(_ state: inout State) -> Work? {
        let work: Work
        if state.fileWaits > 0, !state.tookFiles, let files = state.popFiles(lanes: count) {
            state.tookFiles = true
            work = .files(files)
        } else if let job = state.popFirst() {
            state.tookFiles = false
            work = .job(job)
        } else if let files = state.popFiles(lanes: count) {
            work = .files(files)
        } else {
            return nil
        }
        endBacklog(&state)
        return work
    }

    /// A lane: works until nothing is left, with a core of the lanes' own (an idle one, or made), which it keeps
    /// for the next lane; then gives its slot back. After ``handOverJobs`` jobs it gives the slot back early if an older
    /// extraction waits for one, and queues these lanes again behind it if work is left.
    private func drain() {
        // Another lane may have taken the work this one was started for: then it ends at once.
        let (first, idle) = state.withLock { state -> (Work?, WriterScratch?) in
            guard let work = take(&state) else {
                state.running -= 1
                return (nil, nil)
            }
            return (work, state.popCore())
        }
        guard var work = first else {
            slots.release()
            return
        }
        let scratch = idle ?? makeCore()
        // In sixteenths of a job: a file takes about that much of the time a batch of them did.
        var jobs = 0
        while true {
            var made: Files?
            switch work {
            case let .job(job):
                Self.perform(job, core: &scratch.core)
                jobs += 16
            case let .files(files):
                var offset = files.start
                for _ in 0..<files.count {
                    // (Read before it's made: its block may be another writer's after the last.)
                    let file = files.block.file(at: offset)
                    offset = file.end
                    perform(file, in: files.block, core: &scratch.core)
                }
                made = files
                jobs += files.count
            }
            let handsOver = jobs >= Self.handOverJobs * 16 && slots.hasWaiter(olderThan: seniority)
            var wakes = Wakes()
            var lingers = false, seen = 0
            var next = state.withLock { state -> Work? in
                // The files made are finished in the same step that takes the next ones: one lock for both.
                if let made { finish(made.block, &state, &wakes, files: made.count) }
                if !handsOver, let next = take(&state) { return next }
                // The last lane looks again for some microseconds before it ends, unless another extraction waits for its slot.
                if !handsOver, state.running == 1, !state.closed, !slots.hasWaiters {
                    lingers = true
                    state.isLingering = true
                    seen = arrivals.load(ordering: .relaxed)
                    return nil
                }
                return end(&state, scratch)
            }
            if lingers {
                wakes.resume()
                wakes = Wakes()
                for _ in 0..<Self.lingerTurns where arrivals.load(ordering: .relaxed) == seen {
                    pauseBriefly()
                }
                next = state.withLock { state -> Work? in
                    state.isLingering = false
                    return take(&state) ?? end(&state, scratch)
                }
            }
            guard let next else {
                // The slot first: who waits for the last file may end the extraction, and a slot is then free. (A lane that lingered has
                // told them already, and gives its slot back some microseconds after.)
                slots.release()
                wakes.resume()
                return
            }
            wakes.resume()
            work = next
        }
    }

    /// How often the last lane looks again before it ends, a microsecond apart: for about as long as starting one takes.
    private static var lingerTurns: Int { 24 }

    /// A lane ends, under the lock: always `nil`.
    private func end(_ state: inout State, _ scratch: WriterScratch) -> Work? {
        state.running -= 1
        state.pushCore(scratch)
        // Handing over with work left: queued again for a slot, behind the waiters. The release below offers
        // this lane's slot to the oldest of them (these lanes again, if the others were served meanwhile), so
        // the queue never holds a waiter while a slot is free.
        if state.hasWork {
            slots.noteHandOver()
            if !state.isQueuedForSlot {
                slots.enqueue(self)
                state.isQueuedForSlot = true
            }
        }
        return nil
    }

    // MARK: Prepared files

    /// The first files of an extraction their writers make themselves, one at a time: an archive of a few files costs no
    /// lane's start (as its first jobs: ``inlineJobs``).
    static var inlineFiles: Int { 16 }

    /// Who goes on once a prepared file is made: resumed outside the lock.
    private struct Wakes: ~Copyable {
        var writer: Continuation<PreparedBlock, Never>?
        var block: PreparedBlock?
        var extraction: Continuation<Void, Never>?

        consuming func resume() {
            if let writer { writer.resume(returning: block!) }
            if let extraction { extraction.resume() }
        }
    }

    /// `files` records of `block` are made (or dropped): the block is free once its writer has given it up and nothing in it is left, and goes to
    /// a writer waiting for one.
    private func finish(_ block: PreparedBlock, _ state: inout State, _ wakes: inout Wakes, files: Int = 1) {
        state.unfinishedFiles -= files
        if block.finish(files) == 0, !block.isOpen { free(block, &state, &wakes) }
        if state.unfinishedFiles == 0 { wakes.extraction = state.finishWaiter.take() }
    }

    /// Puts a block nobody uses on the free list, or gives it to the writer that has waited longest.
    private func free(_ block: PreparedBlock, _ state: inout State, _ wakes: inout Wakes) {
        if let writer = state.blockWaiters.popFirst() {
            block.isOpen = true
            wakes.writer = consume writer
            wakes.block = block
        } else {
            state.pushFree(block)
        }
    }

    /// Makes a prepared file with a lane's core, or its writer's own; in debug builds with its publisher's task-locals.
    private func perform(_ file: PreparedFile, in block: PreparedBlock, core: inout WriterCore) {
        // Unsafe: an unowned reference that isn't checked. Safe: the context, which owns these lanes, waits for every record
        // published (`finishFiles`) before the extraction ends.
        let maker = unsafe maker!
        #if DEBUG
        DescriptorAudit.$scope.withValue(block.scope) {
            SyscallFaults.$current.withValue(block.faults) {
                maker.make(file, in: block, core: &core)
            }
        }
        #else
        maker.make(file, in: block, core: &core)
        #endif
    }

    /// A block for a writer's next files: `full`, its last one, is given up. Waits while as many blocks as may be are in
    /// use. Nothing in it is left from before: the writer starts at its beginning.
    nonisolated(nonsending) func block(after full: PreparedBlock?) async -> PreparedBlock {
        let block = await anyBlock(after: full)
        #if DEBUG
        block.takeTaskLocals()
        #endif
        return block
    }

    /// A block for the planner's own records, which it can't wait for: besides the writers', and small (a path for each folder).
    func blockAtOnce(after full: PreparedBlock?) -> PreparedBlock {
        let block = state.withLock { state -> PreparedBlock in
            if let full { close(full, &state) }
            return state.popFree() ?? state.makeBlock(limit: max(blockLimit, state.blocks + 1))!
        }
        #if DEBUG
        block.takeTaskLocals()
        #endif
        return block
    }

    private nonisolated(nonsending) func anyBlock(after full: PreparedBlock?) async -> PreparedBlock {
        let found = state.withLock { state -> PreparedBlock? in
            // (Never idle: its writer would have started it again.)
            if let full { close(full, &state) }
            return state.popFree() ?? state.makeBlock(limit: blockLimit)
        }
        if let found { return found }
        return await wait(in: state) { state, continuation in
            if let block = state.popFree() { return block }
            state.blockWaiters.append(continuation.take()!)
            onBlockWait?()
            return nil
        }
    }

    /// A writer gives up its block: free now if nothing in it is left, else once its last record is made.
    private func close(_ block: PreparedBlock, _ state: inout State) {
        block.isOpen = false
        guard block.unfinished == 0 else { return }
        state.pushFree(block)
    }

    /// Publishes the record at `offset` in a writer's open block, written whole: a lane makes it, and nobody waits for that.
    /// The first files of an extraction (``inlineFiles``) are made here instead, before this returns.
    ///
    /// - Parameter first: Before every other block's records: the planner's, for folders that files are going into.
    func publish(_ block: PreparedBlock, at offset: Int, first: Bool = false) {
        enum Next { case queued, starts(DispatchQoS.QoSClass), inline(WriterScratch?) }
        let next = state.withLock { state -> Next in
            precondition(!state.closed, "a prepared file published after the lanes closed")
            if state.inlineFilesLeft > 0, !state.isMakingInline, !state.hasWork {
                state.inlineFilesLeft -= 1
                state.isMakingInline = true
                return .inline(state.popCore())
            }
            if block.ready == 0 {
                block.takeOffset = offset
                if first {
                    block.next = state.firstReady.take()
                    if block.next == nil { state.lastReady = block }
                    state.firstReady = block
                } else {
                    if let last = state.lastReady { last.next = block } else { state.firstReady = block }
                    state.lastReady = block
                }
            }
            block.ready += 1
            block.addUnfinished()
            state.readyFiles += 1
            state.unfinishedFiles += 1
            arrivals.store(arrivals.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
            guard state.running < count, !state.isQueuedForSlot else {
                markBacklog(&state)
                return .queued
            }
            // A lane that runs takes the next file by itself, in less time than it takes to wake another: more are started only
            // for more than they have soon.
            guard state.running == 0 || state.readyFiles > 2 * state.running else { return .queued }
            state.quality = Self.currentQualityOfService
            guard slots.acquireOrEnqueue(self) else {
                state.isQueuedForSlot = true
                markBacklog(&state)
                return .queued
            }
            state.running += 1
            return .starts(state.quality)
        }
        switch next {
        case .queued: break
        case let .starts(quality): startLane(at: quality)
        case let .inline(idle):
            let scratch = idle ?? makeCore()
            perform(block.file(at: offset), in: block, core: &scratch.core)
            state.withLock { state in
                state.isMakingInline = false
                state.pushCore(scratch)
            }
        }
    }

    /// After a stop: drops the files no lane has taken, and so frees the blocks that writers may wait for. It takes no file system call,
    /// so no lane, nor a slot that another extraction may hold.
    func dropFiles() {
        while true {
            // A block at a time, all its records at once: twice as many locks as blocks, whoever stops the extraction.
            let taken = state.withLock { state -> Files? in
                guard let block = state.firstReady else { return nil }
                state.firstReady = block.takeNext()
                if state.firstReady == nil { state.lastReady = nil }
                defer { block.ready = 0 }
                state.readyFiles -= block.ready
                endBacklog(&state)
                return Files(block: block, start: block.takeOffset, count: block.ready)
            }
            guard let taken else { return }
            // Unsafe: an unowned reference that isn't checked. Safe: as in `perform`.
            let maker = unsafe maker!
            var offset = taken.start
            for _ in 0..<taken.count {
                // (Before they're finished: the block may be another writer's then.)
                let file = taken.block.file(at: offset)
                offset = file.end
                maker.drop(file)
            }
            var wakes = Wakes()
            state.withLock { finish(taken.block, &$0, &wakes, files: taken.count) }
            wakes.resume()
        }
    }

    /// Runs `body`, which waits for a file to be made: prepared files and jobs go in turns until it returns.
    nonisolated(nonsending) func awaitingFile<R>(_ body: () async -> R) async -> R {
        state.withLock { $0.fileWaits += 1 }
        defer { state.withLock { $0.fileWaits -= 1 } }
        return await body()
    }

    /// Waits until every record published is made, or dropped after a stop: the writers are done, and publish no more.
    nonisolated(nonsending) func finishFiles() async {
        await wait(in: state) { state, continuation in
            if state.unfinishedFiles == 0 { return () }
            state.finishWaiter = continuation.take()
            return nil
        }
        // The passes need none of it, and nobody has a block any more: the writers are done, and a lane leaves one in the step that says so.
        freeSlabs()
    }

    deinit { freeSlabs() }

    private func freeSlabs() {
        var slab = state.withLock { state -> PreparedSlab? in
            state.freeBlocks = nil
            defer { state.slabs = nil }
            return state.slabs
        }
        while let next = slab {
            slab = next.free()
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

    /// Nothing is submitted or published after this (the lanes running end once the queue is empty).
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
            guard state.hasWork, state.running < count else { return nil }
            state.running += 1
            return state.quality
        }
        guard let takes else { return false }
        startLane(at: takes)
        return true
    }
}
