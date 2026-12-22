import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// What the file system lanes changed about failures and waits: a large file's failure is reported as itself, and a
/// writer's prepared files never hold up what waits for them.
@Suite(.diskLifetimes) struct LaneHazardTests {
    #if DEBUG
    /// A large file's piece fails (`ENOSPC` from its `pwrite`, or from its fork's `fsetxattr`) while later pieces wait
    /// for their turn: the extraction reports the volume's error, once. A waiting piece woken by the failure said "an
    /// earlier piece of the file failed", and that became the extraction's error (in most compressed runs).
    /// Compressed only where the disk stores forks.
    @Test(.timeLimit(.minutes(2)), arguments: [(false, true), (true, true), (false, false), (true, false)].filter { !$0.0 || TestDisk.current.has(.fileCompression) })
    func aPieceFailureIsReportedAsItself(_ compressed: Bool, _ stops: Bool) async throws {
        var outcomes: [String: Int] = [:]
        for round in 0..<25 {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let size = 1_600_000
            let bytes = testBytes(size, seed: UInt64(round), compressible: true)
            let pieceSize = 100_000
            let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
            let source = ArraySource([], pieces: pieces)
            var settings = ExtractionSettings()
            settings.writers = 4
            settings.fileSystemWidth = 2
            settings.stopsOnFirstFailure = stops
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let faults = SyscallFaults(failing: compressed ? [.fsetxattr: ENOSPC] : [.pwrite: ENOSPC])
            do {
                let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
                    try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                        let file = try await withPathAsync("big") { path async throws(DiskError) in
                            try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: compressed ? .compressed(.appleArchive) : .plain,
                                                             first: bytes.span.bytes, minimumPieceSize: pieceSize)
                        }
                        var offset = 0
                        for index in pieces.indices {
                            try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                            offset += pieces[index].count
                        }
                    }
                }
                let kinds = report.failures.map { failure -> String in
                    if case let .disk(error) = failure.error, error.isVolumeFull { return "full" }
                    return "\(failure.error)"
                }
                outcomes[kinds.joined(separator: "+"), default: 0] += 1
            } catch let failure as ExtractionError<DiskError, DecodingFailure> {
                if case let .disk(error) = failure { outcomes[error.isVolumeFull ? "full" : "\(error)", default: 0] += 1 } else { outcomes["\(failure)", default: 0] += 1 }
            }
            #expect(!FileManager.default.fileExists(atPath: directory.path("out/big").path))
        }
        #expect(outcomes.keys.allSatisfy { $0 == "full" }, "\(outcomes)")
    }
    #endif

    /// What replaces an earlier file in ``aWaitTakesFilesTheirWriterHoldsPrepared(_:_:)``.
    enum Replacement: Sendable, CustomTestStringConvertible {
        /// A large file: the planner waits for the earlier file (`beginLargeFile`).
        case large
        /// A large file planned while X is still being written (its source slowed): the planner waits before X is
        /// prepared, and its writer finds the wait when it would offer X.
        case largeEarly
        /// A small file: its writer waits for the earlier file (and the source's gate opens once it's written).
        case small

        var testDescription: String {
            switch self {
            case .large: "large"
            case .largeEarly: "large, early"
            case .small: "small"
            }
        }
    }

    /// A small file X, then a small file Y whose source waits (a gate), then a file replacing X (`.keepLast`): the
    /// replacement waits for X's job, which X's writer may hold prepared while Y's source waits. The gate opens once
    /// the replacement is under way (the planner past `beginLargeFile`, or the small replacement's write started: its
    /// writer is past its wait for X); nothing else opens it but the time limit's cancellation, a rescue. The wait used
    /// to last until a rescue: with one writer, every time. (Until 2026-12-11 a watchdog rescued after 3 s of wall
    /// clock, which a full run's load outlasted: LESSONS.md, 2026-12-11.)
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [(Replacement.large, 1), (.large, 2), (.large, 4), (.largeEarly, 1), (.largeEarly, 2), (.small, 2), (.small, 4)])
    func aWaitTakesFilesTheirWriterHoldsPrepared(_ replacement: Replacement, _ writers: Int) async throws {
        var rescues = 0
        let rounds = 8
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
            // The small replacement (file 2) is under way once its write starts.
            // Under `.largeEarly`, the replaced file is held until the planner waits for it (Disk's observer).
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
        #expect(rescues == 0, "the wait for a prepared file lasted until the time limit (the gate opened only then)")
    }
}
