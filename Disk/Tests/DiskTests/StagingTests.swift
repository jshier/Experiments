import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// Staging directories: discarded at once (removed in the background), named so a sweep takes only what an ended
/// process of this Mac left, short enough for any archive's name; and the progress stages and readings around them.
@Suite(.diskLifetimes) struct StagingTests {
    /// What's in `directory` (names, `readdir`'s order sorted).
    private static func names(in directory: TemporaryDirectory) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).sorted()
    }

    /// A staging directory holding `count` files in a read-only directory.
    private static func filledStaging(for final: FilePath, count: Int) throws -> Destination {
        let staging = try Destination.staging(for: final)
        var writer = FileWriter(staging)
        for index in 0..<count {
            try withPath("tree/file\(index)") { try writer.writeFile($0, contents: ([UInt8(truncatingIfNeeded: index)] as [UInt8]).span.bytes) }
        }
        try withPath("tree") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o500)) }
        return staging
    }

    /// Discarding returns with the staging name gone and nothing visible left; the tree, set aside under a hidden
    /// `.discarded-` name, is gone once its removal finishes.
    @Test func discardSetsTheTreeAsideAtOnce() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try Self.filledStaging(for: directory.filePath("Archive"), count: 200)
        let stagingName = staging.path.lastComponent!.string
        let removal = try #require(staging.discard())
        let left = try Self.names(in: directory)
        #expect(!left.contains(stagingName))
        #expect(left.allSatisfy { $0.hasPrefix(".Archive.discarded-") }, "\(left)")
        // Any number of tasks wait on one removal.
        async let first: Void = removal.wait()
        async let second: Void = removal.wait()
        _ = await (first, second)
        #expect(removal.isFinished)
        #expect(try Self.names(in: directory).isEmpty)
    }

    /// Names: the rightmost marker of either kind decides (an archive named `Notes.partial-1`), and truncation keeps a
    /// character that ends exactly at the cut but drops one cut short.
    @Test func namesParseAndTruncate() {
        let host = StagingName.hostTag
        let parsed = StagingName.parse(Array(".Notes.partial-1.discarded-\(host).99998.1f.abc".utf8))
        #expect(parsed?.host == host && parsed?.pid == 99998 && parsed?.start == 0x1F)
        #expect(StagingName.parse(Array(".Notes.partial-1.zip".utf8)) == nil)
        // 123 ASCII bytes and 語 (3 bytes) end at byte 126: kept. One more ASCII byte, and 語 is cut: dropped.
        let whole = String(repeating: "a", count: 123) + "語語"
        #expect(String(decoding: StagingName.make(base: whole, kind: StagingName.partial), as: UTF8.self).hasPrefix("." + String(repeating: "a", count: 123) + "語.partial-"))
        let cut = String(repeating: "a", count: 124) + "語"
        #expect(String(decoding: StagingName.make(base: cut, kind: StagingName.partial), as: UTF8.self).hasPrefix("." + String(repeating: "a", count: 124) + ".partial-"))
    }

    /// A removal empties the directory it holds and removes its name only while the name is still that directory:
    /// another directory renamed into its place in between (by another user of a shared parent) is left whole.
    @Test func removalLeavesADirectorySwappedIntoItsName() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // The victim empty: only the inode check keeps it (`rmdir` would take an empty one).
        for name in ["held/a", "victim"] {
            try FileManager.default.createDirectory(at: directory.path(name), withIntermediateDirectories: true)
        }
        let held = open(directory.path("held").path(percentEncoded: false), O_RDONLY | O_DIRECTORY)
        let parent = open(directory.url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY)
        defer {
            close(held)
            close(parent)
        }
        try FileManager.default.moveItem(at: directory.path("held"), to: directory.path("moved"))
        try FileManager.default.moveItem(at: directory.path("victim"), to: directory.path("held"))
        TreeRemoval.remove(held: held, name: Array("held".utf8), in: parent)
        #expect(FileManager.default.fileExists(atPath: directory.path("held").path(percentEncoded: false)))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("moved").path(percentEncoded: false)).isEmpty)
    }

    /// The deepest tree an `EntryPath` can make (512 levels: 1,023 bytes), with siblings, files, a read-only directory,
    /// and a locked file on the way, staged in `staging`: the deepest directory's path.
    private static func deepTree(in staging: Destination) throws -> String {
        let deepest = (0..<512).map { _ in "d" }.joined(separator: "/")
        try withPath(deepest) { try staging.makeDirectory($0) }
        var writer = FileWriter(staging)
        for level in stride(from: 0, to: 512, by: 37) {
            let prefix = (0..<level).map { _ in "d/" }.joined()
            try withPath(prefix + "file") { try writer.writeFile($0, contents: ([1, 2] as [UInt8]).span.bytes) }
            try withPath(prefix + "e/x") { try writer.writeFile($0, contents: ([3] as [UInt8]).span.bytes) }
            try withPath(prefix + "e") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o500)) }
        }
        let nearlyDeepest = (0..<505).map { _ in "d/" }.joined()
        try withPath(nearlyDeepest + "locked") { try writer.writeFile($0, contents: ([4] as [UInt8]).span.bytes, metadata: EntryMetadata(flags: FileFlags.immutable.rawValue)) }
        return deepest
    }

    /// A tree as deep as a path can make is removed whole without recursing (a removal runs on a queue's 512 KB
    /// stack, which one frame per level overflowed at about 380 levels) and with at most `descriptorBudget` of its
    /// directories open (an app's soft limit is 256 descriptors: one per level left it all there).
    @Test func deepTreesAreRemovedWithinADescriptorBudget() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for budget in [1, 3, TreeRemoval.defaultDescriptorBudget] {
            let staging = try Destination.staging(for: directory.filePath("Deep"))
            _ = try Self.deepTree(in: staging)
            let name = Array(staging.path.lastComponent!.string.utf8)
            let held = open(staging.path.string, O_RDONLY | O_DIRECTORY)
            let parent = open(directory.url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY)
            staging.close()
            #if DEBUG
            // Debug builds record the descriptors opened and closed.
            let faults = SyscallFaults()
            faults.run { TreeRemoval.remove(held: held, name: name, in: parent, descriptorBudget: budget) }
            // The levels within the budget, the removal's own descriptor of the top, one being opened, and one for a
            // locked item's flags.
            #expect(faults.mostOpen <= budget + 3, "budget \(budget): \(faults.mostOpen) open at once")
            #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty)
            #else
            TreeRemoval.remove(held: held, name: name, in: parent, descriptorBudget: budget)
            #endif
            close(held)
            close(parent)
            #expect(try Self.names(in: directory).isEmpty, "budget \(budget)")
        }
    }

    /// `discard()` of the deepest tree: removed on the removal queue's thread.
    @Test func discardsADeepTree() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try Destination.staging(for: directory.filePath("Deep"))
        _ = try Self.deepTree(in: staging)
        await staging.discard()?.wait()
        #expect(try Self.names(in: directory).isEmpty)
    }

    /// A name too long for a staging directory's suffix (`NAME_MAX` is 255 bytes) is truncated at a character, so
    /// staging, publishing, and discarding all work.
    @Test func longNamesFit() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // 84 characters of 3 bytes each: 252 bytes, within `NAME_MAX` alone, not with a suffix.
        let long = String(repeating: "語", count: 84)
        let staging = try Destination.staging(for: directory.filePath(long))
        let name = staging.path.lastComponent!.string
        #expect(name.utf8.count <= 255 && name.hasPrefix(".語"))
        var writer = FileWriter(staging)
        try withPath("file") { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes) }
        await staging.discard()?.wait()
        let again = try Destination.staging(for: directory.filePath(long))
        #expect(try again.publish(as: directory.filePath(long)).lastComponent?.string == long)
    }

    /// The sweep removes staging and discarded directories an ended process of this Mac left (a dead PID, or a live
    /// PID with another start time: reused), and nothing else: another Mac's, a live process's (this one's), a file
    /// with such a name, a name that isn't one.
    @Test func sweepTakesOnlyWhatAnEndedProcessLeft() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let host = StagingName.hostTag
        guard case let .running(ownStart) = StagingName.state(of: getpid()) else {
            Issue.record("this process's state")
            return
        }
        let start = String(ownStart, radix: 16)
        let swept = [
            ".A.partial-\(host).99998.\(start).abc", // no such process (pid 99998 isn't running: checked below)
            ".B.discarded-\(host).\(getpid()).1.abc", // this PID, another start: a process before this one
        ]
        let kept = [
            ".C.partial-0a0b0c.99998.\(start).abc", // another Mac's
            String(decoding: StagingName.make(base: "D", kind: StagingName.partial), as: UTF8.self), // this process's
            ".E.partial-\(host).99998", // not a staging name
            ".F.partial-\(host).99998.\(start).abc.extra", // not a staging name either
        ]
        #expect(StagingName.state(of: 99998) == .gone)
        // Another user's process (launchd's) is known to be running, not taken for gone.
        #expect(StagingName.state(of: 1) != .gone && StagingName.state(of: 1) != .unknown)
        for name in swept + kept {
            try FileManager.default.createDirectory(at: directory.path(name).appending(path: "inside"), withIntermediateDirectories: true)
        }
        let file = ".G.partial-\(host).99998.\(start).abc"
        try Data([1]).write(to: directory.path(file))
        for removal in Destination.sweepAbandoned(in: directory.filePath("")) {
            await removal.wait()
        }
        #expect(try Self.names(in: directory) == (kept + [file]).sorted())
    }

    /// `Extraction.run` says what it's doing (`extracting`, then `finishing`), and a readings stream reads at once,
    /// then every interval, until the reading that says `done`.
    @Test(.timeLimit(.minutes(1))) func stagesAndReadings() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let progress = ExtractionProgress(expectedEntries: 3)
        #expect(progress.stage == .preparing)
        var settings = ExtractionSettings()
        settings.progress = progress
        let destination = try Destination(directory.filePath("out"))
        try await extract([("a", [1]), ("b", [2]), ("c", [3])], into: destination, options: settings)
        destination.close()
        #expect(progress.stage == .finishing)

        let readings = Task {
            var seen: [ExtractionProgress.Reading] = []
            for await reading in progress.readings(every: .milliseconds(5)) {
                seen.append(reading)
                if seen.count == 3 { progress.setStage(.done) }
            }
            return seen
        }
        let seen = await readings.value
        #expect(seen.count == 4, "\(seen.count)")
        #expect(seen.first?.entries == 3 && seen.first?.fraction == 1 && seen.first?.stage == .finishing)
        #expect(seen.last?.stage == .done)
    }

    /// A readings stream ends when the task iterating it is cancelled.
    @Test(.ownThreads(timeLimit: .minutes(1))) func readingsEndWithTheirTask() async {
        let progress = ExtractionProgress()
        // Cancelled once the first reading (given at once) has come, while the stream waits for the next.
        let first = AsyncLatch(count: 1)
        let readings = Task(executorPreference: OwnThreads.executor) {
            var count = 0
            for await _ in progress.readings(every: .seconds(60)) {
                count += 1
                if count == 1 { first.arrive() }
            }
            return count
        }
        await first.wait()
        readings.cancel()
        #expect(await readings.value == 1)
    }
}

/// A volume that fills mid-extraction (a 16 MB APFS image): the extraction fails saying the volume is full, and the
/// staging directory's discard leaves nothing behind.
@Suite(.diskLifetimes) struct FullVolumeTests {
    @Test(.needs(.diskImages), .timeLimit(.minutes(1))) func aFullVolumeFailsAndLeavesNothing() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(.apfs, in: directory.url, size: "16m")
        defer { volume.remove() }
        let files = (0..<12).map { testBytes(3 << 20, seed: UInt64($0), compressible: false) }
        let staging = try Destination.staging(for: FilePath(volume.path("Archive").path(percentEncoded: false)))
        var failure: any Error?
        do {
            try await extract(files.enumerated().map { ("f\($0.offset)", $0.element) }, into: staging)
        } catch {
            failure = error
        }
        await staging.discard()?.wait()
        let error = try #require(failure as? ExtractionError<DiskError, DecodingFailure>, "\(String(describing: failure))")
        guard case let .disk(disk) = error else {
            Issue.record("\(error)")
            return
        }
        #expect(disk.isVolumeFull, "\(disk)")
        let left = try FileManager.default.contentsOfDirectory(atPath: volume.url.path(percentEncoded: false))
        #expect(!left.contains { $0.contains(".partial-") || $0.contains(".discarded-") }, "\(left)")
    }
}

#if DEBUG
/// A cancellation at every Nth file system call of an extraction into a staging directory (survey scenario 6): the
/// extraction ends cancelled (or finished, past its last call), its discard leaves nothing once the removal is done,
/// and every descriptor is closed once.
/// Cancels a task once it's set, if a cancellation came first, or when one comes after.
final class Cancellation: Sendable {
    private let state = Mutex<(task: Task<Void, any Error>?, cancelled: Bool)>((nil, false))

    func set(_ task: Task<Void, any Error>) {
        let cancelNow = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            return state.task
        }?.cancel()
    }
}

enum CancellationSweep {
    static let files: [[UInt8]] = (0..<12).map { testBytes(300 + $0 * 4_000, seed: UInt64($0), compressible: $0 % 2 == 0) }

    /// The extraction, with `faults` (and their cancellation) around it: whether it was cancelled, and the calls it made
    /// before the discard (whose removal's calls count too).
    static func extract(in directory: TemporaryDirectory, faults: SyscallFaults) async throws -> (cancelled: Bool, calls: Int) {
        // A cancel may come at any call, the staging directory's first ones (before the task exists) included.
        let cancellation = Cancellation()
        faults.onCancel { cancellation.cancel() }
        let staging = try faults.run { try Destination.staging(for: directory.filePath("Archive")) }
        // The task waits until `cancellation` knows it: a cancel at one of its first calls would otherwise find no task,
        // and on a busy machine the extraction could be over before `set` passed it on.
        let (registered, registration) = AsyncStream<Never>.makeStream()
        let task = Task { () async throws in
            for await _ in registered {}
            try await faults.run { () async throws in
                _ = try await Extraction.run(into: staging, source: ArraySource(files)) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    try withPath("d") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o500)) }
                    for index in files.indices {
                        _ = try await planFile(&planner, "d/\(index % 3)/f\(index)", index: index, size: files[index].count)
                    }
                    try withPath("d/link") { path throws(DiskError) in try planner.symbolicLink(path, target: Array("0/f0".utf8).span.bytes) }
                }
            }
        }
        cancellation.set(task)
        registration.finish()
        let cancelled: Bool
        do {
            try await task.value
            cancelled = false
        } catch {
            cancelled = true
        }
        let calls = faults.callCount
        // The discard's descriptors (the removal's) recorded too.
        await faults.run { staging.discard() }?.wait()
        return (cancelled, calls)
    }

    static func sweep(every step: Int) async throws {
        let counting = SyscallFaults(cancelAtCall: .max)
        let probe = try TemporaryDirectory()
        let total = try await extract(in: probe, faults: counting).calls
        probe.remove()
        #expect(total > 20, "\(total)")
        for call in stride(from: 1, through: total + 1, by: step) {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let faults = SyscallFaults(cancelAtCall: call)
            let cancelled = try await extract(in: directory, faults: faults).cancelled
            // Past the last call nothing cancels it; before, a cancel in the passes after the writers may still finish,
            // but one among the writers' calls stops it.
            if call > total { #expect(!cancelled, "call \(call)") }
            if call <= total / 2 { #expect(cancelled, "call \(call) of \(total)") }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).isEmpty, "call \(call)")
            #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty, "call \(call): \(faults.doubleCloses) \(faults.leftOpen)")
        }
    }
}

@Suite(.diskLifetimes) struct CancellationSweepTests {
    @Test(.timeLimit(.minutes(2))) func cancelsAtEveryTenthCall() async throws {
        try await CancellationSweep.sweep(every: 10)
    }
}

@Suite(.bulk, .diskLifetimes) struct CancellationSweepBulkTests {
    @Test(.timeLimit(.minutes(10))) func cancelsAtEveryCall() async throws {
        try await CancellationSweep.sweep(every: 1)
    }
}
#endif
