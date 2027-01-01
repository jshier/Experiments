import BytesAsync
public import Disk
import Dispatch
import Synchronization
#if canImport(os)
import os
#endif

/// When an expansion may start, among others in the process: the Unwrap app's, which opens many archives at once
/// (`unwrap`, which expands its archives in turn, admits nothing).
///
/// Two limits, both read from the machine as it runs rather than set for one
/// (Unwrap/RESULTS.md, "many archives at once", has the measurements):
/// - **The destination's container**: expansions on one container share its file system slots (Disk's
///   `VolumeSlots`). The first on a container always starts; others on another container never wait on it.
///   - Behind one of many entries (more than 1,024, or a count not known yet), the next starts once it's past writing
///     (Disk's `finishing` stage), so its passes and publishing overlap the next one's start. File creation limits
///     there: a lone Xcode archive keeps its lanes busy from start to end (since 2027-01-01; before, it left them idle half the
///     time, and yet two at once took as long as two in turn, and four at once 1.15×; in turn, the first is ready at a quarter
///     of the time). Beside it, one archive known to have few entries at a time starts at once, opened with it or
///     later: it runs in the file system slots the large one leaves (Disk's `VolumeSlots` serves older extractions
///     first), so the large one isn't slowed.
///   - Behind one of few entries, more start once it has run for ``Configuration/interval`` and the container's backlog
///     time (Disk's `backlogTime()`) grew by less than ``Configuration/saturatedFraction`` of it: as many as run there
///     already (1, 2, 4, …), so eight archives of a few large files all run within three intervals. Only waiters
///     known to have few entries (``admit(container:estimate:progress:entries:)``'s `entries`) join in such a batch;
///     one of unknown size starts alone and ends it.
/// - **Memory**: each expansion's estimate (``estimate(for:options:)``) must fit what's left of
///   ``Configuration/memory`` (half the machine's by default), the first always admitted and an estimate capped at the
///   whole share, in order (one too large waits at the head; none admitted waits on one that isn't).
///
/// Waiters are evaluated oldest first whenever an expansion ends, and every ``Configuration/interval`` while any wait.
public final class ExpansionAdmission: Sendable {
    /// What admission reads and how often.
    package struct Configuration: Sendable {
        /// The bytes admitted expansions' estimates may add up to.
        package var memory = SystemResources.current.memory / 2
        /// A container's backlog time over the interval, as a fraction of it, past which nothing more starts there.
        package var saturatedFraction = 0.5
        /// How often waiters are evaluated, and how long the last expansion started on a container runs before another
        /// may join it.
        package var interval = Duration.milliseconds(100)
        /// A container's backlog time so far (`VolumeSlots.backlogTime()`): tests give their own.
        package var backlog: @Sendable (VolumeSlots) -> Duration = { $0.backlogTime() }
        /// Monotonic time: tests give their own.
        package var now: @Sendable () -> Duration = { .nanoseconds(Int64(clamping: DispatchTime.now().uptimeNanoseconds)) }
        /// Whether an expansion has begun writing (until it has, its container's backlog says nothing about it): tests
        /// give their own.
        package var isWriting: @Sendable (ExtractionProgress) -> Bool = { $0.entries > 0 || $0.bytes > 0 }
        /// Whether an expansion is past writing its entries (Disk's `finishing` stage or later): tests give their own.
        package var isPastWriting: @Sendable (ExtractionProgress) -> Bool = { progress in
            switch progress.stage {
            case .finishing, .publishing, .discarding, .done: true
            case .preparing, .waiting, .extracting: false
            }
        }

        /// How long an expansion runs before its container's backlog says whether another may join it: one ``interval``
        /// for one of up to 1,024 entries (a few creations can't hold the container for long: eight archives of large files
        /// then all start within three intervals). Longer marks one with more entries, or an unknown count: those are
        /// judged by their stage instead (``isPastWriting``), since a lone Xcode archive never backlogs its lanes yet
        /// gains nothing from company.
        package var settle: @Sendable (ExtractionProgress, Duration) -> Duration = { progress, interval in
            (1...1_024).contains(progress.expectedEntries) ? interval : interval * 10
        }

        /// Whether waiters are evaluated every ``interval`` by a task of the admission's own (tests call ``tick()``).
        package var ticks = true
        /// Called with the counts waiting and running after every change (tests wait on it).
        package var onChange: (@Sendable (_ waiting: Int, _ running: Int) -> Void)?

        package init() {}
    }

    /// An admitted expansion: give it back with ``release(_:)`` when the expansion ends, however it ends.
    public struct Ticket: Sendable {
        fileprivate let id: Int
    }

    private struct Waiter {
        let id: Int
        let container: VolumeSlots?
        let estimate: Int
        let progress: ExtractionProgress?
        /// Its entry count where the archive says before extracting (a compressed file: 1), else `nil`.
        let entries: Int?

        /// Whether it's known to have few entries (up to 1,024): it may join a large one, and others with few.
        var isSmall: Bool { entries.map { (0...1_024).contains($0) } == true }
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct Running {
        let id: Int
        let container: VolumeSlots?
        let estimate: Int
        let admittedAt: Duration
        let progress: ExtractionProgress?
        /// Whether opening its archive said it has few entries (``Waiter/isSmall``).
        let isKnownSmall: Bool
        /// When a tick first saw it writing (its admission, without progress to read).
        var writingSince: Duration?
        /// How long it writes before another may join it on its container (``Configuration/settle``).
        var settle: Duration
    }

    /// A container's backlog time at each tick, as far back as the longest settle: its growth over a window, as a
    /// fraction of the window, is the container's saturation over it (single ticks swing from 0 to 100% while two Xcode
    /// archives share one; a second's growth doesn't).
    private struct History {
        var points: [(at: Duration, backlog: Duration)] = []

        mutating func record(_ backlog: Duration, at now: Duration, keeping span: Duration) {
            points.append((now, backlog))
            // One point at or before the span's start stays, so the whole span can be measured.
            while points.count > 1, now - points[1].at >= span {
                points.removeFirst()
            }
        }

        /// The growth over the last `window` (within `slack` of it), as a fraction of the time; `nil` until the points
        /// reach back that far, or when the two nearest it are further apart (no ticks ran while nothing waited: a
        /// fraction over the whole quiet spell would dilute a saturated last second).
        func fraction(over window: Duration, slack: Duration) -> Double? {
            guard let last = points.last, let start = points.last(where: { last.at - $0.at >= window - slack }) else { return nil }
            let elapsed = last.at - start.at
            guard elapsed > .zero, elapsed <= window + slack * 2 else { return nil }
            return (last.backlog - start.backlog) / elapsed
        }
    }

    private struct State {
        var waiters: [Waiter] = []
        var running: [Running] = []
        var histories: [ObjectIdentifier: History] = [:]
        var memory = 0
        var nextID = 0
        var isTicking = false
        /// Waiters cancelled before they were queued: they return at once when they get there.
        var cancelledEarly: Set<Int> = []
    }

    /// The app's: one for the process, so every expansion is counted.
    public static let shared = ExpansionAdmission()

    package let configuration: Configuration
    private let state = Mutex(State())

    /// An admission reading the machine (``shared`` is the process's; others are for tests of their own).
    public convenience init() {
        self.init(configuration: Configuration())
    }

    package init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Waits until an expansion into a folder on `container`'s volume, needing about `estimate` bytes, may start.
    /// `progress`, the expansion's, says when it begins writing and how many entries it has (until then nothing joins
    /// it on its container); `entries`, its count where the archive says before extracting (a compressed file holds 1):
    /// one of unknown size starts only by itself, never in a batch of small ones.
    ///
    /// - Throws: `CancellationError` when the task is cancelled while waiting (nothing is admitted).
    public func admit(
        container: VolumeSlots?, estimate: Int, progress: ExtractionProgress? = nil, entries: Int? = nil
    ) async throws(CancellationError) -> Ticket {
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        let admitted = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let (resumed, startsTicking, cancelled) = state.withLock { state -> ([CheckedContinuation<Bool, Never>], Bool, Bool) in
                    // Cancelled before it got here (the handler found nothing to remove).
                    if state.cancelledEarly.remove(id) != nil { return ([], false, true) }
                    state.waiters.append(Waiter(id: id, container: container, estimate: estimate, progress: progress, entries: entries, continuation: continuation))
                    let resumed = evaluate(&state)
                    guard configuration.ticks, !state.waiters.isEmpty, !state.isTicking else { return (resumed, false, false) }
                    state.isTicking = true
                    return (resumed, true, false)
                }
                if cancelled {
                    continuation.resume(returning: false)
                    return
                }
                for continuation in resumed {
                    continuation.resume(returning: true)
                }
                changed()
                if startsTicking { startTicking() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else {
                    // Not queued yet, or admitted already (then it's not in `running` as a waiter, and this is moot).
                    if !state.running.contains(where: { $0.id == id }) { state.cancelledEarly.insert(id) }
                    return nil
                }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(returning: false)
            changed()
        }
        guard admitted else { throw CancellationError() }
        return Ticket(id: id)
    }

    /// Runs `body` once an extraction of `archive` into `directory` may start (``admit(container:estimate:progress:entries:)``
    /// with the directory's volume, the archive's estimate and known entry count), `progress` at `.waiting` meanwhile, and
    /// gives its place back when `body` ends: what Unwrap's expansions and `unwrap`'s `expand` and `extract` share.
    /// `body` gets how long it waited.
    ///
    /// - Throws: ``ArchiveError/cancelled`` when cancelled while waiting (nothing made, `progress` `.done`), or `body`'s.
    package func whileAdmitted<R>(
        _ archive: Archive, into directory: FilePath, options: ArchiveOptions, progress: ExtractionProgress,
        _ body: (_ waited: Duration) async throws(ArchiveError) -> R
    ) async throws(ArchiveError) -> R {
        let began = ContinuousClock.now
        // Before anything is made: a waiting extraction cancelled has nothing to discard.
        progress.setStage(.waiting)
        let ticket: Ticket
        do throws(CancellationError) {
            let admitted = try await admit(
                container: VolumeSlots.shared(forDirectoryAt: directory), estimate: Self.estimate(for: archive, options: options), progress: progress,
                // Where opening read it (ZIP, 7z, RAR, LHA, cabinets, one compressed file): a small archive may join a large one.
                entries: archive.knownEntryCount
            )
            // Cancelled as it was admitted: given back before anything is made.
            guard !Task.isCancelled else {
                release(admitted)
                throw CancellationError()
            }
            ticket = admitted
        } catch {
            progress.setStage(.done)
            throw .cancelled
        }
        let waited = ContinuousClock.now - began
        progress.setStage(.preparing)
        defer { release(ticket) }
        return try await body(waited)
    }

    /// The expansion of `ticket` ended: what it held is free for those waiting.
    public func release(_ ticket: Ticket) {
        let resumed = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            guard let index = state.running.firstIndex(where: { $0.id == ticket.id }) else { return [] }
            let running = state.running.remove(at: index)
            state.memory -= running.estimate
            return evaluate(&state)
        }
        for continuation in resumed {
            continuation.resume(returning: true)
        }
        changed()
    }

    /// Samples the containers waited for and evaluates the waiters: every ``Configuration/interval`` while any wait
    /// (by the admission's own task), or by a test. Returns whether any still wait.
    @discardableResult
    package func tick() -> Bool {
        let (resumed, waiting) = state.withLock { state -> ([CheckedContinuation<Bool, Never>], Bool) in
            let now = configuration.now()
            for index in state.running.indices where state.running[index].writingSince == nil {
                // Without progress, never known to be past writing or to have few entries: the next waits for its end.
                guard let progress = state.running[index].progress else { continue }
                let settle = configuration.settle(progress, configuration.interval)
                if settle <= configuration.interval {
                    // A few entries: no wait for its writing (its creations can't hold the container for long).
                    state.running[index].settle = settle
                    state.running[index].writingSince = state.running[index].admittedAt
                } else if configuration.isWriting(progress) {
                    state.running[index].settle = settle
                    state.running[index].writingSince = now
                }
            }
            let span = configuration.interval * 11
            var sampled = Set<ObjectIdentifier>()
            for waiter in state.waiters {
                guard let slots = waiter.container, sampled.insert(ObjectIdentifier(slots)).inserted else { continue }
                state.histories[ObjectIdentifier(slots), default: History()].record(configuration.backlog(slots), at: now, keeping: span)
            }
            let resumed = evaluate(&state)
            if state.waiters.isEmpty { state.isTicking = false }
            return (resumed, !state.waiters.isEmpty)
        }
        for continuation in resumed {
            continuation.resume(returning: true)
        }
        changed()
        Self.log(self)
        return waiting
    }

    /// How many more may start on a container in one evaluation: archives known to have few entries, and others.
    private struct Allowance {
        var small: Int
        var large: Int

        static let none = Allowance(small: 0, large: 0)
    }

    /// Whether `running` is known to have few entries: by the count opening its archive read, or by its progress.
    private func isSmall(_ running: Running) -> Bool {
        running.isKnownSmall || (running.writingSince != nil && running.settle <= configuration.interval)
    }

    /// How many more may start on `container` now, from what runs there before this evaluation: 1 of each when none does.
    ///
    /// While one there with many entries (or an unknown count, or no progress to read) is still writing, no other such,
    /// and one known to have few entries if none of those runs there. Two Xcode archives at once gained nothing over one
    /// after the other (21.6 and 24.8 s as a pair against ~10 s each alone), though one alone leaves its lanes idle and
    /// two-thirds of the cores: what limits is in the file system, where the backlog can't see it.
    ///
    /// Otherwise, when the last to start there has many entries (it's past writing), 1. When it has few, once it has run
    /// for its settle and the container's backlog grew by less than ``Configuration/saturatedFraction`` of that time,
    /// as many as run there (archives of large files double: 1, 2, 4, 8 within three intervals); else none.
    private func allowance(on container: ObjectIdentifier, _ state: borrowing State, now: Duration) -> Allowance {
        let there = state.running.filter { $0.container.map(ObjectIdentifier.init) == container }
        // The last admitted (`running` keeps their order; a batch shares one time).
        guard let latest = there.last else { return Allowance(small: 1, large: 1) }
        // One of many entries (or not yet known to have few) still writing: another such waits for its passes, and one
        // small archive at a time may join it, in the slots it leaves (an older extraction keeps its slots: Disk's
        // `VolumeSlots` offers them oldest first), so it isn't slowed.
        let largeWriting = there.contains { running in
            guard !isSmall(running) else { return false }
            // Without progress: until it ends.
            guard let progress = running.progress else { return true }
            return !configuration.isPastWriting(progress)
        }
        if largeWriting { return Allowance(small: there.contains(where: isSmall) ? 0 : 1, large: 0) }
        // The last admitted has many entries and is past writing.
        guard isSmall(latest) else { return Allowance(small: 1, large: 1) }
        guard let since = latest.writingSince, now - since >= latest.settle else { return .none }
        // Measured since it began writing: within `since`'s tick of the settle.
        guard let fraction = state.histories[container]?.fraction(over: latest.settle, slack: configuration.interval / 2),
              fraction < configuration.saturatedFraction
        else { return .none }
        return Allowance(small: there.count, large: there.count)
    }

    /// Admits the waiters that may start, oldest first; returns their continuations, to resume outside the lock.
    private func evaluate(_ state: inout State) -> [CheckedContinuation<Bool, Never>] {
        let now = configuration.now()
        var resumed: [CheckedContinuation<Bool, Never>] = []
        // Each container's allowance, from the state before this evaluation admits anything: what's admitted now has
        // shown nothing yet.
        var allowances: [ObjectIdentifier: Allowance] = [:]
        // How many each container admitted in this evaluation: one of unknown size goes alone, and ends the batch.
        var batches: [ObjectIdentifier: Int] = [:]
        var index = 0
        while index < state.waiters.count {
            let waiter = state.waiters[index]
            let estimate = min(max(0, waiter.estimate), configuration.memory)
            // Its container first: one held back there is passed over, and the memory rule doesn't make it hold back others
            // (a small archive behind a large one that doesn't fit, waiting on another large one, would wait for both).
            var left: Allowance?
            if let slots = waiter.container {
                let container = ObjectIdentifier(slots)
                let allowance = allowances[container] ?? allowance(on: container, state, now: now)
                allowances[container] = allowance
                guard waiter.isSmall ? allowance.small > 0 : allowance.large > 0 && batches[container, default: 0] == 0 else {
                    index += 1
                    continue
                }
                left = allowance
            }
            // Memory is first come, first served among those that may start: one that doesn't fit holds the rest back.
            if !state.running.isEmpty, state.memory + estimate > configuration.memory { break }
            if let slots = waiter.container, var left {
                let container = ObjectIdentifier(slots)
                if waiter.isSmall {
                    left.small -= 1
                    left.large = max(0, left.large - 1)
                } else {
                    left = .none
                }
                allowances[container] = left
                batches[container, default: 0] += 1
                if !state.running.contains(where: { $0.container.map(ObjectIdentifier.init) == container }) {
                    // The first there: its history starts now.
                    var history = History()
                    history.record(configuration.backlog(slots), at: now, keeping: configuration.interval * 11)
                    state.histories[container] = history
                }
            }
            state.waiters.remove(at: index)
            state.running.append(
                Running(
                    id: waiter.id, container: waiter.container, estimate: estimate, admittedAt: now, progress: waiter.progress,
                    isKnownSmall: waiter.isSmall, writingSince: waiter.isSmall ? now : nil, settle: configuration.interval
                )
            )
            state.memory += estimate
            resumed.append(waiter.continuation)
        }
        return resumed
    }

    /// Tells ``Configuration/onChange``, if set, the counts now.
    private func changed() {
        guard let onChange = configuration.onChange else { return }
        let (waiting, running) = state.withLock { ($0.waiters.count, $0.running.count) }
        onChange(waiting, running)
    }

    private func startTicking() {
        let interval = configuration.interval
        Task.detached(priority: .userInitiated) { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, tick() else { return }
            }
        }
    }

    /// What an expansion of `archive` needs, roughly: its format's decoding memory as configured, and Disk's per
    /// writer buffers (its plan, ~250 bytes an entry, is 40 MB for Xcode's 167 K: left out).
    package static func estimate(for archive: Archive, options: ArchiveOptions) -> Int {
        decodingEstimate(for: archive, options: options) + max(1, options.disk.writers) * (8 << 20) + options.disk.waitingBytes
    }

    /// The decoding's part of ``estimate(for:options:)``: all of it when nothing is written (``ReadingAdmission``).
    static func decodingEstimate(for archive: Archive, options: ArchiveOptions) -> Int {
        switch archive.format {
        // AEA's extraction buffer budget.
        case .appleEncryptedArchive, .appleArchive, .xip, .installerPackage: options.read.bufferBudget ?? options.read.defaultBufferBudget
        // Their decoded chunks, and the dictionary budgets of the stream workers and of the writers.
        case .sevenZip, .rar: options.resources.decodedChunkMemory + 2 * options.resources.dictionaryMemory
        // Two chunks and a decoder's tables a writer, inside what's counted for writers below; nothing else.
        case .lha: 0
        case .tnef: 0
        default: 256 << 20
        }
    }

    #if canImport(os)
    private static let logger = Logger(subsystem: "NativeArchives", category: "admission")
    #endif

    private static func log(_ admission: ExpansionAdmission) {
        #if canImport(os)
        let summary = admission.state.withLock { state in
            "running \(state.running.count) (settles " + state.running.map { "\($0.writingSince == nil ? "-" : "\($0.settle.components.attoseconds / 1_000_000_000_000_000 + $0.settle.components.seconds * 1_000)ms")" }.joined(separator: " ")
                + "), waiting \(state.waiters.count), fractions "
                + state.histories.values.map { history in history.fraction(over: .seconds(1), slack: .milliseconds(50)).map { "\(Int(($0 * 100).rounded()))%" } ?? "-" }.joined(separator: " ")
        }
        logger.debug("\(summary, privacy: .public)")
        #endif
    }
}
