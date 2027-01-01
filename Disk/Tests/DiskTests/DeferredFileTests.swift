import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// Files whose first write is deferred (`DiskError.deferred`) after part of it is written: contents `index` (the first
/// attempt; deferred if listed) or `index + DeferringSource.again` (queued again: written whole).
final class DeferringSource: ContentSource, @unchecked Sendable {
    // Unchecked: the arrays are set before the extraction and only read during it; the events are a `Watched`.
    static let again = 1000
    let files: [[UInt8]]
    let deferring: Set<Int>
    let events = Watched([Int]())
    /// The contents whose writes started.
    let started = Watched(Set<Int>())
    /// Held before file 0's deferral until it opens (its replacement waits for it).
    let gate: AsyncLatch?
    /// Files whose new contents fail (a failure in the second pass).
    let failingAgain: Set<Int>

    init(_ files: [[UInt8]], deferring: Set<Int>, gate: AsyncLatch? = nil, failingAgain: Set<Int> = []) {
        self.files = files
        self.deferring = deferring
        self.gate = gate
        self.failingAgain = failingAgain
    }

    typealias Contents = Int

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        started.update { _ = $0.insert(contents) }
        let index = contents % Self.again
        let bytes = files[index]
        do throws(DiskError) {
            if contents < Self.again, deferring.contains(index) {
                // Part of it first: removed, and its streamed bytes taken back out of the progress.
                try await output.write(bytes.span.bytes.extracting(0..<(bytes.count / 2)))
                if index == 0, let gate { await gate.wait() }
                throw .deferred
            }
            try await output.write(bytes.span.bytes)
        } catch {
            throw .disk(error)
        }
        if contents >= Self.again, failingAgain.contains(index) { throw .source(DecodingFailure(file: index)) }
    }

    func release(_ contents: Int) {
        events.update { $0.append(contents) }
    }

    /// Waits until every file in `indexes` has been released by its first attempt's writer.
    func firstAttemptsReleased(_ indexes: Set<Int>) async {
        await events.until { released in indexes.isSubset(of: Set(released)) }
    }
}

/// Disk's deferred files: a source throws `DiskError.deferred`, the writer removes what it wrote and parks the job, and
/// the planner queues it again (`Planner.deferredTags()`, `requeueDeferred(_:)`) once the source has new contents: one
/// file at its item (or the hidden name a later entry left it under), counted once, with duplicates decided as planned.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(1))) struct DeferredFileTests {
    static let files = (0..<4).map { index in [UInt8](repeating: UInt8(0x61 + index), count: 3000 + index * 1000) }

    /// Runs a plan; `body` plans and queues again. The tree's files, the report, and the progress.
    static func run(
        _ policy: DuplicatePolicy = .keepLast, writers: Int, deferring: Set<Int>, gated: Bool = false, failingAgain: Set<Int> = [], stops: Bool = false,
        _ body: @escaping @Sendable (inout Planner<DeferringSource>, DeferringSource) async throws(DiskError) -> Void
    ) async throws -> (tree: [String: [UInt8]], report: ExtractionReport<DecodingFailure>, progress: ExtractionProgress) {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        // Gated: file 0's deferral waits until a replacement waits for it (once).
        let gate = gated ? AsyncLatch(count: 1) : nil
        let opened = Mutex(false)
        let source = DeferringSource(files, deferring: deferring, gate: gate, failingAgain: failingAgain)
        var settings = duplicateSettings(policy, writers: writers, stops: stops, progress: progress)
        if let gate {
            settings.onJobWait = { _ in
                if opened.withLock({ defer { $0 = true }; return !$0 }) { gate.arrive() }
            }
        }
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<DeferringSource>) async throws(DiskError) in
            try await body(&planner, source)
        }
        var tree: [String: [UInt8]] = [:]
        for (path, item) in try readTree(directory.path("out"), including: [.contents]) {
            if let contents = item.contents { tree[path] = contents }
        }
        return (tree, report, progress)
    }

    /// Queues the deferred files again once their first attempts are released: the tags returned, in planned order.
    static func requeue(_ planner: inout Planner<DeferringSource>, _ source: DeferringSource, _ deferred: Set<Int>) async throws(DiskError) -> [Int] {
        await source.firstAttemptsReleased(deferred)
        let tags = planner.deferredTags()
        try await planner.requeueDeferred { tag in tag + DeferringSource.again }
        return tags
    }

    /// Deferred files are written once, whole, beside the others: nothing of the first attempt left, no failure,
    /// progress exact (the first attempt's streamed bytes taken back), queued again in planned order.
    @Test(arguments: [1, 4])
    func deferredFilesAreWrittenAgain(_ writers: Int) async throws {
        let tags = Mutex<[Int]>([])
        let (tree, report, progress) = try await Self.run(writers: writers, deferring: [0, 2]) { planner, source throws(DiskError) in
            for index in 0..<4 {
                _ = try await planFile(&planner, "d/\(index)", index: index, size: nil, tag: index)
            }
            let queued = try await Self.requeue(&planner, source, [0, 2])
            tags.withLock { $0 = queued }
        }
        #expect(tags.withLock { $0 } == [0, 2])
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(tree.count == 4)
        for index in 0..<4 {
            #expect(tree["d/\(index)"] == Self.files[index], "\(index)")
        }
        let total = Self.files.reduce(0) { $0 + $1.count }
        #expect(progress.entries == 4 && progress.bytes == total && progress.finishedBytes == total, "\(progress.read())")
    }

    /// Duplicates of a deferred file, planned after it was parked or while it was under way: decided as planned
    /// (`keepFirst`: the deferred file; `keepLast`: the later one, the deferred file dropped; `fail`: the deferred file,
    /// the later one failed), each counted once.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail], [true, false])
    func duplicatesOfADeferredFile(_ policy: DuplicatePolicy, _ afterParking: Bool) async throws {
        // Under way: file 0 holds its deferral until its replacement waits for it (`keepLast`).
        let gated = policy == .keepLast && !afterParking
        let (tree, report, progress) = try await Self.run(policy, writers: gated ? 2 : afterParking ? 4 : 1, deferring: [0], gated: gated) { planner, source throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: nil, tag: 0)
            // Parked before the later entry is planned (its state `parked`), or under way when it's planned (its
            // replacement waits for it, and goes on when it's parked).
            if afterParking { await source.firstAttemptsReleased([0]) } else { await source.started.until { $0.contains(0) } }
            _ = try await planFile(&planner, "f", index: 1, size: nil, tag: 1)
            _ = try await Self.requeue(&planner, source, [0])
        }
        #expect(tree.count == 1, "\(tree.keys)")
        switch policy {
        case .keepFirst:
            #expect(tree["f"] == Self.files[0] && report.failures.isEmpty, "\(report.failures)")
        case .keepLast:
            #expect(tree["f"] == Self.files[1] && report.failures.isEmpty, "\(report.failures)")
        case .fail:
            #expect(tree["f"] == Self.files[0])
            #expect(report.failures.map(\.tag) == [1], "\(report.failures)")
        }
        #expect(progress.entries == 2, "\(progress.read())")
        // Written once: the deferred file dropped (keepLast), or the later one never written (keepFirst, fail).
        #expect(report.files == 1, "\(report.files)")
        #expect(report.duplicatesDropped == (policy == .fail ? 0 : 1))
    }

    /// A deferred file other names link to, replaced by a later entry (`keepLast`): kept under its hidden name, so its
    /// link has its contents, the later entry its own.
    @Test(arguments: [true, false])
    func hardLinkToADeferredFileReplacedLater(_ afterParking: Bool) async throws {
        let (tree, report, _) = try await Self.run(writers: afterParking ? 4 : 2, deferring: [0], gated: !afterParking) { planner, source throws(DiskError) in
            let token = try await planFile(&planner, "f", index: 0, size: nil, hardLinked: true, tag: 0)
            try withPath("link") { path throws(DiskError) in try planner.hardLink(path, to: token, tag: 2) }
            if afterParking { await source.firstAttemptsReleased([0]) } else { await source.started.until { $0.contains(0) } }
            _ = try await planFile(&planner, "f", index: 1, size: nil, tag: 1)
            _ = try await Self.requeue(&planner, source, [0])
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(tree["f"] == Self.files[1] && tree["link"] == Self.files[0], "\(tree.keys)")
    }

    /// A deferred file the plan never queues again fails with `deferred`: not lost silently.
    @Test func deferredAndNotQueuedAgainFails() async throws {
        let (tree, report, _) = try await Self.run(writers: 2, deferring: [0]) { planner, source throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: nil, tag: 0)
            _ = try await planFile(&planner, "g", index: 1, size: nil, tag: 1)
            await source.firstAttemptsReleased([0])
        }
        #expect(tree.keys.sorted() == ["g"])
        #expect(report.failures.map(\.tag) == [0] && report.failures.first?.error == .disk(.deferred), "\(report.failures)")
    }

    /// A file that fails when it's written again is that file's failure, once; the others queued with it are written.
    /// With `stopsOnFirstFailure`, the extraction throws it.
    @Test(arguments: [false, true])
    func failureInTheSecondPass(_ stops: Bool) async throws {
        let plan: @Sendable (inout Planner<DeferringSource>, DeferringSource) async throws(DiskError) -> Void = { planner, source throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: nil, tag: 0)
            _ = try await planFile(&planner, "g", index: 1, size: nil, tag: 1)
            _ = try await Self.requeue(&planner, source, [0, 1])
        }
        guard !stops else {
            await #expect(throws: ExtractionError<DiskError, DecodingFailure>.source(DecodingFailure(file: 0))) {
                _ = try await Self.run(writers: 1, deferring: [0, 1], failingAgain: [0], stops: true, plan)
            }
            return
        }
        let (tree, report, _) = try await Self.run(writers: 2, deferring: [0, 1], failingAgain: [0], plan)
        #expect(tree.keys.sorted() == ["g"] && tree["g"] == Self.files[1])
        #expect(report.failures.map(\.tag) == [0] && report.failures.first?.error == .source(DecodingFailure(file: 0)), "\(report.failures)")
    }

    /// A deferred file whose contents can't be made again (the second pass fails before it) is that file's failure, as its source said it;
    /// the others are written.
    @Test func contentsThatCantBeMadeAgain() async throws {
        let (tree, report, _) = try await Self.run(writers: 2, deferring: [0, 1]) { planner, source throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: nil, tag: 0)
            _ = try await planFile(&planner, "g", index: 1, size: nil, tag: 1)
            await source.firstAttemptsReleased([0, 1])
            #expect(planner.deferredTags() == [0, 1])
            try await planner.requeueDeferred { tag throws(EntryError<DecodingFailure>) in
                if tag == 0 { throw .source(DecodingFailure(file: 0)) }
                return tag + DeferringSource.again
            }
        }
        #expect(tree == ["g": Self.files[1]], "\(tree.keys)")
        #expect(report.failures.map(\.tag) == [0] && report.failures.first?.error == .source(DecodingFailure(file: 0)), "\(report.failures)")
    }
}
