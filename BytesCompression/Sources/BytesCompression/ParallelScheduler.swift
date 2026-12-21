internal import Bytes
internal import Dispatch
internal import Synchronization

/// One lane of a parallel encoder, as the scheduler drives it: compresses a chunk, then hands its output to
/// a slot.
protocol ChunkLane: ~Copyable, SendableMetatype {
    associatedtype Job: Sendable
    /// Compresses chunk `index` of `job` into the lane's staged output.
    mutating func compress(_ input: RawSpan, index: Int, job: Job)
    /// Moves the chunk's output into `slot` without copying it (swapping buffers), with its checksum.
    mutating func handOff(into slot: inout ChunkSlot)
}

/// A compressed chunk waiting its turn to be delivered: a staging buffer swapped out of the lane that
/// compressed it, so the lane can go on to another chunk.
@usableFromInline
struct ChunkSlot: ~Copyable {
    var buffer: StagingBuffer
    /// Where the chunk's bytes are in `buffer`.
    var range = 0..<0
    /// The chunk's checksum (CRC-32 or Adler-32 of its input, or 0) and input length, for combining.
    var checksum: UInt32 = 0
    var inputLength = 0
    /// The input length's checksum shift (`DeflateFormat.shift(forLength:)`), set by the worker that fills the slot,
    /// outside the lock: combining under it is then one multiplication.
    var shift: UInt32 = 0
    /// The chunk the slot holds, or -1. Read and written only under the scheduler's lock.
    var index = -1

    /// A slot with an uninitialized buffer of `capacity` bytes: a lane writes it before it's read.
    init(capacity: Int) {
        buffer = StagingBuffer(count: capacity)
    }
}

/// Hooks into a parallel encoder's scheduler for tests (`package`; the encoders' `schedulerHooks`): called on the
/// workers where a test holds or perturbs them, read once per call. Empty by default: one `nil` check per chunk, wait,
/// or wake-up.
package struct ChunkSchedulerHooks: Sendable {
    /// Before a worker compresses chunk `chunk`.
    package var willCompress: (@Sendable (_ chunk: Int) -> Void)?
    /// After worker `worker` registered as waiting for its slot (the lock released), before it parks.
    package var didRegister: (@Sendable (_ worker: Int) -> Void)?
    /// After a delivery cleared worker `worker`'s registration (the lock released), before it's signalled.
    package var willSignal: (@Sendable (_ worker: Int) -> Void)?

    package init(
        willCompress: (@Sendable (_ chunk: Int) -> Void)? = nil, didRegister: (@Sendable (_ worker: Int) -> Void)? = nil,
        willSignal: (@Sendable (_ worker: Int) -> Void)? = nil
    ) {
        self.willCompress = willCompress
        self.didRegister = didRegister
        self.willSignal = willSignal
    }
}

/// Runs a parallel encoder's chunks on worker threads, each taking the next chunk as it finishes the last,
/// and delivers their output in order as it becomes ready.
///
/// Against rounds of one chunk per lane with a barrier after each: the threads are woken once per call, not
/// once per round (a wake took 0.1–0.7 ms on an M3 Ultra, and some threads started at lower clocks), and
/// output is copied while other chunks are still being compressed, by whichever worker finishes the next
/// chunk in order, instead of while every lane waits.
///
/// Chunk `i`'s output goes to slot `i % slotCount`. A worker hands its output over once that slot's previous
/// chunk is delivered, so with a few more slots than workers, workers don't wait.
@usableFromInline
final class ChunkScheduler: Sendable {
    struct State: InOrderDelivery {
        /// Chunks delivered so far: the next to deliver.
        var delivered = 0
        /// Whether a worker is copying a chunk to the output.
        var delivering = false
        /// Output bytes delivered.
        var produced = 0
        var checksum: UInt32 = 0
        /// Set when the output ran out of room: workers stop taking chunks.
        var failed = false
        /// The call's chunks: a stop counts as a cancellation only if it left some undelivered.
        var chunkCount = 0
        /// The chunk each worker parked on its ``parkers`` semaphore waits to see delivered (its own less `slotCount`),
        /// or -1; and how many are parked. At most one worker waits for a chunk (each waits for its own less the
        /// slot count), and a worker registers only just before it waits, so each registration gets exactly one
        /// signal, on that worker's own semaphore, and every semaphore is back at 0 when the call ends.
        var waitingFor: [Int]
        var parked = 0
    }

    let state: Mutex<State>
    let next = Atomic(0)
    /// Where each worker parks when its slot stays busy (a semaphore keeps a signal that comes before the wait, so
    /// registering under the lock and waiting after it loses no wake-up). One per worker, not per slot: workers whose
    /// chunks share a slot (`index`, `index + slotCount`) shared its semaphore, and the later one could take the
    /// signal meant for the earlier, which then waited for a delivery only it could cause (review 2026-12-05).
    let parkers: [DispatchSemaphore]

    /// A scheduler for up to `workers` workers (an encoder's lanes).
    init(workers: Int) {
        state = Mutex(State(waitingFor: [Int](repeating: -1, count: workers)))
        parkers = (0..<workers).map { _ in DispatchSemaphore(value: 0) }
    }

    /// Prepares for a call: no chunks taken or delivered, every slot empty (a slot still naming a chunk of the last
    /// call would look ready).
    func start(checksum: UInt32, chunkCount: Int, slots: UnsafeLanes<ChunkSlot>) {
        next.store(0, ordering: .relaxed)
        state.withLock { state in
            // Nobody is parked between calls: every registration was signalled and waited for.
            assert(state.parked == 0, "A worker still parked")
            state = State(checksum: checksum, chunkCount: chunkCount, waitingFor: state.waitingFor)
            // Unsafe: writes the slots. Safe: no worker is running.
            for slot in unsafe slots.buffer.indices {
                unsafe slots.buffer[slot].index = -1
            }
        }
    }

    /// Prepares a call over lent input and output: the workers, each a closure, run by ``ChunkBatch/run()`` on
    /// `concurrentPerform` or by `BytesCompressionAsync`'s task group, and stopped by the batch's ``StopFlag``.
    func batch<Lane: ChunkLane & ~Copyable>(
        _ job: Lane.Job, chunkCount: Int, format: DeflateFormat, lanes: UnsafeLanes<Lane>, slots: UnsafeLanes<ChunkSlot>,
        input: LentBytes, output: LentMutableBytes, checksum: UInt32, hooks: ChunkSchedulerHooks
    ) -> ChunkBatch {
        unsafe start(checksum: checksum, chunkCount: chunkCount, slots: slots)
        let workers = min(unsafe lanes.buffer.count, chunkCount)
        precondition(workers <= parkers.count, "More workers than the scheduler was made for")
        let stop = StopFlag()
        // Unsafe: lane `w` from worker `w`, slots and output as the protocol in `work` allows; the input and
        // output are lent for as long as the batch runs.
        return ChunkBatch(workerCount: workers, scheduler: self, stop: stop) { w in
            unsafe self.work(w, job, chunkCount: chunkCount, format: format, lanes: lanes, slots: slots, input: input, output: output, stop: stop, hooks: hooks)
        }
    }

    /// Runs a call over lent input and output on `concurrentPerform`, which returns when every chunk is
    /// delivered (or the output is full): ``batch(_:chunkCount:format:lanes:slots:input:output:checksum:hooks:)``'s
    /// workers called directly, without a ``ChunkBatch`` (whose escaping closure is an allocation per call), and
    /// never stopped.
    func run<Lane: ChunkLane & ~Copyable>(
        _ job: Lane.Job, chunkCount: Int, format: DeflateFormat, lanes: UnsafeLanes<Lane>, slots: UnsafeLanes<ChunkSlot>,
        input: LentBytes, output: LentMutableBytes, checksum: UInt32, hooks: ChunkSchedulerHooks
    ) -> ChunkDelivery {
        unsafe start(checksum: checksum, chunkCount: chunkCount, slots: slots)
        let workers = min(unsafe lanes.buffer.count, chunkCount)
        precondition(workers <= parkers.count, "More workers than the scheduler was made for")
        // Unsafe: as in `batch`. Safe: `concurrentPerform` returns only once every worker has.
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            unsafe self.work(w, job, chunkCount: chunkCount, format: format, lanes: lanes, slots: slots, input: input, output: output, stop: nil, hooks: hooks)
        }
        return finish(stop: nil)
    }

    /// What the call delivered, once its workers are done: cancelled if `stop` was set before every chunk was
    /// delivered.
    fileprivate func finish(stop: StopFlag?) -> ChunkDelivery {
        let stopped = stop?.isStopped ?? false
        return state.withLock {
            ChunkDelivery(
                produced: $0.produced, checksum: $0.checksum, failed: $0.failed,
                cancelled: stopped && $0.delivered < $0.chunkCount
            )
        }
    }

    /// Worker `w`'s loop: take a chunk, compress it in lane `w`, wait for its slot, hand the output over,
    /// deliver whatever is ready.
    ///
    /// Unsafe: lanes, slots, input, and output are shared pointers. Safe: lane `w` is only this worker's; a
    /// slot is written by the worker holding its chunk only after the slot's previous chunk was delivered,
    /// and read by the one delivering worker only after its chunk was published, both under the lock;
    /// output bytes are written only by the delivering worker.
    private func work<Lane: ChunkLane & ~Copyable>(
        _ w: Int, _ job: Lane.Job, chunkCount: Int, format: DeflateFormat,
        lanes: UnsafeLanes<Lane>, slots: UnsafeLanes<ChunkSlot>, input: LentBytes, output: LentMutableBytes, stop: StopFlag?,
        hooks: ChunkSchedulerHooks
    ) {
        let slotCount = unsafe slots.buffer.count
        let source = unsafe input.span
        // Stopped: no more chunks. Checked before taking one, never after: a chunk taken and then dropped is never
        // delivered, and the worker holding the chunk `slotCount` later waited for it forever (review 2026-12-05).
        // Every chunk taken is compressed and delivered.
        while stop?.isStopped != true {
            let index = next.wrappingAdd(1, ordering: .relaxed).oldValue
            guard index < chunkCount else { break }
            hooks.willCompress?(index)
            unsafe lanes.buffer[w].compress(source, index: index, job: job)
            // Wait for the slot: its previous chunk, `index - slotCount`, delivered. Rare with a few spare slots
            // (an efficiency core's chunk at 32 lanes). A busy slot parks the worker at once, on its own semaphore,
            // until that chunk is delivered: 16 rounds of delivering and `sched_yield` first (the earlier policy) made
            // 1.6–4× the system calls at 32 lanes for the same CPU time and no better wall time, and a bounded spin on
            // an atomic delivered count, or one round of delivering, measured the same as parking at once (RESULTS,
            // 2026-12-20). Parked, nothing needs it: every published chunk is delivered by its publisher or the
            // worker delivering (both under the lock), and the lowest undelivered chunk's worker never waits (its
            // slot's previous chunk is delivered), so deliveries go on. The slot is confirmed free under the lock (and
            // the failure re-checked there) before the handover.
            let slot = index % slotCount
            let awaited = index &- slotCount
            var failed = false
            while true {
                let free = state.withLock { state in
                    failed = state.failed
                    let free = state.delivered > awaited
                    if !free && !failed {
                        state.waitingFor[w] = awaited
                        state.parked &+= 1
                    }
                    return free
                }
                if free || failed { break }
                hooks.didRegister?(w)
                parkers[w].wait()
            }
            if failed { break }
            unsafe lanes.buffer[w].handOff(into: &slots.buffer[slot])
            unsafe slots.buffer[slot].shift = format.shift(forLength: slots.buffer[slot].inputLength)
            // Published (its index set, under the lock) in the critical section of the first claim.
            unsafe deliverReady(
                chunkCount: chunkCount, format: format, slots: slots, output: output, publishing: (slot, index), hooks: hooks
            )
        }
    }

    /// Whether the scheduler is at rest, for tests between calls: no worker registered as waiting, and no semaphore
    /// keeping a signal (each registration was signalled exactly once). Takes any leftover signal it finds.
    func isQuiescent() -> Bool {
        let unregistered = state.withLock { $0.parked == 0 && $0.waitingFor.allSatisfy { $0 < 0 } }
        var leftover = false
        for parker in parkers where parker.wait(timeout: .now()) == .success {
            leftover = true
        }
        return unregistered && !leftover
    }

    /// Copies chunks to the output in order while the next one is ready and no other worker is copying
    /// (``InOrderDelivery``); stops at one that doesn't fit (the call fails).
    ///
    /// Unsafe: slots and output are shared pointers. Safe: as in `work`.
    private func deliverReady(
        chunkCount: Int, format: DeflateFormat, slots: UnsafeLanes<ChunkSlot>, output: LentMutableBytes, publishing: (slot: Int, index: Int),
        hooks: ChunkSchedulerHooks
    ) {
        let slotCount = unsafe slots.buffer.count
        state.deliverInOrder { _ in
            unsafe slots.buffer[publishing.slot].index = publishing.index
        } claim: { state -> (index: Int, offset: Int)? in
            let index = state.delivered
            guard !state.failed, index < chunkCount, unsafe slots.buffer[index % slotCount].index == index else { return nil }
            return (index, state.produced)
        } copy: { claimed -> (fits: Bool, length: Int, checksum: UInt32, inputLength: Int, shift: UInt32) in
            let slot = claimed.index % slotCount
            let range = unsafe slots.buffer[slot].range
            let fits = unsafe range.count <= output.buffer.count &- claimed.offset
            if fits && !range.isEmpty {
                // Unsafe: a raw copy from the slot's buffer into the output. Safe: within both (checked just
                // above); only this worker is delivering.
                unsafe slots.buffer[slot].buffer.span.withUnsafeBytes { source in
                    unsafe output.buffer.baseAddress!.advanced(by: claimed.offset)
                        .copyMemory(from: source.baseAddress!.advanced(by: range.lowerBound), byteCount: range.count)
                }
            }
            return unsafe (fits, range.count, slots.buffer[slot].checksum, slots.buffer[slot].inputLength, slots.buffer[slot].shift)
        } record: { state, claimed, copied -> Recorded in
            guard copied.fits else {
                state.failed = true
                // Every parked worker sees the failure. Signalled under the lock: once per failed call, and the
                // workers to wake are a list (the delivered case below is at most one).
                self.wakeAll(&state)
                return .failed
            }
            state.delivered &+= 1
            state.produced &+= copied.length
            state.checksum = format.combine(state.checksum, copied.checksum, shift: copied.shift, secondLength: copied.inputLength)
            // The chunk's slot is free: the worker waiting for it (holding the chunk `slotCount` later) goes on.
            // Only one can be waiting for it; its registration is cleared here and its signal sent after the lock.
            return self.unregister(&state, awaiting: claimed.index)
        } then: { recorded in
            // After the lock: a woken worker's first act is taking it, which it would otherwise find held (a semaphore
            // keeps the signal, so its order against the wait doesn't matter).
            switch recorded {
            case .delivered: return true
            case let .woke(worker):
                hooks.willSignal?(worker)
                self.parkers[worker].signal()
                return true
            case .failed: return false
            }
        }
    }

    /// What recording a delivery leaves to do after the lock.
    enum Recorded {
        /// Delivered; nobody was waiting for the slot.
        case delivered
        /// Delivered; `worker`, parked waiting for the slot, is to be signalled.
        case woke(Int)
        /// The chunk didn't fit: the call failed (every parked worker already signalled).
        case failed
    }

    /// Clears, under the lock, the registration of the parked worker awaiting chunk `index`: that worker to signal,
    /// or `.delivered` if none was waiting.
    @inline(__always)
    private func unregister(_ state: inout State, awaiting index: Int) -> Recorded {
        guard state.parked > 0 else { return .delivered }
        for worker in state.waitingFor.indices where state.waitingFor[worker] == index {
            state.waitingFor[worker] = -1
            state.parked &-= 1
            return .woke(worker)
        }
        return .delivered
    }

    /// Wakes, under the lock, every parked worker.
    private func wakeAll(_ state: inout State) {
        guard state.parked > 0 else { return }
        for worker in state.waitingFor.indices where state.waitingFor[worker] >= 0 {
            state.waitingFor[worker] = -1
            state.parked &-= 1
            parkers[worker].signal()
        }
    }
}

/// A parallel call's delivery state, under its lock: what `Mutex.deliverInOrder(publish:claim:copy:record:then:)` needs of it.
protocol InOrderDelivery: Sendable {
    /// Whether a worker is copying a piece to the output: one at a time.
    var delivering: Bool { get set }
}

extension Mutex where Value: InOrderDelivery {
    /// The in-order delivery of the synchronous parallel encoders (``ChunkScheduler``; `ParallelDeflateDecoder` copies
    /// its segments at once instead, each at the offset accepting it gave): pieces (compressed chunks) finish on any
    /// worker in any order, and each is copied to the output as soon as every piece before it is, by whichever worker
    /// makes it ready, one worker at a time, while the others go on working. A worker calls this after each piece it finishes: while
    /// no other worker is copying and the next piece is ready, it claims it under the lock, copies it outside the lock,
    /// and records it under the lock.
    ///
    /// - Parameters:
    ///   - publish: Under the lock, first, once (whether or not another worker is copying): what the caller makes ready
    ///     (its own piece), in the critical section of its first claim rather than one of its own.
    ///   - claim: Under the lock, with no worker copying: the next piece in order if it's ready to copy, or `nil`.
    ///   - copy: Outside the lock, by the one copying worker: copies the claimed piece; returns what `record` needs.
    ///   - record: Under the lock, the copy done: records it; returns what `then` needs.
    ///   - then: After the lock, by the copying worker: what's left to do outside it (signalling a worker the record
    ///     freed); returns whether to look for the next piece.
    @inline(__always)
    func deliverInOrder<Claim: Sendable, Copied: Sendable, Recorded: Sendable>(
        publish: (inout Value) -> Void = { _ in }, claim: (inout Value) -> Claim?, copy: (Claim) -> Copied,
        record: (inout Value, Claim, Copied) -> Recorded, then: (Recorded) -> Bool
    ) {
        var first = true
        while true {
            let publishing = first
            first = false
            let claimed: Claim? = withLock { state in
                if publishing { publish(&state) }
                guard !state.delivering, let claimed = claim(&state) else { return nil }
                state.delivering = true
                return claimed
            }
            guard let claimed else { return }
            let copied = copy(claimed)
            let recorded = withLock { state in
                state.delivering = false
                return record(&state, claimed, copied)
            }
            if !then(recorded) { return }
        }
    }
}

/// A request to stop a parallel call early, shared with its workers: set from any thread (an async call's task
/// cancellation handler), checked as each worker takes its next piece of work (a chunk, a segment). The one stop
/// flag of the synchronous parallel codecs: each call that can be stopped has its own (``ChunkBatch``'s, the one
/// `ParallelDeflateDecoder`'s async forms pass), so nothing is left set for the next call.
package final class StopFlag: Sendable {
    private let stopped = Atomic(false)

    package init() {}

    /// Asks the call to stop.
    package func stop() {
        stopped.store(true, ordering: .relaxed)
    }

    /// Whether ``stop()`` was called.
    package var isStopped: Bool {
        stopped.load(ordering: .relaxed)
    }
}

/// What one call of a parallel encoder delivered.
package struct ChunkDelivery: Sendable {
    /// Output bytes delivered, from the start of the lent output.
    package var produced: Int
    /// The data's checksum, combined from the chunks'.
    package var checksum: UInt32
    /// Whether the output ran out of room.
    package var failed: Bool
    /// Whether the call was stopped (``ChunkBatch/stop()``) before every chunk was delivered.
    package var cancelled: Bool

    package init(produced: Int = 0, checksum: UInt32 = 0, failed: Bool = false, cancelled: Bool = false) {
        self.produced = produced
        self.checksum = checksum
        self.failed = failed
        self.cancelled = cancelled
    }
}

/// One call's workers, ready to run over lent input and output: ``run()`` runs them on `concurrentPerform`;
/// `BytesCompressionAsync` runs ``work(_:)`` in a task group, then ``finish()``.
///
/// Each worker takes the next chunk as it finishes the last, so any number of threads can run them; the
/// input and output must stay lent until the last worker returns.
package struct ChunkBatch: Sendable {
    /// The workers to run, one each.
    package let workerCount: Int
    let scheduler: ChunkScheduler
    /// The call's stop request (``stop()``), which its workers check.
    let stopFlag: StopFlag
    let worker: @Sendable (Int) -> Void

    init(workerCount: Int, scheduler: ChunkScheduler, stop: StopFlag, worker: @escaping @Sendable (Int) -> Void) {
        self.workerCount = workerCount
        self.scheduler = scheduler
        stopFlag = stop
        self.worker = worker
    }

    /// Runs worker `index`, 0 through ``workerCount`` - 1: chunks until none are left.
    package func work(_ index: Int) {
        worker(index)
    }

    /// Stops the call early: the workers take no more chunks (those under way finish), and ``finish()`` reports
    /// it cancelled. For an async call's task cancellation handler; safe from any thread, before or while the batch
    /// runs.
    package func stop() {
        stopFlag.stop()
    }

    /// What the workers delivered, once they've all returned.
    package func finish() -> ChunkDelivery {
        scheduler.finish(stop: stopFlag)
    }

    /// Runs the workers on `concurrentPerform`, which returns when every chunk is delivered (or the output is
    /// full).
    package func run() -> ChunkDelivery {
        DispatchQueue.concurrentPerform(iterations: workerCount) { w in work(w) }
        return finish()
    }
}

extension RawSpan {
    /// This span and `output`'s free capacity lent to `body`, which returns what it delivered; counts the
    /// delivered bytes as initialized.
    func withLent(output: inout OutputRawSpan, _ body: (LentBytes, LentMutableBytes) -> ChunkDelivery) -> ChunkDelivery {
        unsafe withLentBytes { source in
            var delivery = ChunkDelivery()
            _ = unsafe output.withLentFreeCapacity { target in
                delivery = unsafe body(source, target)
                return delivery.produced
            }
            return delivery
        }
    }
}
