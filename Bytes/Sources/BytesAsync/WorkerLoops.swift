public import Synchronization

// The shapes parallel extraction and verification repeat: workers claiming items until none are left, each keeping
// its own state (a decoder, a buffer) across items; and work running alongside the code that feeds or consumes it.

/// A child task's work as a task group takes it (`group.addTask(operation:)`), for starting several alike tasks from one
/// value: a closure written in `addTask` is boxed for every task, whatever it captures (`@isolated(any)` closures carry
/// their isolation), one made before the loop once. What differs between the tasks they take as they run (an atomic
/// counter's next value).
public typealias ChildTaskBody = @Sendable @isolated(any) () async throws -> Void

/// Runs `body` for every item `0..<count` on up to `workers` child tasks, each claiming the next unclaimed item (in
/// increasing order: callers that want largest-first sort their items first) and keeping its own `State` across the
/// items it claims. With one worker or one item, the items run in order on the calling task, with no child tasks.
/// No worker starts once every item is claimed, and a worker makes its state at its first claim, so one that finds
/// nothing left makes none (and no result): a fast `body` over few items runs on fewer tasks than `workers`. A worker
/// claims only once it runs, so items start in the order they're claimed (bodies that wait for an earlier item's turn,
/// ordered tickets, never wait on a worker that hasn't started).
///
/// ```swift
/// await forEachClaimed(streams.count, workers: decoders, state: { Decoder() }, onCancel: { pool.close() }) {
///     index, decoder in
///     await decode(streams[index], with: &decoder, pool: pool)   // Fails its stream's waiters if the pool closed.
/// }
/// ```
///
/// **Cancellation doesn't stop the claims.** Cancelling the calling task calls `onCancel` once (on the cancelling
/// thread), and the workers go on claiming every item: `body` sees `Task.isCancelled`, or a closed pool or budget that
/// `onCancel` closed, and must return promptly, after failing whatever waits on its item. That is the point: in an
/// extraction, writers wait on each stream's table in waits that cancellation can't reach (``AsyncSegmentBufferPool``'s,
/// a table's), and only the stream's own worker failing it wakes them. A loop that stopped claiming would leave the
/// unclaimed items' waiters waiting forever. `onCancel` is installed on the inline path too.
///
/// - Parameters:
///   - count: The items: `0..<count`. None: returns at once.
///   - workers: The most child tasks; below 1 counts as 1. At most `count` run.
///   - makeState: Makes one worker's state before its first item: in the worker's child task, or on the caller's
///     executor when one worker runs inline.
///   - onCancel: Called once if the calling task is cancelled while items run: close what the workers wait on.
///   - body: Processes one item with its worker's state. `@concurrent`: it runs on the global concurrent executor,
///     where the workers are (from the inline path, too, so the caller's actor isn't held).
@export(implementation)
public nonisolated(nonsending) func forEachClaimed<State: ~Copyable>(
    _ count: Int, workers: Int,
    state makeState: @escaping @Sendable () -> State,
    onCancel: @escaping @Sendable () -> Void = {},
    _ body: @escaping @concurrent @Sendable (Int, inout State) async -> Void
) async {
    _ = await _forEachClaimed(count, workers: workers, makeState, onCancel, body, finish: { _ in }, collects: false)
}

/// Runs `body` for every item `0..<count` on up to `workers` child tasks, each keeping its own `State` across the
/// items it claims, and returns each worker's state as `finish` makes it a result: per-worker failures to merge,
/// counts to add.
///
/// ```swift
/// let failures = await forEachClaimed(folders.count, workers: decoders, state: { Verifier() }) { index, verifier in
///     await verifier.check(folders[index])
/// } finish: { verifier in verifier.failures }
/// let all = failures.joined().sorted { $0.entry < $1.entry }
/// ```
///
/// As ``forEachClaimed(_:workers:state:onCancel:_:)``, which describes the claims and cancellation (cancellation
/// doesn't stop the claims: `body` must notice it and return promptly).
///
/// - Parameters:
///   - count: The items: `0..<count`. None: returns `[]` at once.
///   - workers: The most child tasks; below 1 counts as 1. At most `count` run.
///   - makeState: Makes one worker's state before its first item: in the worker's child task, or on the caller's
///     executor when one worker runs inline.
///   - onCancel: Called once if the calling task is cancelled while items run: close what the workers wait on.
///   - body: Processes one item with its worker's state, on the global concurrent executor.
///   - finish: Turns a worker's state into its result after its last item (on the caller's executor when inline).
/// - Returns: One result per worker that claimed an item, in no particular order: at most `min(max(workers, 1),
///   count)`, fewer when the first workers claimed every item before the rest ran.
@export(implementation)
public nonisolated(nonsending) func forEachClaimed<State: ~Copyable, Result: Sendable>(
    _ count: Int, workers: Int,
    state makeState: @escaping @Sendable () -> State,
    onCancel: @escaping @Sendable () -> Void = {},
    _ body: @escaping @concurrent @Sendable (Int, inout State) async -> Void,
    finish: @escaping @Sendable (consuming State) -> Result
) async -> [Result] {
    await _forEachClaimed(count, workers: workers, makeState, onCancel, body, finish: finish, collects: true)
}

/// Both forms of `forEachClaimed`: the results collected only when `collects`.
@export(implementation)
nonisolated(nonsending) func _forEachClaimed<State: ~Copyable, Result: Sendable>(
    _ count: Int, workers: Int,
    _ makeState: @escaping @Sendable () -> State,
    _ onCancel: @escaping @Sendable () -> Void,
    _ body: @escaping @concurrent @Sendable (Int, inout State) async -> Void,
    finish: @escaping @Sendable (consuming State) -> Result,
    collects: Bool
) async -> [Result] {
    guard count > 0 else { return [] }
    let width = min(max(workers, 1), count)
    guard width > 1 else {
        // Inline, in order: no child task, no shared counter.
        return await withTaskCancellationHandler {
            var state = makeState()
            for index in 0..<count {
                await body(index, &state)
            }
            let result = finish(state)
            return collects ? [result] : []
        } onCancel: {
            onCancel()
        }
    }
    // The counter and the results in one allocation.
    let claims = _Claims<Result>(collecting: collects ? width : 0)
    await withTaskCancellationHandler {
        // The throwing group, though nothing throws (its `any Error` is never made): the non-throwing
        // `withDiscardingTaskGroup` measured 10 more mallocs per call (NativeZipArchive's `Verify 2,000 small files`,
        // 2026-11-23).
        try? await withThrowingDiscardingTaskGroup { group in
            // One closure for every worker (``ChildTaskBody``).
            let worker: ChildTaskBody = {
                // The state (a decoder's memory, a buffer) at the first claim: none for a worker that finds every
                // item taken (it started just before the last claim), and no result from it.
                guard var index = claims.next.claim(below: count) else { return }
                var state = makeState()
                while true {
                    await body(index, &state)
                    guard let next = claims.next.claim(below: count) else { break }
                    index = next
                }
                let result = finish(state)
                if collects { claims.results.withLock { $0.append(result) } }
            }
            for _ in 0..<width {
                // Once every item is claimed (earlier workers ran through them faster than tasks start), no more
                // workers start: a task-group child is 3 mallocs. Not claimed here for the worker: an item held by a
                // task that hasn't run yet would start after later ones, and a later item's body waiting for its
                // turn (an ordered budget's ticket) would wait on it. No `Task.isCancelled` here or below: every item
                // is claimed (see `forEachClaimed`).
                guard claims.next.load(ordering: .relaxed) < count else { break }
                group.addTask(operation: worker)
            }
        }
    } onCancel: {
        onCancel()
    }
    return collects ? claims.results.withLock { $0 } : []
}

/// `forEachClaimed`'s workers' shared counter and their results.
@usableFromInline
final class _Claims<Result: Sendable>: Sendable {
    @usableFromInline let next = Atomic<Int>(0)
    @usableFromInline let results: Mutex<[Result]>

    @inlinable
    init(collecting capacity: Int) {
        var results: [Result] = []
        if capacity > 0 { results.reserveCapacity(capacity) }
        self.results = Mutex(results)
    }
}

/// The items a verification checks and how a worker checks one, for ``checkEach(_:workers:)``: a format's files, forks,
/// or members, each decoded and its checksum compared.
///
/// ```swift
/// struct FileChecks: ItemChecker {
///     let archive: LhaArchive
///     var itemCount: Int { archive.records.count }
///     func size(of item: Int) -> UInt64? { archive.records[item].kind == .file ? UInt64(archive.records[item].size) : nil }
///     func makeState() -> Decoder { Decoder() }
///     func check(_ item: Int, with decoder: inout Decoder) async -> ItemCheck<LhaError> { … }
/// }
/// ```
///
/// A protocol rather than closures: each closure is an allocation, and a verification of any size on one worker otherwise
/// makes only its decoder's.
public protocol ItemChecker<Failure>: Sendable {
    /// What a worker keeps from one item to the next: a decoder, a buffer.
    associatedtype State: ~Copyable
    /// Why an item doesn't check: the format's error.
    associatedtype Failure: Error

    /// The items are `0..<itemCount`, in the order their failures are listed.
    var itemCount: Int { get }
    /// How many bytes `item` decodes to, by its header: orders the items and sizes the workers, nothing more. `nil` for one
    /// with nothing to check (a folder). Called more than once for an item.
    func size(of item: Int) -> UInt64?
    /// Makes a worker's state, before its first item.
    func makeState() -> State
    /// Checks one item. (It returns its failure: a requirement that throws a typed error is called through its witness.)
    nonisolated(nonsending) func check(_ item: Int, with state: inout State) async -> ItemCheck<Failure>
}

/// What checking an item found.
public enum ItemCheck<Failure: Error>: Sendable {
    /// It's what it should be.
    case intact
    /// It isn't, or it can't be read.
    case failed(Failure)
    /// The check was cancelled before it ended: it says nothing of the item.
    case stopped
}

/// An item that failed its check.
public struct ItemFailure<Failure: Error>: Error {
    /// Its index.
    public let item: Int
    /// Why.
    public let error: Failure

    /// A failure of `item`.
    @inlinable
    public init(item: Int, error: Failure) {
        self.item = item
        self.error = error
    }
}

/// Checks every item of `checker`: the largest first on up to `workers` child tasks (so a big one doesn't start last), or in
/// order, in the calling task and without child tasks, when one is enough.
///
/// An item that fails doesn't stop the others. No more workers run than there are items with bytes, and one more for each MiB
/// of them: a worker costs its task and its state.
///
/// - Parameters:
///   - checker: The items, and how to check one.
///   - workers: The most items to check at once; below 1 counts as 1.
/// - Returns: The items that failed, in the items' order: none when every item is intact. `nil` if the calling task was
///   cancelled before every item was checked, so that items nobody looked at never read as intact; a cancellation after the
///   last check changes nothing.
@concurrent @export(implementation)
public func checkEach<Checker: ItemChecker>(_ checker: Checker, workers: Int) async -> [ItemFailure<Checker.Failure>]? {
    var count = 0, withBytes = 0
    var bytes: UInt64 = 0
    for item in 0..<checker.itemCount {
        guard let size = checker.size(of: item) else { continue }
        count &+= 1
        if size > 0 { withBytes &+= 1 }
        // Saturated: a damaged or hostile header claims sizes as large as it likes.
        let (sum, overflow) = bytes.addingReportingOverflow(size)
        bytes = overflow ? .max : sum
    }
    guard count > 0 else { return [] }
    let workers = min(max(workers, 1), max(withBytes, 1), 1 + Int(clamping: bytes >> 20))
    guard workers > 1 else {
        var state = checker.makeState()
        var failures: [ItemFailure<Checker.Failure>] = []
        for item in 0..<checker.itemCount where checker.size(of: item) != nil {
            if Task.isCancelled { return nil }
            switch await checker.check(item, with: &state) {
            case .intact: break
            case let .failed(error): failures.append(ItemFailure(item: item, error: error))
            case .stopped: return nil
            }
        }
        return failures
    }
    // Longest first; the items' order among those of a size.
    var sized: [_SizedItem] = []
    sized.reserveCapacity(count)
    for item in 0..<checker.itemCount {
        if let size = checker.size(of: item) { sized.append(_SizedItem(size: size, item: item)) }
    }
    sized.sort { ($0.size, $1.item) > ($1.size, $0.item) }
    // One object for both closures: what captures only an object needs no box of its own.
    let checks = _Checks(checker: checker, order: sized)
    let results = await _forEachClaimed(sized.count, workers: workers, { _CheckWorker<Checker>(state: checks.checker.makeState()) }, {}, { claim, worker in
        // Cancelled: the claims go on, but nothing more is checked, which the count shows.
        if Task.isCancelled { return }
        let item = checks.order[claim].item
        switch await checks.checker.check(item, with: &worker.state) {
        case .intact: break
        case let .failed(error): worker.result.failures.append(ItemFailure(item: item, error: error))
        case .stopped: return
        }
        worker.result.checked &+= 1
    }, finish: { $0.result }, collects: true)
    guard results.reduce(0, { $0 &+ $1.checked }) == count else { return nil }
    var failures: [ItemFailure<Checker.Failure>] = []
    for result in results where !result.failures.isEmpty {
        failures.append(contentsOf: result.failures)
    }
    failures.sort { $0.item < $1.item }
    return failures
}

/// What a verification's workers share.
@usableFromInline
final class _Checks<Checker: ItemChecker>: Sendable {
    @usableFromInline let checker: Checker
    /// The items in the order they're claimed.
    @usableFromInline let order: [_SizedItem]

    @inlinable
    init(checker: Checker, order: [_SizedItem]) {
        self.checker = checker
        self.order = order
    }
}

/// An item to check and its size.
@usableFromInline
struct _SizedItem: Sendable {
    @usableFromInline let size: UInt64
    @usableFromInline let item: Int

    @inlinable
    init(size: UInt64, item: Int) {
        self.size = size
        self.item = item
    }
}

/// A verification worker: its state, and what it found (merged when the workers are done: no lock an item).
@usableFromInline
struct _CheckWorker<Checker: ItemChecker>: ~Copyable {
    @usableFromInline var state: Checker.State
    @usableFromInline var result = _CheckResult<Checker.Failure>()

    @inlinable
    init(state: consuming Checker.State) {
        self.state = state
    }
}

@usableFromInline
struct _CheckResult<Failure: Error>: Sendable {
    @usableFromInline var failures: [ItemFailure<Failure>] = []
    /// Items checked, failed or intact.
    @usableFromInline var checked = 0

    @inlinable
    init() {}
}

/// Runs `work` alongside `body`, and waits for `work` before returning: when `body` returns, after `work` ends; when
/// `body` throws, after calling `stop` (which makes `work` end early: close the pools or queues it waits on), then
/// waiting for it, then rethrowing.
///
/// ```swift
/// try await withBackgroundWork {
///     await StreamWorkers.run(tables, pool: pool)        // Decodes while planning goes on.
/// } stoppingWith: {
///     pool.close()                                       // Planning failed: the workers' waits end.
///     tables.forEach { $0.fail(.cancelled) }
/// } _: { () throws(ExtractionError) in
///     try await plan(into: &planner)
/// }
/// ```
///
/// `work` runs in a child task, so cancelling the calling task cancels it too (it sees `Task.isCancelled`); `stop`
/// isn't called for that, only for a throw. Work that waits where cancellation can't reach installs its own handler
/// (``forEachClaimed(_:workers:state:onCancel:_:)``'s `onCancel`).
///
/// - Parameters:
///   - work: The background work, started before `body`.
///   - stop: Called on the caller's executor when `body` throws, before waiting for `work`.
///   - body: The foreground work, on the caller's executor.
/// - Returns: What `body` returns.
/// - Throws: What `body` throws, once `work` has ended.
@export(implementation)
public nonisolated(nonsending) func withBackgroundWork<R: ~Copyable, Failure: Error>(
    _ work: sending @escaping () async -> Void,
    stoppingWith stop: () -> Void,
    _ body: () async throws(Failure) -> R
) async throws(Failure) -> R {
    async let background: Void = work()
    let result: R
    do throws(Failure) {
        result = try await body()
    } catch {
        stop()
        await background
        throw error
    }
    await background
    return result
}
