import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What the formats' drivers share: `WriterLocal`, `ExpectedWork`, `Extraction.run(…mappingDisk:)`,
/// `EntryError.flattened`, `MappedFile.ReadAhead`, `Timestamp(windowsFileTime:)`.
@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct ExtractionHelpersTests {
    // MARK: WriterLocal

    /// A writer's value: whether a job is using it now, and how many have.
    final class Probe: Sendable {
        let busy = Atomic<Bool>(false)
        let uses = Atomic<Int>(0)
    }

    /// Files whose writes check their writer's slot: made by that writer, used by one job at a time.
    final class SlotSource: ContentSource, Sendable {
        let local: WriterLocal<Probe>
        /// The writers that used each slot.
        let users = Mutex<[ObjectIdentifier: Set<Int>]>([:])
        let problems = Mutex<[String]>([])

        init(writers: Int) {
            local = WriterLocal(writers: writers) { Probe() }
        }

        func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
            let slot = local.slot(for: output)
            let index = output.writerIndex
            if slot.value.busy.exchange(true, ordering: .acquiringAndReleasing) {
                problems.withLock { $0.append("writer \(index)'s slot used by two jobs at once") }
            }
            users.withLock { _ = $0[ObjectIdentifier(slot), default: []].insert(index) }
            slot.value.uses.add(1, ordering: .relaxed)
            await Task.yield()
            slot.value.busy.store(false, ordering: .releasing)
            let bytes = [UInt8](repeating: UInt8(truncatingIfNeeded: contents), count: 100)
            try await EntryError<Never>.fromDisk { () async throws(DiskError) in try await output.write(bytes.span.bytes) }
        }

        func release(_ contents: Int) {}
    }

    /// Each writer's slot is its own, made on its first use, used by one job at a time; with 1 and 8 writers.
    @Test(arguments: [1, 8])
    func writerLocalSlots(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        let source = SlotSource(writers: writers)
        var settings = ExtractionSettings()
        settings.writers = writers
        let count = 400
        let report = await Extraction.run(into: destination, source: source, settings: settings, mappingDisk: { (_: DiskError) -> Never in
            fatalError("Disk failed")
        }) { (planner: inout Planner<SlotSource>) async in
            for file in 0..<count {
                let name = Array("f\(file)".utf8)
                _ = try? await planner.file(EntryPath(validating: name.span.bytes), size: 100, contents: file)
            }
        }
        #expect(report.files == count)
        #expect(source.problems.withLock { $0 }.isEmpty, "\(source.problems.withLock { $0 })")
        // Each slot used by one writer, its own.
        let users = source.users.withLock { $0 }
        #expect(!users.isEmpty && users.count <= writers && users.values.allSatisfy { $0.count == 1 }, "\(users)")
        for index in 0..<writers {
            let slot = source.local.slot(writer: index)
            if let seen = users[ObjectIdentifier(slot)] { #expect(seen == [index]) }
        }
        var total = 0
        for index in 0..<writers {
            total += source.local.slot(writer: index).value.uses.load(ordering: .relaxed)
        }
        // Slots never used were made just now, by the loop above: every use is counted once.
        #expect(total == count)
    }

    /// A noncopyable value, modified in place through its slot.
    struct Counter: ~Copyable {
        var count = 0
        mutating func bump() { count += 1 }
    }

    final class Made: Sendable {
        let count = Atomic<Int>(0)
    }

    @Test func writerLocalHoldsNoncopyableValues() {
        let made = Made()
        let local = WriterLocal<Counter>(writers: 3) {
            made.count.add(1, ordering: .relaxed)
            return Counter()
        }
        #expect(local.writers == 3)
        #expect(made.count.load(ordering: .relaxed) == 0, "made before its first use")
        local.slot(writer: 1).value.bump()
        local.slot(writer: 1).value.bump()
        #expect(local.slot(writer: 1).value.count == 2)
        #expect(local.slot(writer: 0).value.count == 0)
        #expect(made.count.load(ordering: .relaxed) == 2)
        // At least one writer, whatever the settings say.
        #expect(WriterLocal<Counter>(writers: 0) { Counter() }.writers == 1)
    }

    // MARK: ExpectedWork

    @Test func expectedWorkSaturates() {
        var work = ExpectedWork()
        work.addEntry(fileBytes: nil)
        work.addEntry(fileBytes: 10)
        #expect(work.entries == 2 && work.bytes == 10)
        work.addEntry(fileBytes: UInt64.max)
        #expect(work.entries == 3 && work.bytes == .max)
        work.addEntry(fileBytes: 1)
        #expect(work.bytes == .max)
        let progress = ExtractionProgress()
        progress.addExpected(work)
        progress.addExpected(ExpectedWork())
        #expect(progress.expectedEntries == 4 && progress.expectedBytes == .max)
    }

    // MARK: The run's tail

    enum FormatError: Error, Equatable {
        case disk(DiskError)
        case planning
        case decoding(Int)
    }

    /// Decodes nothing: file `index`'s contents, or its failure when `index` is in `failing`.
    struct FailingSource: ContentSource {
        var failing: Set<Int> = []

        func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<FormatError>) {
            if failing.contains(contents) { throw .source(.decoding(contents)) }
            let bytes = Array("data".utf8)
            try await EntryError<FormatError>.fromDisk { () async throws(DiskError) in try await output.write(bytes.span.bytes) }
        }

        func release(_ contents: Int) {}
    }

    enum Failure: CaseIterable {
        case plan, disk, source
    }

    /// A plan's failure, Disk's, and a source's come out as the format's own, and the target is closed on every path
    /// (the test never closes it: the suite's descriptor audit fails a destination left open).
    @Test(arguments: Failure.allCases)
    func runMapsFailuresAndCloses(_ failure: Failure) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        var settings = ExtractionSettings()
        settings.writers = 2
        let source = FailingSource(failing: failure == .source ? [0] : [])
        let expected: FormatError = switch failure {
        case .plan: .planning
        case .disk: .disk(.cancelled)
        case .source: .decoding(0)
        }
        await #expect(throws: expected) {
            _ = try await Extraction.run(into: destination, source: source, settings: settings, mappingDisk: FormatError.disk) {
                (planner: inout Planner<FailingSource>) async throws(FormatError) in
                // Cancelled: Disk stops, and its `.cancelled` is the extraction's error whatever the plan throws then.
                if failure == .disk { withUnsafeCurrentTask { $0?.cancel() } }
                if failure == .plan { throw .planning }
                do throws(DiskError) {
                    let name = Array("a".utf8)
                    _ = try await planner.file(EntryPath(validating: name.span.bytes), size: 4, contents: 0)
                } catch {
                    throw .planning
                }
            }
        }
    }

    /// Without stopping: a source's failure and Disk's are each the format's own through `flattened`.
    @Test func flattenedEntryErrors() {
        let disk = EntryError<FormatError>.disk(.cancelled)
        let source = EntryError<FormatError>.source(.decoding(3))
        #expect(disk.flattened(FormatError.disk) == .disk(.cancelled))
        #expect(source.flattened(FormatError.disk) == .decoding(3))
    }

    // MARK: MappedFile.ReadAhead

    /// The step: a first run of at least `minimumRun` is asked for a window ahead; nothing more until the reader is
    /// within half a window of the asked end; then from that end. Runs too short aren't asked for, and another file
    /// (or none since `reset`) starts over.
    @Test func readAheadSteps() {
        var ahead = MappedFile.ReadAhead(window: 64, minimumRun: 16)
        // Too short a run: nothing.
        #expect(ahead.step(sameFile: false, from: 0, to: 15) == nil)
        // The first: a window from the position, within the run.
        #expect(ahead.step(sameFile: false, from: 0, to: 1_000) == 0..<64)
        // Not within half a window of the end yet: nothing.
        #expect(ahead.step(sameFile: true, from: 32, to: 1_000) == nil)
        // Within it: from the asked end to a window past the position.
        #expect(ahead.step(sameFile: true, from: 33, to: 1_000) == 64..<97)
        // The run's end bounds it.
        #expect(ahead.step(sameFile: true, from: 70, to: 100) == 97..<100)
        // Nothing left to ask for in the run.
        #expect(ahead.step(sameFile: true, from: 99, to: 100) == nil)
        // Past the asked end (a jump forward): asked again from the position.
        #expect(ahead.step(sameFile: true, from: 500, to: 1_000) == 500..<564)
        // Another file: from its position, even before the asked end.
        #expect(ahead.step(sameFile: false, from: 10, to: 1_000) == 10..<74)
        // A short run in yet another file changes nothing: the file held goes on from its asked end.
        #expect(ahead.step(sameFile: false, from: 0, to: 8) == nil)
        #expect(ahead.step(sameFile: true, from: 50, to: 1_000) == 74..<114)
        // More than half a window still asked for ahead: nothing; within half a window: on from the asked end.
        #expect(ahead.step(sameFile: true, from: 60, to: 1_000) == nil)
        #expect(ahead.step(sameFile: true, from: 90, to: 1_000) == 114..<154)
    }

    /// `advance` asks only for the file it holds, follows a switch to another, and `reset` forgets it.
    @Test func readAheadFollowsFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var mapped: [MappedFile] = []
        for name in ["a", "b"] {
            let output = try OutputFile(directory.filePath(name), replacing: false)
            try output.write([UInt8](repeating: 1, count: 1 << 20).span.bytes, at: 0)
            try output.close()
            try mapped.append(MappedFile(path: directory.filePath(name)))
        }
        var ahead = MappedFile.ReadAhead(window: 256 << 10, minimumRun: 64 << 10)
        #expect(ahead.advisedEnd == 0)
        ahead.advance(mapped[0], from: 0, to: 1 << 20)
        #expect(ahead.advisedEnd == 256 << 10)
        // Another file: from its own position.
        ahead.advance(mapped[1], from: 4_096, to: 1 << 20)
        #expect(ahead.advisedEnd == 4_096 + 256 << 10)
        // Back to the first: started over there.
        ahead.advance(mapped[0], from: 8_192, to: 1 << 20)
        #expect(ahead.advisedEnd == 8_192 + 256 << 10)
        ahead.reset()
        #expect(ahead.advisedEnd == 0)
        ahead.advance(mapped[0], from: 8_192, to: 1 << 20)
        #expect(ahead.advisedEnd == 8_192 + 256 << 10)
    }

    // MARK: Timestamp(windowsFileTime:)

    /// 7z's conversion (floor to seconds, nanoseconds left over), which holds where its arithmetic doesn't overflow.
    static func sevenZip(_ value: UInt64) -> Timestamp {
        Timestamp(seconds: Int64(value / 10_000_000) - 11_644_473_600, nanoseconds: UInt32(value % 10_000_000) * 100)
    }

    /// RAR's and 7z's conversions agree on every value: 0, the Unix epoch and a tick either side, the largest, and
    /// random ones.
    @Test func windowsFileTimes() {
        let epoch: UInt64 = 116_444_736_000_000_000
        var values: [UInt64] = [0, 1, 9_999_999, 10_000_000, epoch - 1, epoch, epoch + 1, epoch + 9_999_999, UInt64.max]
        var random = SplitMix64(seed: 7)
        for _ in 0..<10_000 {
            values.append(random.next())
            values.append(epoch &+ random.next() % 100_000_000_000)
            values.append(epoch &- random.next() % 100_000_000_000)
        }
        for value in values {
            #expect(Timestamp(windowsFileTime: value) == Self.sevenZip(value), "\(value)")
        }
        #expect(Timestamp(windowsFileTime: epoch) == Timestamp(seconds: 0))
        #expect(Timestamp(windowsFileTime: epoch - 1) == Timestamp(seconds: -1, nanoseconds: 999_999_900))
        #expect(Timestamp(windowsFileTime: 0) == Timestamp(seconds: -11_644_473_600))
        #expect(Timestamp(windowsFileTime: .max) == Timestamp(seconds: 1_833_029_933_770, nanoseconds: 955_161_500))
    }
}
