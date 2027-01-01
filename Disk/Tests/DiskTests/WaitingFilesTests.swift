import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// A file system that takes nothing for a while: files wait, and what depends on them, and what doesn't goes on.
///
/// The volume's only slot is held by the test, so nothing an extraction leaves to the file system's lanes is made until it's given back.
/// (An extraction makes its first few files without a lane: how many is its own affair, so nothing here says.)
@Suite(.diskLifetimes) struct WaitingFilesTests {
    /// The only slot of a pool.
    final class HeldSlot: SlotWaiter {
        let slots = VolumeSlots(width: 1)
        let seniority = VolumeSlots.nextSeniority()

        init() { #expect(slots.acquireOrEnqueue(self)) }

        func slotOffered() -> Bool { false }
        func release() { slots.release() }
    }

    static func settings(_ slot: HeldSlot, writers: Int) -> ExtractionSettings {
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.volumeSlots = slot.slots
        return settings
    }

    private static let noise = testBytes(1_200_000, seed: 77, compressible: false), text = testBytes(1_200_000, seed: 78, compressible: true)

    /// Files of about `size` bytes, no two alike (slices of a few bytes made once: making each file's took most of a debug run).
    static func files(_ count: Int, size: Int = 700) -> [[UInt8]] {
        (0..<count).map { Array(($0 % 2 == 0 ? text : noise)[($0 * 401)..<($0 * 401 + size + $0 % 97)]) }
    }

    /// Small files' sources are done with every one of them while the file system takes none: decoding and compressing don't wait for
    /// it. Then every file is made.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 3], [Storage.plain, .compressed(.appleArchive)])
    func sourcesDontWaitForTheFileSystem(_ writers: Int, _ storage: Storage) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files(500)
        let source = GatedSource(files)
        let slot = HeldSlot()
        let progress = ExtractionProgress()
        var settings = Self.settings(slot, writers: writers)
        settings.progress = progress
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        async let extraction = Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "d\(index % 7)/f\(index)", index: index, size: files[index].count, storage: storage)
            }
        }
        await source.events.until { $0.released.count == files.count }
        // What's reported is what's made, not what's waiting.
        #expect(progress.entries < files.count)
        slot.release()
        let report = try await extraction
        #expect(report.failures.isEmpty && report.files == files.count && progress.entries == files.count)
        for index in files.indices {
            #expect(try readItem(at: directory.path("out/d\(index % 7)/f\(index)")).contents == files[index], "\(index)")
        }
    }

    /// What waits is bounded: with little memory for it, a writer waits too, and every file is made in the end.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 2])
    func memoryForWaitingFilesIsBounded(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // 40 MB, where a few are allowed to wait.
        let files = Self.files(40, size: 1_000_000)
        let source = GatedSource(files)
        let slot = HeldSlot()
        var settings = Self.settings(slot, writers: writers)
        settings.waitingBytes = 1 << 20
        let waits = Watched(0)
        settings.onBlockWait = { waits.update { $0 += 1 } }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        async let extraction = Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count)
            }
        }
        await waits.until { $0 > 0 }
        // (However small the setting, some may wait: what the documentation allows is well under half of these.)
        #expect(source.events.value.released.count < files.count)
        slot.release()
        let report = try await extraction
        #expect(report.failures.isEmpty && report.files == files.count)
        for index in files.indices {
            #expect(try readItem(at: directory.path("out/f\(index)")).contents == files[index], "\(index)")
        }
    }

    /// An extraction cancelled, or stopped by a file that fails, while its files wait ends at once, though the file system still takes
    /// nothing (another extraction may hold it): every content is released, and no writer waits for memory for ever.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [true, false], [700, 1_000_000])
    func stoppingDropsWhatWaits(_ cancels: Bool, _ size: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files(size > 100_000 ? 40 : 400, size: size)
        let last = files.count - 1
        // The last file's source waits at its gate, and fails once it's let go.
        let gate = AsyncLatch(count: 1)
        let source = GatedSource(files, gates: [last: gate], failing: cancels ? [] : [last])
        let slot = HeldSlot()
        var settings = Self.settings(slot, writers: 3)
        settings.waitingBytes = size > 100_000 ? 64 << 20 : 0
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let planned = Watched(0)
        let task = Task(executorPreference: OwnThreads.executor) { [settings] in
            try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
                for index in files.indices {
                    planned.update { $0 += 1 }
                    _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count)
                }
            }
        }
        await source.events.until { $0.released.count == last && $0.started.contains(last) }
        if cancels { task.cancel() }
        gate.arrive()
        switch await task.result {
        case .success: Issue.record("an extraction that was stopped succeeded")
        case let .failure(error):
            let error = try #require(error as? ExtractionError<DiskError, DecodingFailure>)
            if cancels {
                #expect(error == .disk(.cancelled), "\(error)")
            } else {
                #expect(error == .source(DecodingFailure(file: last)), "\(error)")
            }
        }
        #expect(source.events.value.released.count == planned.value)
        // What waited was dropped; what's there is whole.
        let tree = try readTree(directory.path("out"))
        #expect(tree.count < files.count)
        for (path, item) in tree {
            #expect(item.contents == files[Int(path.dropFirst())!], "\(path)")
        }
        slot.release()
        await slot.slots.idle()
    }

    /// A later entry at the path of a file that waits replaces it: the planner or its writer waits for the earlier one, whose turn
    /// comes whatever else waits.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 3])
    func aWaitingFileIsReplaced(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files(300)
        let source = GatedSource(files)
        let slot = HeldSlot()
        var settings = Self.settings(slot, writers: writers)
        settings.duplicates = .keepLast
        let waited = Watched(false)
        settings.onJobWait = { _ in waited.update { $0 = true } }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let earlier = 200, replacement = files.count - 1
        async let extraction = Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            for index in 0..<replacement {
                _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count)
            }
            // Its content is in the lanes' hands: its writer is done with it.
            await source.events.until { $0.released.contains(earlier) }
            _ = try await planFile(&planner, "f\(earlier)", index: replacement, size: files[replacement].count)
        }
        await waited.until { $0 }
        slot.release()
        let report = try await extraction
        #expect(report.failures.isEmpty, "\(report.failures)")
        for index in 0..<replacement {
            #expect(try readItem(at: directory.path("out/f\(index)")).contents == files[index == earlier ? replacement : index], "\(index)")
        }
    }

    /// What replaces an earlier file in ``aReplacementWaitsForNoOtherFile(_:_:)``.
    enum Replacement: Sendable, CustomTestStringConvertible {
        /// A large file, once the earlier file's source is done.
        case large
        /// A large file, planned while the earlier file's source is still at it.
        case largeEarly
        /// A small file.
        case small

        var testDescription: String {
            switch self {
            case .large: "large"
            case .largeEarly: "large, early"
            case .small: "small"
            }
        }
    }

    /// A small file X, then a small file Y whose source is held at a gate, then a file that replaces X: it waits for X, and for nothing else
    /// (X's writer kept it for company, went on with Y, and X was made when Y was done, which with one writer was never). The gate opens once
    /// the replacement is under way (a large one planned, a small one's write begun); otherwise only the time limit's cancellation opens it, a
    /// rescue, which fails the test.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [(Replacement.large, 1), (.large, 2), (.large, 4), (.largeEarly, 1), (.largeEarly, 2), (.small, 2), (.small, 4)])
    func aReplacementWaitsForNoOtherFile(_ replacement: Replacement, _ writers: Int) async throws {
        var rescues = 0
        let rounds = 3
        for round in 0..<rounds where !Task.isCancelled {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let size = replacement != .small ? 1_500_003 : 300
            let bytes = testBytes(size, seed: UInt64(round + 5), compressible: true)
            let pieceSize = 100_000
            let pieces = replacement != .small ? stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) } : []
            let gate = AsyncLatch(count: 1)
            let opened = Mutex(false)
            let rescued = Mutex(false)
            @Sendable func open(rescue: Bool) {
                let first = opened.withLock { was -> Bool in
                    defer { was = true }
                    return !was
                }
                guard first else { return }
                if rescue { rescued.withLock { $0 = true } }
                gate.arrive()
            }
            let files = [testBytes(300, seed: 1, compressible: true), testBytes(300, seed: 2, compressible: true), bytes]
            // Under `.largeEarly`, the replaced file is held until someone waits for it.
            let early = AsyncLatch(count: 1)
            let source = GatedSource(
                files, gates: replacement == .largeEarly ? [0: early, 1: gate] : [1: gate], pieces: pieces,
                onStart: { if replacement == .small, $0 == 2 { open(rescue: false) } }
            )
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let target = directory.path("out/x")
            var settings = duplicateSettings(.keepLast, writers: writers)
            settings.fileSystemWidth = 4
            settings.onJobWait = { _ in early.arrive() }
            // A wait that lasts until the gate opens hangs until the time limit cancels the test: that opens it.
            let report = try await withTaskCancellationHandler {
                try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
                    _ = try await planFile(&planner, "x", index: 0, size: 300)
                    _ = try await planFile(&planner, "y", index: 1, size: 300)
                    let started = replacement == .largeEarly ? 0 : 1
                    await source.events.until { $0.started.contains(started) }
                    guard replacement != .small else {
                        _ = try await planFile(&planner, "x", index: 2, size: size)
                        return
                    }
                    let file = try await withPathAsync("x") { path async throws(DiskError) in
                        try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: .plain, first: bytes.span.bytes, minimumPieceSize: pieceSize)
                    }
                    open(rescue: false)
                    var offset = 0
                    for index in pieces.indices {
                        try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                        offset += pieces[index].count
                    }
                }
            } onCancel: {
                early.arrive()
                open(rescue: true)
            }
            if rescued.withLock({ $0 }) {
                rescues += 1
                continue
            }
            #expect(report.failures.isEmpty, "\(report.failures)")
            #expect(try readItem(at: target).contents == bytes)
            #expect(try readItem(at: directory.path("out/y")).contents == files[1])
        }
        #expect(rescues == 0, "the wait lasted until the time limit (the gate opened only then)")
    }

    /// Hard links to files that wait, attributes set after the writers, and a folder's own mode: all after the files are there.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func whatComesAfterTheFilesWaitsForThem() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.files(200)
        let source = GatedSource(files)
        let slot = HeldSlot()
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        async let extraction = Extraction.run(into: destination, source: source, settings: Self.settings(slot, writers: 2)) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            try withPath("locked") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o500)) }
            var last: EntryToken?
            for index in files.indices {
                last = try await planFile(&planner, "locked/f\(index)", index: index, size: files[index].count, hardLinked: index == files.count - 1)
            }
            if let last { try withPath("link") { path throws(DiskError) in try planner.hardLink(path, to: last) } }
        }
        await source.events.until { $0.released.count == files.count }
        slot.release()
        let report = try await extraction
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(try readItem(at: directory.path("out/link")).contents == files[files.count - 1])
        #expect(try readItem(at: directory.path("out/locked")).mode & 0o777 == 0o500)
        #expect(chmod(directory.path("out/locked").path, 0o700) == 0)
    }

    /// Files of every size up to what's written at once, many blocks of them, from several writers over lanes that come and go: each
    /// has its own bytes (memory used again isn't a file's any more).
    @Test(arguments: [(1, 1), (4, 2), (8, 5)])
    func memoryIsUsedAgain(_ writers: Int, _ lanes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let sizes = [0, 1, 15, 16, 4_096, 33_333, 70_000, 500_001, 1_048_576]
        let files = (0..<90).map { index in Array((index % 3 == 0 ? Self.text : Self.noise)[(index * 401)..<(index * 401 + sizes[index % sizes.count])]) }
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.fileSystemWidth = lanes
        settings.waitingBytes = 0
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await Extraction.run(into: destination, source: GatedSource(files), settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "d\(index % 3)/f\(index)", index: index, size: files[index].count, storage: index % 2 == 0 || files[index].count > 100_000 ? .plain : .compressed(.appleArchive))
            }
        }
        #expect(report.files == files.count && report.failures.isEmpty)
        for index in files.indices {
            #expect(try readItem(at: directory.path("out/d\(index % 3)/f\(index)")).contents == files[index], "\(index)")
        }
    }

    /// Several extractions at once on a pool of few slots, with little memory for what waits and many entries at the same paths, a third of
    /// them cancelled partway: each file is its path's last entry, every content is released, and every slot comes back.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: 0..<6)
    func extractionsShareAPool(_ seed: Int) async throws { try await Self.sharedPool(seed) }

    struct Plan: Sendable {
        var paths: [String]
        var files: [[UInt8]]
        var writers: Int
        var lanes: Int
        /// How many of its contents are back when it's cancelled, if it is.
        var cancelAt: Int
        var writes: Int

        init(using random: inout SplitMix64) {
            let count = Int.random(in: 40...400, using: &random), names = max(3, count / Int.random(in: 1...12, using: &random))
            paths = (0..<count).map { _ in
                let name = Int.random(in: 0..<names, using: &random)
                return "d\(name % 5)/f\(name)"
            }
            files = (0..<count).map { index in
                let size = Int.random(in: 0..<20, using: &random) == 0 ? Int.random(in: 500_000...1_048_576, using: &random) : Int.random(in: 0...6_000, using: &random)
                return Array((index % 2 == 0 ? WaitingFilesTests.text : WaitingFilesTests.noise)[(index * 101)..<(index * 101 + size)])
            }
            writers = Int.random(in: 1...8, using: &random)
            lanes = Int.random(in: 1...3, using: &random)
            cancelAt = Int.random(in: 1...count, using: &random)
            writes = Int.random(in: 1...3, using: &random)
        }
    }

    static func sharedPool(_ seed: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var random = SplitMix64(seed: UInt64(seed) &+ 77)
        let slots = VolumeSlots(width: Int.random(in: 1...3, using: &random))
        let cancels = seed % 3 == 2
        let plans = (0..<3).map { _ in Plan(using: &random) }
        try await withThrowingTaskGroup { group in
            for (index, plan) in plans.enumerated() {
                group.addTask(executorPreference: OwnThreads.executor) {
                    let destination = try Destination(directory.filePath("out\(index)"))
                    defer { destination.close() }
                    var settings = ExtractionSettings()
                    settings.writers = plan.writers
                    settings.fileSystemWidth = plan.lanes
                    settings.volumeSlots = slots
                    settings.waitingBytes = 0
                    settings.duplicates = .keepLast
                    let source = ArraySource(plan.files, writesPerFile: plan.writes, yields: seed % 2)
                    let chosen = settings, planned = Watched(0)
                    @Sendable func run() async throws {
                        _ = try await Extraction.run(into: destination, source: source, settings: chosen) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                            for index in plan.paths.indices {
                                planned.update { $0 += 1 }
                                let compresses = index % 3 == 0 && plan.files[index].count < 100_000
                                _ = try await planFile(&planner, plan.paths[index], index: index, size: plan.files[index].count, storage: compresses ? .compressed(.appleArchive) : .plain)
                            }
                        }
                    }
                    if cancels {
                        let task = Task(executorPreference: OwnThreads.executor) { try await run() }
                        await source.released.until { $0 >= plan.cancelAt }
                        task.cancel()
                        // Cancelled, or done before it heard: either way it ends, and what it was given is back.
                        _ = await task.result
                        #expect(source.releaseCount == planned.value, "seed \(seed)")
                        return
                    }
                    try await run()
                    #expect(source.releaseCount == plan.files.count)
                    var last: [String: Int] = [:]
                    for (index, path) in plan.paths.enumerated() {
                        last[path] = index
                    }
                    let tree = try readTree(directory.path("out\(index)"), including: [.contents]).filter { $0.value.kind == .file }
                    #expect(tree.count == last.count)
                    for (path, index) in last where tree[path]?.contents != plan.files[index] {
                        Issue.record("seed \(seed): \(path)")
                    }
                }
            }
            try await group.waitForAll()
        }
        await slots.idle()
        #expect(slots.held == 0 && !slots.hasWaiters)
    }
}

/// The same over many more plans.
@Suite(.bulk) struct WaitingFilesBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: 6..<120)
    func extractionsShareAPool(_ seed: Int) async throws { try await WaitingFilesTests.sharedPool(seed) }
}
