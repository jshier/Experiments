import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The write jobs' states, for ``DuplicatePolicy/keepLast``: a later entry that replaces an earlier file supersedes it
/// while it's queued (its writer skips it), or waits until it's done and then sets it aside.
///
/// Each job has a sequence number (the planner's, in push order) and one byte of state, in chunks of 16,384 allocated
/// as jobs are pushed, through a chunk directory allocated once and never moved (zeroed pages, so an extraction of a
/// few files touches one of them). The planner writes a chunk's address before it pushes a job that names it, and the
/// queue's lock orders that before the writer's read: no lock for the addresses.
///
/// - A writer starts a job with a compare-and-exchange from `queued` to `started`; from `superseded` it skips the job
///   (its contents released, counted done in the progress) and stores `unmade`.
/// - It ends a job with an exchange to `made` or `unmade`; if the old value has the waited bit, it takes the lock and
///   resumes the job's waiters.
/// - A waiter takes the lock, sets the waited bit by compare-and-exchange (returning at once if the job is done), and
///   appends its continuation before unlocking: an end that comes after the bit sees it, and finds the waiter in the
///   list under the lock. No wake-up is lost.
/// - The planner supersedes a job with a compare-and-exchange from `queued` (or `parked`) to `superseded`.
/// - A writer parks a job its source deferred with an exchange to `parked` (waiters resume as for `unmade`); the
///   planner queues it again with a compare-and-exchange from `parked` to `queued`.
///
/// Waits happen on the writers and the planner, never on a file system lane. Jobs are popped in push order, so a job
/// waited for was popped before the waiter's own (a writer has it, or is done with it). A writer holding the job
/// prepared, its source writing another file (which may wait for the waiter), offers it; the waiter takes and makes it
/// (``wait(_:unless:)``, ``PreparedOffers``): no deadlock. A stop (a failure, cancellation) resumes every waiter with
/// ``Outcome/stopped`` and answers later waits so; skipped jobs store their end too.
@safe
package final class JobStates: @unchecked Sendable {
    // Unchecked: the directory's slots are written by the planner only, before any job naming them is pushed (the
    // queue's lock orders those writes before a writer reads them); each state is an atomic; the waiters are in a
    // `Mutex`.
    static var chunkShift: Int { 14 }
    static var chunkCount: Int { 1 << 16 }
    static var chunkSize: Int { 1 << chunkShift }

    /// A job's state: the low bits; ``waited`` on top.
    enum State: UInt8 {
        case queued = 0, started = 1, made = 2, unmade = 3, superseded = 4
        /// Its source deferred it (``DiskError/deferred``): nothing there, its waiters woken as for `unmade`, until the
        /// planner queues it again (``requeue(_:)``) or a later entry supersedes it.
        case parked = 5
    }

    static var waited: UInt8 { 0x80 }

    /// How a wait ended.
    package enum Outcome: Sendable, Equatable {
        /// The job is done and its item is there.
        case made
        /// The job is done and left nothing (skipped, failed, or superseded).
        case unmade
        /// The extraction stopped first.
        case stopped
    }

    /// Chunk `index`'s states, or `nil` until the planner reaches it.
    private let directory: UnsafeMutablePointer<UnsafeMutablePointer<Atomic<UInt8>>?>
    /// Sequence numbers given out (the planner's alone).
    private var count = 0

    /// How a waiter's wait ends: the job's outcome, or the job taken (``wait(_:unless:)``).
    private enum End {
        case outcome(Outcome)
        case taken
    }

    private struct Waiter: ~Copyable {
        var sequence: Int
        var continuation: Continuation<End, Never>
    }

    private struct Waiters: ~Copyable {
        var queue: WaiterQueue<Waiter>
        var stopped = false
    }

    private let waiters: Mutex<Waiters>
    /// Tests' observer of a wait that suspends (``ExtractionSettings/onJobWait``).
    private let onWait: (@Sendable (Int) -> Void)?

    /// - Parameters:
    ///   - waiters: Tasks expected to wait at once (the writers and the planner), reserved for.
    ///   - onWait: Called with the job's sequence number once a waiter is registered, under the waiters' lock.
    package init(waiters: Int, onWait: (@Sendable (Int) -> Void)? = nil) {
        self.onWait = onWait
        // Unsafe: a zeroed allocation of the directory, bound to its pointer type. Safe: `calloc`'s memory (zero bytes
        // are `nil` pointers), `chunkCount` slots of a pointer each, owned by this object and freed in `deinit`.
        let raw = unsafe calloc(Self.chunkCount, MemoryLayout<UnsafeMutablePointer<Atomic<UInt8>>?>.stride)!
        unsafe directory = raw.bindMemory(to: UnsafeMutablePointer<Atomic<UInt8>>?.self, capacity: Self.chunkCount)
        self.waiters = Mutex(Waiters(queue: WaiterQueue(capacity: max(1, waiters))))
    }

    deinit {
        for index in 0..<((count + Self.chunkSize - 1) >> Self.chunkShift) {
            // Unsafe: frees chunk `index`. Safe: a chunk `next()` allocated (every one below `count`'s), freed once;
            // its states are trivial bytes, nothing to deinitialize.
            unsafe free(UnsafeMutableRawPointer(directory[index]))
        }
        // Unsafe: frees the directory. Safe: `init`'s allocation, once.
        unsafe free(UnsafeMutableRawPointer(directory))
    }

    /// The next job's sequence number, its state `queued` (the planner's, before it pushes the job).
    package func next() -> Int {
        let sequence = count
        precondition(sequence < Self.chunkCount << Self.chunkShift, "more write jobs than the job states hold")
        if sequence & (Self.chunkSize - 1) == 0 {
            // Unsafe: a zeroed chunk of states, bound to `Atomic<UInt8>`, stored in the directory. Safe: `calloc`'s
            // memory, `chunkSize` bytes, each an `Atomic<UInt8>` of 0 (`queued`: its whole representation is the byte);
            // the slot is the next chunk's, written only here, before any job naming it is pushed.
            let raw = unsafe calloc(Self.chunkSize, MemoryLayout<Atomic<UInt8>>.stride)!
            unsafe directory[sequence >> Self.chunkShift] = raw.bindMemory(to: Atomic<UInt8>.self, capacity: Self.chunkSize)
        }
        count = sequence + 1
        return sequence
    }

    /// Job `sequence`'s state.
    @inline(__always)
    private func state(_ sequence: Int) -> UnsafeMutablePointer<Atomic<UInt8>> {
        // Unsafe: the chunk's address and the state's within it. Safe: `sequence` came from `next()` (its chunk was
        // made and stored before the job was pushed, and chunks are freed only in `deinit`); the offset is within the
        // chunk's `chunkSize` states.
        unsafe directory[sequence >> Self.chunkShift]! + (sequence & (Self.chunkSize - 1))
    }

    /// A writer takes job `sequence`: `false` if it was superseded (skip it, then ``finish(_:made:)``).
    @inline(__always)
    package func start(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        let state = unsafe state(sequence)
        // Unsafe (the loop's loads and exchanges): through `state`. Safe: as above.
        var old = unsafe state.pointee.load(ordering: .relaxed)
        // A waiter's bit kept (the planner waits only for jobs under way, but nothing depends on that).
        while old & ~Self.waited == State.queued.rawValue {
            let (exchanged, now) = unsafe state.pointee.compareExchange(
                expected: old, desired: State.started.rawValue | (old & Self.waited), ordering: .acquiringAndReleasing
            )
            if exchanged { return true }
            old = now
        }
        return false
    }

    /// The planner's: job `sequence` (a large file it opened) is under way.
    func markStarted(_ sequence: Int) {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.store(State.started.rawValue, ordering: .releasing)
    }

    /// The planner supersedes a queued job: `true` if it was still queued (its writer will skip it), `false` if it's
    /// under way or done (wait for it, then set it aside).
    package func supersede(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.compareExchange(expected: State.queued.rawValue, desired: State.superseded.rawValue, ordering: .acquiringAndReleasing).exchanged
    }

    /// The planner supersedes a parked job (its source deferred it): `true` if it was parked, and isn't queued again.
    func supersedeParked(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.compareExchange(expected: State.parked.rawValue, desired: State.superseded.rawValue, ordering: .acquiringAndReleasing).exchanged
    }

    /// A writer parks job `sequence` (its source deferred it): its waiters resume as for a job that left nothing.
    func park(_ sequence: Int) {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        let old = unsafe state(sequence).pointee.exchange(State.parked.rawValue, ordering: .acquiringAndReleasing)
        if old & Self.waited != 0 { wake(sequence, .unmade) }
    }

    /// The planner queues parked job `sequence` again: `false` if a later entry superseded it.
    func requeue(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.compareExchange(expected: State.parked.rawValue, desired: State.queued.rawValue, ordering: .acquiringAndReleasing).exchanged
    }

    /// Whether job `sequence` is done with its item there (after the writers: no wait).
    func isMade(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.load(ordering: .acquiring) & ~Self.waited == State.made.rawValue
    }

    /// Job `sequence` is done: its item is there (`made`) or not. Resumes its waiters.
    @inline(__always)
    package func finish(_ sequence: Int, made: Bool) {
        let end = made ? State.made.rawValue : State.unmade.rawValue
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        let old = unsafe state(sequence).pointee.exchange(end, ordering: .acquiringAndReleasing)
        if old & Self.waited != 0 { wake(sequence, made ? .made : .unmade) }
    }

    /// Resumes job `sequence`'s waiters (out of line: only a replacement waits).
    @inline(never)
    private func wake(_ sequence: Int, _ outcome: Outcome) {
        var woken = waiters.withLock { $0.queue.removeAll { $0.sequence == sequence } }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume(returning: .outcome(outcome))
        }
    }

    /// Suspends until job `sequence` is done (or the extraction stops).
    package nonisolated(nonsending) func wait(_ sequence: Int) async -> Outcome {
        await wait(sequence, unless: { _ in false })!
    }

    /// Suspends until job `sequence` is done (or the extraction stops), unless `take` takes the job to finish itself:
    /// then returns `nil` at once.
    ///
    /// `take` runs (under the waiters' lock, once) after the waited bit is set, while the job is under way: a holder
    /// that offers the job (``ExtractionContext/waitForJob(_:)``) either finds the bit set after its offer, or its
    /// offer is there for `take`.
    package nonisolated(nonsending) func wait(_ sequence: Int, unless take: (Int) -> Bool) async -> Outcome? {
        // Unsafe: the state's pointer, kept for the closure. Safe: as in `state(_:)`; the chunk lives as long as `self`.
        let state = unsafe self.state(sequence)
        if let done = unsafe Self.outcome(state.pointee.load(ordering: .acquiring)) { return done }
        let end = await BytesAsync.wait(in: waiters) { waiters, continuation -> End? in
            if waiters.stopped { return .outcome(.stopped) }
            // Unsafe (in the loop): the state's pointer. Safe: as above.
            var old = unsafe state.pointee.load(ordering: .acquiring)
            while true {
                if let done = Self.outcome(old) { return .outcome(done) }
                let (exchanged, now) = unsafe state.pointee.compareExchange(expected: old, desired: old | Self.waited, ordering: .acquiringAndReleasing)
                if exchanged { break }
                old = now
            }
            if old & ~Self.waited == State.started.rawValue, take(sequence) { return .taken }
            waiters.queue.append(Waiter(sequence: sequence, continuation: continuation.take()!))
            onWait?(sequence)
            return nil
        }
        switch end {
        case let .outcome(outcome): return outcome
        case .taken: return nil
        }
    }

    /// Whether something waits for job `sequence` (its waited bit is set).
    func isWaited(_ sequence: Int) -> Bool {
        // Unsafe: the state's pointer. Safe: as in `state(_:)`.
        unsafe state(sequence).pointee.load(ordering: .acquiring) & Self.waited != 0
    }

    /// The outcome a state means, or `nil` while the job isn't done.
    @inline(__always)
    private static func outcome(_ value: UInt8) -> Outcome? {
        switch value & ~waited {
        case State.made.rawValue: .made
        case State.unmade.rawValue, State.superseded.rawValue, State.parked.rawValue: .unmade
        default: nil
        }
    }

    /// The extraction stopped: every waiter resumes, and later waits return at once.
    package func stop() {
        var woken = waiters.withLock { waiters -> WaiterQueue<Waiter> in
            waiters.stopped = true
            return waiters.queue.removeAll()
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume(returning: .outcome(.stopped))
        }
    }
}

/// The device and inode of each file whose metadata a pass after the writers applies by path (a deferred file; a refused
/// hard link's copy checks its target's too, when that's one), recorded when the file is made (its writer's `fstat` on the new descriptor, or the planner's for a
/// large file) and checked when the pass opens the path again: the metadata never lands on another file put there
/// since (a hard link to a file of the user's, swapped in by another user who can write the directory). Files the
/// passes don't reopen get no slot, and no `fstat` (one per file measured +0.8–1.3% of the small-file rows' instructions:
/// Disk/RESULTS.md, review 3).
///
/// Slots in chunks of 4,096, allocated as the planner gives them out, through a directory allocated with the first:
/// an extraction without such files allocates nothing. The planner writes a chunk's address before it pushes the job
/// whose slot is in it (the queue's lock orders that before the writer's store), one writer stores each slot, and the
/// passes read them after the writers are done (the writers' latch orders those).
@safe
final class FileIdentities: @unchecked Sendable {
    // Unchecked: the directory and chunks are written by the planner only, before any job naming their slots is pushed;
    // each slot by one writer (or the planner), read only after the writers end. See above.
    struct Identity: Equatable {
        var device: dev_t
        /// Whether it was recorded: a slot whose file wasn't made (skipped, failed) stays zero.
        var recorded: Bool
        var inode: ino_t
    }

    static var chunkShift: Int { 12 }
    static var chunkCount: Int { 1 << 16 }
    static var chunkSize: Int { 1 << chunkShift }

    /// Chunk `index`'s slots (`nil` until the planner reaches it); `nil` until the first slot.
    private var directory: UnsafeMutablePointer<UnsafeMutablePointer<Identity>?>?
    /// Slots given out (the planner's alone).
    private var count = 0

    init() {
        // Unsafe: no directory yet. Safe: made by the first `next()`.
        unsafe directory = nil
    }

    deinit {
        // Unsafe: reads the directory's pointer. Safe: `next()`'s allocation, or `nil`.
        guard let directory = unsafe directory else { return }
        for index in 0..<((count + Self.chunkSize - 1) >> Self.chunkShift) {
            // Unsafe: frees chunk `index`. Safe: a chunk `next()` allocated, freed once; trivial values.
            unsafe free(UnsafeMutableRawPointer(directory[index]))
        }
        // Unsafe: frees the directory. Safe: `next()`'s allocation, once.
        unsafe free(UnsafeMutableRawPointer(directory))
    }

    /// The next slot (the planner's, before it pushes the job that records it).
    func next() -> Int {
        let slot = count
        precondition(slot < Self.chunkCount << Self.chunkShift, "more files to check than the identities hold")
        // Unsafe: the directory, made on the first slot: a zeroed allocation (`nil` chunks). Safe: `calloc`'s memory,
        // `chunkCount` pointers, owned by this object and freed in `deinit`.
        if unsafe directory == nil {
            let raw = unsafe calloc(Self.chunkCount, MemoryLayout<UnsafeMutablePointer<Identity>?>.stride)!
            unsafe directory = raw.bindMemory(to: UnsafeMutablePointer<Identity>?.self, capacity: Self.chunkCount)
        }
        if slot & (Self.chunkSize - 1) == 0 {
            // Unsafe: a zeroed chunk (every slot unrecorded), stored in the directory. Safe: `calloc`'s memory,
            // `chunkSize` identities, all of whose fields are zero as bytes; written only here, before any job naming
            // its slots is pushed.
            let raw = unsafe calloc(Self.chunkSize, MemoryLayout<Identity>.stride)!
            unsafe directory![slot >> Self.chunkShift] = raw.bindMemory(to: Identity.self, capacity: Self.chunkSize)
        }
        count = slot + 1
        return slot
    }

    /// Slot `slot`'s storage.
    @inline(__always)
    private func identity(_ slot: Int) -> UnsafeMutablePointer<Identity> {
        // Unsafe: the chunk's address and the slot's within it. Safe: `slot` came from `next()` (its chunk was made
        // before the job naming it was pushed, and chunks are freed only in `deinit`); the offset is within the chunk.
        unsafe directory![slot >> Self.chunkShift]! + (slot & (Self.chunkSize - 1))
    }

    /// Records the file just made for slot `slot` (`info`: its `fstat`).
    func record(_ slot: Int, _ info: stat) {
        // Unsafe: stores through the slot's pointer. Safe: as in `identity(_:)`; one writer per slot.
        unsafe identity(slot).pointee = Identity(device: info.st_dev, recorded: true, inode: info.st_ino)
    }

    /// What slot `slot` recorded, or `nil` if its file wasn't made (after the writers).
    subscript(slot: Int) -> Identity? {
        // Unsafe: loads through the slot's pointer. Safe: as in `identity(_:)`; read after the writers are done.
        let value = unsafe identity(slot).pointee
        return value.recorded ? value : nil
    }
}
