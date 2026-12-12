import BytesTesting
import BytesTestSupport
import Darwin
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import System
import Testing

/// File copies by path (`Planner.fileCopy`, RAR's): a file of its own with the source's data and its own metadata,
/// planned and replaced like a file, made before the hard links.
@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct FileCopyTests {
    static func metadata(mode: UInt16, seconds: Int64) -> EntryMetadata {
        EntryMetadata(mode: mode, times: EntryTimes(modification: Timestamp(seconds: seconds, nanoseconds: 0)))
    }

    /// The copy's own inode, mode, and time; a hard link to its path links the copy, not its source.
    @Test(arguments: Ordering.allCases)
    func copyIsItsOwnFile(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("source".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [
            .file("a", 0, metadata: Self.metadata(mode: 0o644, seconds: 1_000_000)),
            .copy("c", of: "a", metadata: Self.metadata(mode: 0o600, seconds: 2_000_000)),
            .hardLinkPath("h", target: "c"),
        ]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        #expect(tree["a"]?.hardLinks == ["a"] && tree["a"]?.modification?.seconds == 1_000_000, "\(tree)")
        #expect(tree["c"]?.contents == files[0] && tree["c"]?.hardLinks == ["c", "h"], "\(tree)")
        #expect(tree["c"]?.modification?.seconds == 2_000_000 && tree["c"].map { $0.mode & 0o777 } == 0o600, "\(tree)")
        #expect(report.failures.isEmpty, "\(report.failures)")
        // Under `.queued`, one blocker file per writer comes first.
        let blockers = ordering == .queued ? max(1, duplicateSettings(.keepLast).writers) : 0
        #expect(report.hardLinks == 1 && report.files == 2 + blockers, "\(report)")
    }

    /// A source a later entry replaces (`.keepLast`): the copy has the data it had when the copy was planned (unrar
    /// copies as it goes), and nothing is left in the probe directory.
    @Test(arguments: Ordering.allCases)
    func copyOfReplacedSource(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("first".utf8), Array("second".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [
            .file("a", 0), .copy("c", of: "a", metadata: Self.metadata(mode: 0o644, seconds: 2_000_000)), .file("a", 1),
        ]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        #expect(tree["a"]?.contents == files[1] && tree["a"]?.hardLinks == ["a"], "\(tree)")
        #expect(tree["c"]?.contents == files[0] && tree["c"]?.hardLinks == ["c"] && tree["c"]?.modification?.seconds == 2_000_000, "\(tree)")
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(noProbeLeft(directory.path("out")))
    }

    /// A copy and a hard link at one path: the duplicate policy decides, as for any two entries; two copies at one path
    /// under `.keepLast`: the last one's metadata.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast])
    func duplicatesAtACopysPath(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("one".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [
            .file("a", 0),
            .copy("c", of: "a"), .hardLinkPath("c", target: "a"),
            .hardLinkPath("l", target: "a"), .copy("l", of: "a"),
            .copy("d", of: "a", metadata: Self.metadata(mode: 0o644, seconds: 2_000_000)),
            .copy("d", of: "a", metadata: Self.metadata(mode: 0o600, seconds: 3_000_000)),
        ]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        // The first of each pair wins under `.keepFirst`, the last under `.keepLast`.
        let linked = policy == .keepFirst ? ["a", "l"] : ["a", "c"]
        #expect(tree["a"]?.hardLinks == linked, "\(tree)")
        #expect(tree[policy == .keepFirst ? "c" : "l"]?.hardLinks?.count == 1, "\(tree)")
        let d = tree["d"]
        #expect(d?.modification?.seconds == (policy == .keepFirst ? 2_000_000 : 3_000_000), "\(tree)")
        #expect(d.map { $0.mode & 0o777 } == (policy == .keepFirst ? 0o644 : 0o600), "\(tree)")
        #expect(report.duplicatesDropped == 3 && report.failures.isEmpty, "\(report.failures)")
    }

    /// A copy of a hard link's path copies its file; a copy of a copy, the same data; each its own file.
    @Test func copiesOfLinksAndCopies() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("data".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("a", 0), .hardLinkPath("h", target: "a"), .copy("c", of: "h"), .copy("d", of: "c")]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks])
        #expect(tree["a"]?.hardLinks == ["a", "h"], "\(tree)")
        #expect(tree["c"]?.contents == files[0] && tree["c"]?.hardLinks == ["c"], "\(tree)")
        #expect(tree["d"]?.contents == files[0] && tree["d"]?.hardLinks == ["d"], "\(tree)")
        #expect(report.failures.isEmpty, "\(report.failures)")
    }

    /// `existingItems` applies to a copy's own path: `.skip` leaves what's there (another name of the user's file
    /// included), `.replace` replaces it with a file of its own.
    @Test(arguments: [ExistingItemPolicy.skip, .replace])
    func existingItemsApplyToCopies(_ existing: ExistingItemPolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: out + "/a", contents: Data("user".utf8)))
        #expect(link(out + "/a", out + "/c") == 0)
        let files = [Array("archive".utf8)]
        var options = DestinationOptions()
        options.existingItems = existing
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let steps: [Step] = [.file("a", 0), .copy("c", of: "a", metadata: Self.metadata(mode: 0o600, seconds: 3_000_000))]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        switch existing {
        case .skip:
            #expect(tree["a"]?.contents == Array("user".utf8) && tree["a"]?.hardLinks == ["a", "c"], "\(tree)")
            #expect(report.skipped == 2, "\(report)")
        default:
            #expect(tree["a"]?.contents == files[0] && tree["a"]?.hardLinks == ["a"], "\(tree)")
            #expect(tree["c"]?.contents == files[0] && tree["c"]?.hardLinks == ["c"] && tree["c"]?.modification?.seconds == 3_000_000, "\(tree)")
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
    }

    /// A read-only directory (a Go module cache's) gets its mode after its copies are made.
    @Test func copyInReadOnlyDirectory() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("ro".utf8)]
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let steps: [Step] = [
            .directory("d", mode: 0o555), .file("d/a", 0, metadata: Self.metadata(mode: 0o444, seconds: 1_000_000)),
            .copy("d/c", of: "d/a", metadata: Self.metadata(mode: 0o444, seconds: 2_000_000)),
        ]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        let out = directory.path("out").path(percentEncoded: false)
        defer { chmod(out + "/d", 0o755) }
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        #expect(tree["d"].map { $0.mode & 0o777 } == 0o555, "\(tree)")
        #expect(tree["d/c"]?.contents == files[0] && tree["d/c"]?.hardLinks == ["d/c"] && tree["d/c"]?.modification?.seconds == 2_000_000, "\(tree)")
        #expect(report.failures.isEmpty, "\(report.failures)")
    }

    /// A copy of a symbolic link fails (unrar refuses a reference to a link); the rest goes on.
    @Test func copyOfSymbolicLinkFails() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("x".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("a", 0), .link("l", target: "a"), .copy("c", of: "l"), .copy("d", of: "a")]
        let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents])
        #expect(tree["c"] == nil && tree["d"]?.contents == files[0], "\(tree)")
        #expect(report.failures.map(\.path) == ["c"], "\(report.failures)")
    }

    /// A copy of a hard link to a copy copies the first copy's source, resolved when it's planned: copies are made in
    /// parallel, none from another (it failed with ENOENT while the first copy wasn't there yet). Through a chain too.
    @Test(arguments: Ordering.allCases)
    func copyOfLinkToCopy(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [Array("A".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [
            .file("a", 0, metadata: Self.metadata(mode: 0o644, seconds: 1_000_000)),
            .copy("c", of: "a", metadata: Self.metadata(mode: 0o644, seconds: 2_000_000)),
            .hardLinkPath("h", target: "c"), .hardLinkPath("h2", target: "h"),
            .copy("d", of: "h", metadata: Self.metadata(mode: 0o600, seconds: 3_000_000)),
            .copy("e", of: "h2", metadata: Self.metadata(mode: 0o644, seconds: 4_000_000)),
        ]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(tree["c"]?.hardLinks == ["c", "h", "h2"], "\(tree)")
        #expect(tree["d"]?.contents == files[0] && tree["d"]?.hardLinks == ["d"] && tree["d"]?.modification?.seconds == 3_000_000, "\(tree)")
        #expect(tree["e"]?.contents == files[0] && tree["e"]?.hardLinks == ["e"] && tree["e"]?.modification?.seconds == 4_000_000, "\(tree)")
        let blockers = ordering == .queued ? max(1, duplicateSettings(.keepLast).writers) : 0
        #expect(report.files == 4 + blockers, "\(report)")
    }

    /// A copy whose source has nothing planned yet: a file already in the destination is copied (as unrar copies it),
    /// but not one a later entry makes, a file or a copy (unrar: "You need to unpack the entire archive").
    @Test(arguments: Ordering.allCases)
    func copyOfLaterEntryFails(_ ordering: Ordering) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: out + "/u", contents: Data("user".utf8)))
        let files = [Array("later".utf8)]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [
            .copy("c", of: "a"), .copy("e", of: "f"), .copy("v", of: "u", metadata: Self.metadata(mode: 0o644, seconds: 2_000_000)),
            .file("a", 0), .copy("f", of: "a"),
        ]
        let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(.keepLast))
        let tree = try readTree(directory.path("out"), including: [.contents, .hardLinks, .modification])
        #expect(tree["c"] == nil && tree["e"] == nil, "\(tree)")
        #expect(tree["a"]?.contents == files[0] && tree["f"]?.contents == files[0], "\(tree)")
        #expect(tree["v"]?.contents == Array("user".utf8) && tree["v"]?.modification?.seconds == 2_000_000, "\(tree)")
        #expect(report.failures.map(\.path).sorted() == ["c", "e"], "\(report.failures)")
    }

    #if DEBUG
    /// A copy whose check for a later entry fails (the volume's probe of a name that folds like its source's: here,
    /// the probe directory's `mkdirat`) fails with that error and copies nothing: it would have copied what the later
    /// entry made (`é` decomposed is `é` composed on every Mac volume). The error was discarded once.
    @Test func copyWhoseLaterCheckFails() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let composed = "\u{E9}", decomposed = "e\u{301}"
        #expect(FileManager.default.createFile(atPath: out + "/" + composed, contents: Data("user".utf8)))
        let files = [Array("later".utf8)]
        var options = DestinationOptions()
        options.existingItems = .replace
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let steps: [Step] = [.copy("c", of: composed), .file(decomposed, 0)]
        // The only directory an extraction of top-level files makes is the probe's.
        let faults = SyscallFaults(failing: [.mkdirat: EIO])
        let report = try await faults.run {
            try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(.keepLast))
        }
        #expect(faults.injected > 0)
        let tree = try readTree(directory.path("out"), including: [.contents])
        #expect(tree["c"] == nil, "\(tree)")
        #expect(report.failures.count == 1 && report.failures.first?.path == "c", "\(report.failures)")
        if case let .disk(.system(operation, _, code))? = report.failures.first?.error {
            #expect(operation == "mkdir" && code.rawValue == EIO, "\(report.failures)")
        } else {
            Issue.record("not the probe's error: \(report.failures)")
        }
    }
    #endif

    /// Every pass is timed, the copies' two included, whether or not it had work.
    @Test func everyPhaseTimed() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let steps: [Step] = [.file("a", 0), .copy("c", of: "a")]
        let report = try await extract(steps, source: GatedSource([Array("a".utf8)]), into: destination, settings: duplicateSettings(.keepLast))
        #expect(Set(report.phaseSeconds.keys) == Set(ExtractionPhase.allCases), "\(report.phaseSeconds)")
    }

    /// A FIFO at a copy's source (the user's, kept by `.skip`): the copy fails at once instead of waiting in `open` for
    /// a writer, which cancelling can't end.
    @Test(.ownThreads(timeLimit: .minutes(1))) func copyOfFIFOFails() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        #expect(mkfifo(out + "/f", 0o644) == 0)
        var options = DestinationOptions()
        options.existingItems = .skip
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let steps: [Step] = [.file("a", 0), .copy("c", of: "f")]
        let done = Watched(false)
        let extraction = Task(executorPreference: OwnThreads.executor) {
            defer { done.update { $0 = true } }
            return try await extract(steps, source: GatedSource([Array("x".utf8)]), into: destination, settings: duplicateSettings(.keepLast))
        }
        // The extraction's end, or 10 s: nothing can cancel an `open` waiting on a FIFO, so a hang needs a rescue of
        // its own (a passing run waits only for the end).
        await withTaskGroup { group in
            group.addTask { await done.until { $0 } }
            group.addTask { try? await OwnThreads.sleep(for: .seconds(10)) }
            await group.next()
            group.cancelAll()
        }
        #expect(done.value, "the copy waited in `open` for the FIFO's writer")
        // A writer releases a stuck `open` (the copy then fails as a FIFO's), so the test ends either way.
        let writer = done.value ? -1 : open(out + "/f", O_WRONLY | O_NONBLOCK)
        defer { if writer >= 0 { close(writer) } }
        let report = try await extraction.value
        #expect(report.failures.map(\.path) == ["c"], "\(report.failures)")
        #expect(!FileManager.default.fileExists(atPath: out + "/c"))
    }

    /// Set once, read from anywhere.
}
