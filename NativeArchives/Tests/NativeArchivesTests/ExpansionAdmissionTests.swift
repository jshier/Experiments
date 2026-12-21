import BytesTesting
import BytesTestSupport
import Disk
import NativeArchives
import Synchronization
import Testing

/// When expansions opened together may start (``ExpansionAdmission``): on an injected clock, backlog, and progress, so
/// nothing waits in real time.
@Suite struct ExpansionAdmissionTests {
    /// An admission whose clock, container backlog, and expansions' writing the test sets.
    final class Harness: Sendable {
        /// What the admission reads, set by the test.
        final class Inputs: Sendable {
            let now = Mutex(Duration.zero)
            let backlog = Mutex(Duration.zero)
            let writing = Mutex(Set<ObjectIdentifier>())
        }

        let inputs = Inputs()
        /// (waiting, running) after every change.
        let counts = Watched((0, 0))
        let admission: ExpansionAdmission

        init(memory: Int = 1 << 40) {
            let inputs = inputs, counts = counts
            var configuration = ExpansionAdmission.Configuration()
            configuration.memory = memory
            configuration.ticks = false
            configuration.now = { inputs.now.withLock { $0 } }
            configuration.backlog = { _ in inputs.backlog.withLock { $0 } }
            configuration.isWriting = { progress in inputs.writing.withLock { $0.contains(ObjectIdentifier(progress)) } }
            configuration.onChange = { waiting, running in counts.update { $0 = (waiting, running) } }
            admission = ExpansionAdmission(configuration: configuration)
        }

        /// Moves the clock on by `step`, the container's backlog by `fraction` of it, and ticks.
        func tick(_ step: Duration = .milliseconds(100), backlogFraction fraction: Double = 0) {
            inputs.now.withLock { $0 += step }
            inputs.backlog.withLock { $0 += step * fraction }
            admission.tick()
        }

        /// Starts an admission and waits until it's queued or admitted (the counts' total grew).
        func start(
            _ container: VolumeSlots?, estimate: Int = 0, progress: ExtractionProgress? = nil, entries: Int? = nil
        ) async -> Task<ExpansionAdmission.Ticket, any Error> {
            let before = counts.value.0 + counts.value.1
            let admission = admission
            let task = Task(executorPreference: OwnThreads.executor) { () async throws -> ExpansionAdmission.Ticket in
                try await admission.admit(container: container, estimate: estimate, progress: progress, entries: entries)
            }
            await counts.until { $0.0 + $0.1 > before }
            return task
        }

        var waiting: Int { counts.value.0 }
        var running: Int { counts.value.1 }
    }

    /// The first is always admitted, even over the memory share; then first come, first served: one that doesn't fit
    /// holds back a smaller one behind it.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func memoryIsFirstComeFirstServed() async throws {
        let harness = Harness(memory: 100)
        let first = await harness.start(nil, estimate: 500)
        let ticket = try await first.admitted
        let large = await harness.start(nil, estimate: 50)
        let small = await harness.start(nil, estimate: 1)
        #expect(harness.waiting == 2)
        #expect(harness.running == 1)
        harness.admission.release(ticket)
        _ = try await large.admitted
        _ = try await small.admitted
        #expect(harness.running == 2)
        #expect(harness.waiting == 0)
    }

    /// Archives of a few entries on one container double while its backlog stays low: 1, 2, 4, then the last.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func fewEntriesDouble() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        var tasks: [Task<ExpansionAdmission.Ticket, any Error>] = []
        for _ in 0..<7 {
            await tasks.append(harness.start(slots, progress: ExtractionProgress(expectedEntries: 1), entries: 1))
        }
        #expect(harness.running == 1)
        for expected in [2, 4, 7] {
            harness.tick()
            #expect(harness.running == expected)
        }
        for task in tasks {
            _ = try await task.admitted
        }
    }

    /// A saturated container admits no more of them, until its backlog stops growing.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aSaturatedContainerWaits() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let first = await harness.start(slots, progress: ExtractionProgress(expectedEntries: 1))
        let second = await harness.start(slots, progress: ExtractionProgress(expectedEntries: 1))
        for _ in 0..<5 {
            harness.tick(backlogFraction: 0.9)
            #expect(harness.running == 1)
        }
        harness.tick(backlogFraction: 0.1)
        #expect(harness.running == 2)
        _ = try await first.admitted
        _ = try await second.admitted
    }

    /// Archives of many entries (or an unknown count) run in turn: the next starts once the last is past writing.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func manyEntriesRunInTurn() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let progresses = (0..<3).map { _ in ExtractionProgress(expectedEntries: 167_000) }
        var tasks: [Task<ExpansionAdmission.Ticket, any Error>] = []
        for progress in progresses {
            await tasks.append(harness.start(slots, progress: progress))
        }
        #expect(harness.running == 1)
        _ = harness.inputs.writing.withLock { $0.insert(ObjectIdentifier(progresses[0])) }
        // Writing, with the lanes keeping up: a lone Xcode archive's backlog stays near zero.
        for _ in 0..<20 {
            harness.tick()
            #expect(harness.running == 1)
        }
        progresses[0].setStage(.finishing)
        harness.tick()
        #expect(harness.running == 2)
        harness.tick()
        #expect(harness.running == 2)
        progresses[1].setStage(.finishing)
        harness.tick()
        #expect(harness.running == 3)
        for task in tasks {
            _ = try await task.admitted
        }
    }

    /// A small archive opened while a large one writes (its count known at open) joins it at once, one at a time, in the
    /// slots the large one leaves; another large one opened meanwhile waits for the first's passes.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aSmallArchiveJoinsALargeOneWriting() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let large = ExtractionProgress(expectedEntries: 167_000)
        _ = try await harness.start(slots, progress: large).admitted
        _ = harness.inputs.writing.withLock { $0.insert(ObjectIdentifier(large)) }
        harness.tick()
        let nextLarge = await harness.start(slots, progress: ExtractionProgress())
        #expect(harness.running == 1)
        let small = try await harness.start(slots, progress: ExtractionProgress(), entries: 10).admitted
        #expect(harness.running == 2)
        let secondSmall = await harness.start(slots, progress: ExtractionProgress(), entries: 10)
        harness.tick()
        #expect(harness.running == 2)
        harness.admission.release(small)
        _ = try await secondSmall.admitted
        #expect(harness.running == 2)
        #expect(harness.waiting == 1)
        large.setStage(.finishing)
        harness.tick()
        _ = try await nextLarge.admitted
        #expect(harness.running == 3)
    }

    /// One that ends before it writes anything (a failure, a cancellation) lets the next start.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func anExpansionEndingEarlyLetsTheNextStart() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let first = await harness.start(slots, progress: ExtractionProgress())
        let ticket = try await first.admitted
        let second = await harness.start(slots, progress: ExtractionProgress())
        harness.tick()
        #expect(harness.waiting == 1)
        harness.admission.release(ticket)
        _ = try await second.admitted
        #expect(harness.running == 1)
    }

    /// Containers don't wait on each other.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func otherContainersStartAtOnce() async throws {
        let harness = Harness()
        let first = await harness.start(VolumeSlots(width: 2), progress: ExtractionProgress(expectedEntries: 167_000))
        let second = await harness.start(VolumeSlots(width: 2), progress: ExtractionProgress(expectedEntries: 167_000))
        _ = try await first.admitted
        _ = try await second.admitted
        #expect(harness.running == 2)
    }

    /// A waiter cancelled returns `CancellationError` at once, admitted to nothing; one cancelled before it got to
    /// wait does too.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func cancelledWaitersAreAdmittedToNothing() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let first = await harness.start(slots, progress: ExtractionProgress())
        let ticket = try await first.admitted
        let waiting = await harness.start(slots, progress: ExtractionProgress())
        #expect(harness.waiting == 1)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.admitted }
        #expect(harness.waiting == 0)
        harness.admission.release(ticket)
        #expect(harness.running == 0)

        let gate = Watched(false)
        let admission = harness.admission
        let early = Task(executorPreference: OwnThreads.executor) { () async throws -> ExpansionAdmission.Ticket in
            await gate.until { $0 }
            return try await admission.admit(container: slots, estimate: 0)
        }
        early.cancel()
        gate.update { $0 = true }
        await #expect(throws: CancellationError.self) { _ = try await early.admitted }
        #expect(harness.running == 0)
        #expect(harness.waiting == 0)
    }

    /// Behind archives of few entries, ones of unknown size start one at a time, never in a doubling batch (four Xcode
    /// archives behind four small ones would start together).
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func unknownSizesNeverStartInABatch() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        var tasks: [Task<ExpansionAdmission.Ticket, any Error>] = []
        await tasks.append(harness.start(slots, progress: ExtractionProgress(expectedEntries: 1), entries: 1))
        await tasks.append(harness.start(slots, progress: ExtractionProgress(expectedEntries: 1), entries: 1))
        harness.tick()
        #expect(harness.running == 2)
        for _ in 0..<3 {
            await tasks.append(harness.start(slots, progress: ExtractionProgress()))
        }
        // Two small ones run with the lanes keeping up: a doubling step would admit two; one of unknown size goes alone.
        harness.tick()
        #expect(harness.running == 3)
        // Then the many-entry rule: none until it's past writing.
        harness.tick()
        #expect(harness.running == 3)
        for task in tasks.prefix(3) {
            _ = try await task.admitted
        }
        for task in tasks.dropFirst(3) {
            task.cancel()
        }
    }

    /// Without progress to read, nothing says the last admitted is past writing or has few entries: the next waits for
    /// it to end, however quiet the container.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func withoutProgressTheNextWaitsForTheFirst() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let first = try await harness.start(slots).admitted
        let second = await harness.start(slots)
        for _ in 0..<12 {
            harness.tick()
            #expect(harness.running == 1)
        }
        harness.admission.release(first)
        _ = try await second.admitted
        #expect(harness.running == 1)
    }

    /// A waiter its container holds back doesn't hold back others by not fitting in memory: a small archive joins a large
    /// one writing though another large one that doesn't fit waits ahead of it.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aWaiterHeldByItsContainerDoesNotHoldMemoryOrder() async throws {
        let harness = Harness(memory: 100)
        let slots = VolumeSlots(width: 2)
        let large = ExtractionProgress(expectedEntries: 167_000)
        _ = try await harness.start(slots, estimate: 60, progress: large).admitted
        _ = harness.inputs.writing.withLock { $0.insert(ObjectIdentifier(large)) }
        let nextLarge = await harness.start(slots, estimate: 60, progress: ExtractionProgress())
        let small = await harness.start(slots, estimate: 10, progress: ExtractionProgress(), entries: 10)
        _ = try await small.admitted
        #expect(harness.running == 2)
        #expect(harness.waiting == 1)
        nextLarge.cancel()
    }

    /// After a quiet spell with no ticks (nothing waited), a saturated container isn't read as idle from the backlog
    /// averaged over the whole spell: the fraction needs points as close as its window.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aQuietSpellDoesNotDiluteTheBacklog() async throws {
        let harness = Harness()
        let slots = VolumeSlots(width: 2)
        let first = await harness.start(slots, progress: ExtractionProgress(expectedEntries: 10), entries: 10)
        _ = try await first.admitted
        // A minute passes with no waiter: saturated over its last five seconds.
        harness.inputs.now.withLock { $0 += .seconds(60) }
        harness.inputs.backlog.withLock { $0 += .seconds(5) }
        let second = await harness.start(slots, progress: ExtractionProgress(expectedEntries: 10), entries: 10)
        harness.tick(backlogFraction: 1)
        #expect(harness.running == 1)
        harness.tick(backlogFraction: 1)
        #expect(harness.running == 1)
        harness.tick(backlogFraction: 0)
        #expect(harness.running == 2)
        _ = try await second.admitted
    }
}

extension Task where Success == ExpansionAdmission.Ticket, Failure == any Error {
    /// Its ticket, the admission cancelled when the test is (its time limit): a test whose waiter is never admitted
    /// fails instead of waiting on the unstructured task forever.
    var admitted: ExpansionAdmission.Ticket {
        get async throws {
            try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
        }
    }
}
