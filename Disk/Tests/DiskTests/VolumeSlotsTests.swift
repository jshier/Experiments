import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// A container's file system slots shared by extractions (``VolumeSlots``): never more held than its width, handed
/// between extractions, never left free while something waits.
@Suite(.diskLifetimes) struct VolumeSlotsTests {
    /// A waiter that takes or declines what it's offered, and counts.
    final class Waiter: SlotWaiter {
        let takes: Bool
        /// In the order made, as an extraction's lanes take theirs.
        let seniority = VolumeSlots.nextSeniority()
        let offers = Atomic<Int>(0)

        init(takes: Bool) {
            self.takes = takes
        }

        func slotOffered() -> Bool {
            offers.add(1, ordering: .relaxed)
            return takes
        }
    }

    @Test func containersAreKeyedByTheirWholeDisk() {
        #expect(VolumeSlots.containerKey(device: "/dev/disk3s5", fileSystemID: (1, 2)) == "disk3")
        #expect(VolumeSlots.containerKey(device: "/dev/disk3s1s1", fileSystemID: (1, 2)) == "disk3")
        #expect(VolumeSlots.containerKey(device: "/dev/disk12", fileSystemID: (1, 2)) == "disk12")
        #expect(VolumeSlots.containerKey(device: "//guest@server/share", fileSystemID: (7, 9)) == "fsid:7:9")
        #expect(VolumeSlots.containerKey(device: "/dev/diskless", fileSystemID: (7, 9)) == "fsid:7:9")
    }

    /// Two folders of one volume get one pool.
    @Test func foldersOfOneVolumeShareAPool() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.path("b"), withIntermediateDirectories: true)
        let first = try #require(VolumeSlots.shared(forDirectoryAt: directory.filePath("a")))
        let second = try #require(VolumeSlots.shared(forDirectoryAt: directory.filePath("b")))
        #expect(first === second)
        #expect(first.width == VolumeSlots.defaultWidth)
        #expect(VolumeSlots.defaultWidth >= DiskDefaults.fileSystemWidth)
        #expect(VolumeSlots.defaultWidth >= DiskDefaults.passWidth)
    }

    /// Waiters are offered slots oldest first; one that declines passes it on; with none left it's free again.
    @Test func releasesGoToTheOldestWaiterThatTakesThem() {
        let slots = VolumeSlots(width: 1)
        let holder = Waiter(takes: true)
        #expect(slots.acquireOrEnqueue(holder))
        let declining = Waiter(takes: false), first = Waiter(takes: true), second = Waiter(takes: true)
        #expect(!slots.acquireOrEnqueue(declining))
        #expect(!slots.acquireOrEnqueue(first))
        #expect(!slots.acquireOrEnqueue(second))
        #expect(slots.hasWaiters)
        slots.release()
        #expect(declining.offers.load(ordering: .relaxed) == 1)
        #expect(first.offers.load(ordering: .relaxed) == 1)
        #expect(second.offers.load(ordering: .relaxed) == 0)
        #expect(slots.held == 1)
        slots.release()
        #expect(second.offers.load(ordering: .relaxed) == 1)
        #expect(!slots.hasWaiters)
        slots.release()
        #expect(slots.held == 0)
        // Free: the next acquire takes it without queuing.
        #expect(slots.acquireOrEnqueue(Waiter(takes: true)))
        #expect(slots.peakHeld == 1)
    }

    /// The queue grows past its first capacity and keeps its order.
    @Test func manyWaitersKeepTheirOrder() {
        let slots = VolumeSlots(width: 1)
        #expect(slots.acquireOrEnqueue(Waiter(takes: true)))
        let waiters = (0..<37).map { _ in Waiter(takes: true) }
        for waiter in waiters {
            #expect(!slots.acquireOrEnqueue(waiter))
        }
        for (index, waiter) in waiters.enumerated() {
            slots.release()
            #expect(waiter.offers.load(ordering: .relaxed) == 1, "\(index)")
            #expect(waiters[(index + 1)...].allSatisfy { $0.offers.load(ordering: .relaxed) == 0 }, "\(index)")
        }
        slots.release()
        #expect(slots.held == 0)
    }

    static func files(_ count: Int, seed: UInt64) -> [(path: String, bytes: [UInt8])] {
        (0..<count).map { index in
            ("d\(index % 16)/f\(index)", testBytes(100 + index % 3_000, seed: seed &+ UInt64(index), compressible: index % 2 == 0))
        }
    }

    static func expectTree(_ url: URL, _ entries: [(path: String, bytes: [UInt8])]) throws {
        let tree = try readTree(url)
        let files = tree.filter { $0.value.kind == .file }
        #expect(files.count == entries.count)
        for entry in entries {
            #expect(files[entry.path]?.contents == entry.bytes, "\(entry.path)")
        }
    }

    /// Extractions at once on one pool never hold more slots than it has, each with lanes as wide as the pool; every
    /// tree is complete and every slot is back at the end.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 2])
    func extractionsShareThePool(_ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: width)
        let sets = (0..<4).map { Self.files(500, seed: UInt64($0) << 20) }
        try await withThrowingTaskGroup { group in
            for (index, entries) in sets.enumerated() {
                group.addTask(executorPreference: OwnThreads.executor) {
                    let destination = try Destination(directory.filePath("out\(index)"))
                    defer { destination.close() }
                    var settings = ExtractionSettings()
                    settings.writers = 6
                    settings.fileSystemWidth = width
                    settings.volumeSlots = slots
                    try await extract(entries, into: destination, options: settings, storage: index % 2 == 0 ? .plain : .compressed(.appleArchive))
                }
            }
            try await group.waitForAll()
        }
        #expect(slots.peakHeld <= width)
        await slots.idle()
        #expect(slots.held == 0)
        #expect(!slots.hasWaiters)
        for (index, entries) in sets.enumerated() {
            try Self.expectTree(directory.path("out\(index)"), entries)
        }
        // Six writers on lanes one or two wide: jobs waited for lanes.
        #expect(slots.backlogTime() > .zero)
    }

    /// A container's pool leaves a slot beside one extraction's lanes, all busy, for another started later.
    @Test func theDefaultWidthLeavesASlotBesideOneExtraction() {
        #expect(VolumeSlots.defaultWidth > DiskDefaults.fileSystemWidth)
        #expect(VolumeSlots.defaultWidth >= DiskDefaults.passWidth)
    }

    /// Older extractions are offered slots first, whatever order they queued in.
    @Test func olderWaitersAreOfferedSlotsFirst() {
        let slots = VolumeSlots(width: 1)
        let older = Waiter(takes: true), younger = Waiter(takes: true)
        #expect(slots.acquireOrEnqueue(Waiter(takes: true)))
        #expect(!slots.acquireOrEnqueue(younger))
        #expect(slots.hasWaiter(olderThan: .max))
        #expect(!slots.hasWaiter(olderThan: younger.seniority))
        #expect(!slots.acquireOrEnqueue(older))
        #expect(slots.hasWaiter(olderThan: younger.seniority))
        slots.release()
        #expect(older.offers.load(ordering: .relaxed) == 1)
        #expect(younger.offers.load(ordering: .relaxed) == 0)
        slots.release()
        #expect(younger.offers.load(ordering: .relaxed) == 1)
        slots.release()
        #expect(slots.held == 0)
    }

    /// Extracts `entries` into `name` with `settings`, recording `name` in `finished` when done.
    private static func extractRecording(
        _ entries: [(path: String, bytes: [UInt8])], source: ArraySource? = nil, named name: String, in directory: TemporaryDirectory,
        settings: ExtractionSettings, finished: Finished, between: (@Sendable (Int) async -> Void)? = nil
    ) async throws {
        let destination = try Destination(directory.filePath(name))
        defer { destination.close() }
        let source = source ?? ArraySource(entries.map(\.bytes))
        _ = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, entry) in entries.enumerated() {
                await between?(index)
                _ = try await planFile(&planner, entry.path, index: index, size: entry.bytes.count)
            }
        }
        finished.names.withLock { $0.append(name) }
        finished.count.update { $0 += 1 }
    }

    /// The order extractions finished in.
    final class Finished: Sendable {
        let names = Mutex<[String]>([])
        /// How many have: what a test waits for.
        let count = Watched(0)
    }

    /// A younger extraction runs in the slots an older one leaves: beside a large one using one of two slots, a small one
    /// started later finishes first. (The large one plans its last file only once the small one is done, however fast the
    /// volume: a small one that had to wait for it would never finish.)
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aYoungerExtractionTakesTheSlotsLeft() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 2)
        let large = Self.files(4_000, seed: 1), small = Self.files(40, seed: 99)
        let largeSource = ArraySource(large.map(\.bytes))
        let finished = Finished()
        var settings = ExtractionSettings()
        settings.writers = 8
        settings.fileSystemWidth = 1
        settings.volumeSlots = slots
        try await withThrowingTaskGroup { [settings] group in
            group.addTask(executorPreference: OwnThreads.executor) {
                try await Self.extractRecording(large, source: largeSource, named: "large", in: directory, settings: settings, finished: finished) { index in
                    if index == 3_999 { await finished.count.until { $0 == 1 } }
                }
            }
            group.addTask(executorPreference: OwnThreads.executor) {
                await largeSource.released.until { $0 >= 300 }
                try await Self.extractRecording(small, named: "small", in: directory, settings: settings, finished: finished)
            }
            try await group.waitForAll()
        }
        #expect(finished.names.withLock { $0 } == ["small", "large"])
        await slots.idle()
        #expect(slots.held == 0)
        try Self.expectTree(directory.path("large"), large)
        try Self.expectTree(directory.path("small"), small)
    }

    /// A younger extraction never takes an older one's slot: with the only slot busy with a long queue, one started later
    /// waits for the queue to end (an expansion opened later doesn't slow one running): the older one's lane never hands
    /// its slot over. (Which finishes first isn't promised: a volume faster than the older one's writers runs its queue
    /// dry, as Linux's does, and the slot is then the younger one's.)
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aYoungerExtractionWaitsForAFullPool() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 1)
        // Too few files for the younger one's lane to reach its own share of jobs, and hand its slot to the older.
        let large = Self.files(4_000, seed: 2), small = Self.files(10, seed: 98)
        let largeSource = ArraySource(large.map(\.bytes))
        let finished = Finished()
        var settings = ExtractionSettings()
        settings.writers = 8
        settings.fileSystemWidth = 1
        settings.volumeSlots = slots
        try await withThrowingTaskGroup { [settings] group in
            group.addTask(executorPreference: OwnThreads.executor) {
                try await Self.extractRecording(large, source: largeSource, named: "large", in: directory, settings: settings, finished: finished)
            }
            group.addTask(executorPreference: OwnThreads.executor) {
                await largeSource.released.until { $0 >= 300 }
                try await Self.extractRecording(small, named: "small", in: directory, settings: settings, finished: finished)
            }
            try await group.waitForAll()
        }
        #expect(slots.handOvers == 0)
        #expect(finished.names.withLock { $0.count } == 2)
        await slots.idle()
        try Self.expectTree(directory.path("large"), large)
        try Self.expectTree(directory.path("small"), small)
    }

    /// An older extraction whose lane ended (its queue ran dry) gets a slot back from a younger one holding it, within the
    /// younger one's share of jobs: it finishes first though the younger one has thousands of files queued.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func anOlderExtractionGetsItsSlotBack() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 1)
        let older = Self.files(40, seed: 97), younger = Self.files(4_000, seed: 3)
        let youngerSource = ArraySource(younger.map(\.bytes))
        let olderStarted = Watched(false)
        let finished = Finished()
        var settings = ExtractionSettings()
        settings.writers = 8
        settings.fileSystemWidth = 1
        settings.volumeSlots = slots
        try await withThrowingTaskGroup { [settings] group in
            group.addTask(executorPreference: OwnThreads.executor) {
                // Its first file planned (its lanes made: the older), then nothing until the younger one is under way.
                try await Self.extractRecording(older, named: "older", in: directory, settings: settings, finished: finished) { index in
                    guard index == 1 else { return }
                    olderStarted.update { $0 = true }
                    await youngerSource.released.until { $0 >= 300 }
                }
            }
            group.addTask(executorPreference: OwnThreads.executor) {
                await olderStarted.until { $0 }
                try await Self.extractRecording(younger, source: youngerSource, named: "younger", in: directory, settings: settings, finished: finished)
            }
            try await group.waitForAll()
        }
        #expect(finished.names.withLock { $0 } == ["older", "younger"])
        await slots.idle()
        #expect(slots.held == 0)
        try Self.expectTree(directory.path("older"), older)
        try Self.expectTree(directory.path("younger"), younger)
    }

    /// Extractions cancelled at different points while others run on a narrow pool: every one ends (no slot is lost,
    /// no waiter is stranded), the others' trees are complete, and every slot is back.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [1, 2])
    func cancellingSomeLeavesTheOthersTheirSlots(_ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: width)
        let count = 8
        let sets = (0..<count).map { Self.files(400, seed: UInt64($0) << 24) }
        let sources = sets.map { ArraySource($0.map(\.bytes), yields: 2) }
        var settings = ExtractionSettings()
        settings.writers = 4
        settings.fileSystemWidth = 2
        settings.volumeSlots = slots
        let cancelled = Set([1, 4, 6])
        let tasks = sets.indices.map { [settings] index in
            Task(executorPreference: OwnThreads.executor) {
                let destination = try Destination(directory.filePath("out\(index)"))
                defer { destination.close() }
                let entries = sets[index]
                _ = try await Extraction.run(into: destination, source: sources[index], settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    for (file, entry) in entries.enumerated() {
                        _ = try await planFile(&planner, entry.path, index: file, size: entry.bytes.count)
                    }
                }
            }
        }
        for index in cancelled.sorted() {
            // Each cancelled after a different share of its files was written.
            await sources[index].released.until { $0 >= 40 * index }
            tasks[index].cancel()
        }
        for (index, task) in tasks.enumerated() {
            let result = await task.result
            if cancelled.contains(index) {
                // Cancelled, or done before the cancellation landed: either way it ended.
                continue
            }
            try result.get()
            try Self.expectTree(directory.path("out\(index)"), sets[index])
        }
        await slots.idle()
        #expect(slots.held == 0)
        #expect(!slots.hasWaiters)
        #expect(slots.peakHeld <= width)
        // Only the destinations' own, until closed: every extraction closed what it opened.
        #expect(OpenFiles.paths(under: directory.url).isEmpty)
    }

    /// A lone writer's jobs, one after another, barely wait for a lane: a pool's backlog time grows with lanes that
    /// can't keep up, not with work done.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func aLoneWriterBarelyBacklogs() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 2)
        let entries = Self.files(300, seed: 5)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var settings = ExtractionSettings()
        settings.writers = 1
        settings.fileSystemWidth = 2
        settings.volumeSlots = slots
        let start = ContinuousClock.now
        try await extract(entries, into: destination, options: settings)
        let elapsed = ContinuousClock.now - start
        // One job in flight at a time: any backlog is a job submitted as the last one's lane was ending.
        #expect(slots.backlogTime() < elapsed / 4, "\(slots.backlogTime()) of \(elapsed)")
        await slots.idle()
        #expect(slots.held == 0)
    }
}

extension VolumeSlotsTests {
    /// Backlog time grows while a backlog runs, never goes back, and stops when it ends.
    @Test func backlogTimeCountsRunningBacklogsAndStops() {
        let slots = VolumeSlots(width: 2)
        #expect(slots.backlogTime() == .zero)
        let first = slots.backlogBegan(), second = slots.backlogBegan()
        var last = slots.backlogTime()
        for _ in 0..<1_000 {
            let now = slots.backlogTime()
            #expect(now >= last)
            last = now
        }
        slots.backlogEnded(startedAt: first)
        slots.backlogEnded(startedAt: second)
        let ended = slots.backlogTime()
        #expect(ended >= last)
        #expect(slots.backlogTime() == ended)
        // Far below a wrapped total (which would read as centuries).
        #expect(ended < .seconds(60))
    }

    /// Once extractions on a pool end, its backlog time stops growing: no backlog was left begun (the admission would
    /// read the container as saturated forever).
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func backlogTimeStopsWhenExtractionsEnd() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 1)
        try await withThrowingTaskGroup { group in
            for index in 0..<3 {
                group.addTask(executorPreference: OwnThreads.executor) {
                    let destination = try Destination(directory.filePath("out\(index)"))
                    defer { destination.close() }
                    var settings = ExtractionSettings()
                    settings.writers = 6
                    settings.fileSystemWidth = 1
                    settings.volumeSlots = slots
                    try await extract(Self.files(400, seed: UInt64(index) << 16), into: destination, options: settings)
                }
            }
            try await group.waitForAll()
        }
        await slots.idle()
        let first = slots.backlogTime()
        #expect(first > .zero)
        #expect(slots.backlogTime() == first)
    }

    /// Lanes asked for wider than the pool get the pool's width: never more slots held, and the extraction completes.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func lanesWiderThanThePoolAreCapped() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let slots = VolumeSlots(width: 2)
        let entries = Self.files(600, seed: 77)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var settings = ExtractionSettings()
        settings.writers = 12
        settings.fileSystemWidth = 8
        settings.volumeSlots = slots
        try await extract(entries, into: destination, options: settings)
        await slots.idle()
        #expect(slots.peakHeld <= 2)
        #expect(!slots.hasWaiters)
        try Self.expectTree(directory.path("out"), entries)
    }
}
