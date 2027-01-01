import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What the formats' drivers share: `WriterLocal`, `ExpectedWork`, `Extraction.run(…mappingDisk:)`,
/// `EntryError.flattened`, the read-ahead, `Timestamp(windowsFileTime:)`.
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

    // MARK: What drivers repeat

    @Test func absolutePaths() {
        let here = FilePath(FileManager.default.currentDirectoryPath)
        #expect(FilePath("a/./b/../c").absolute == here.appending("a").appending("c"))
        #expect(FilePath("").absolute == here && FilePath(".").absolute == here)
        #expect(FilePath("../a").absolute == here.removingLastComponent().appending("a"))
        #expect(FilePath("/a/../b/./c/").absolute == "/b/c")
        #expect(FilePath("/../a").absolute == "/a")
    }

    /// Finder information as the attribute holds it, among others in one blob.
    @Test func finderInfoInABlob() {
        let info = FinderInfo(type: FourCharacterCode(rawValue: 0x5445_5854), creator: FourCharacterCode(rawValue: 0x7474_7874), flags: 0x0400)
        var blob = ExtendedAttributeBlob(), expected = ExtendedAttributeBlob()
        blob.append(name: "a", value: [1].span.bytes)
        blob.append(info)
        expected.append(name: "a", value: [1].span.bytes)
        expected.append(name: "com.apple.FinderInfo", value: (Array("TEXTttxt".utf8) + [4, 0] + [UInt8](repeating: 0, count: 22)).span.bytes)
        #expect(blob.bytes == expected.bytes)
    }

    // MARK: Read-ahead

    /// Readers anywhere in a file, each of a range of its own or of all of it: what's ahead of each is on its way before it gets there, as
    /// far as a stretch and never far more; nothing outside what it reads is asked for, and nothing at all for a few bytes.
    @Test func whatIsAheadIsAskedFor() {
        let size = 20_000, stretch = 64, least = 16
        var random = SplitMix64(seed: 12)
        for _ in 0..<40 {
            let asked = AskedStretches(stretch: stretch, minimumRun: least)
            var isAsked = [Bool](repeating: false, count: size)
            // (One reader's range at a time: a stretch asked for within one entry isn't there for the next.)
            let start = Int.random(in: 0..<size, using: &random), end = Int.random(in: start...size, using: &random)
            let range = start..<end
            var position = start, next = start
            while position < end {
                if position >= next {
                    let step = asked.step(at: position, within: range)
                    #expect(step.next > position && step.next <= end)
                    next = step.next
                    if let ask = step.ask {
                        #expect(ask.lowerBound >= start && ask.upperBound <= end && !ask.isEmpty && ask.upperBound <= position + 8 * stretch, "\(ask), at \(position) of \(range)")
                        for index in ask {
                            isAsked[index] = true
                        }
                    }
                    if end - position >= least { #expect(!isAsked[position..<min(position + stretch, end)].contains(false), "at \(position) of \(range)") }
                }
                position += 1 + Int(random.next() % 100)
            }
            if end - start < least { #expect(!isAsked.contains(true)) }
        }
    }

    /// Readers of neighbouring pieces, each going on where the last one left off, ask for each byte once between them.
    @Test func neighboursAskOnce() {
        let asked = AskedStretches(stretch: 64, minimumRun: 16), whole = 0..<100_007
        var random = SplitMix64(seed: 11), end = 0, position = 0
        while position < whole.upperBound {
            if let ask = asked.step(at: position, within: whole).ask {
                #expect(ask.lowerBound == end)
                end = ask.upperBound
                // Another reader, at the same place: nothing is left for it.
                #expect(asked.step(at: position, within: whole).ask == nil)
            }
            position += 1 + Int(random.next() % 60)
        }
        #expect(end == whole.upperBound)
    }

    /// A reader that goes from file to file and back, and through several files as one, is followed: it's told to ask again further on in
    /// what it reads, or at its end. ``MappedFile/forEachPiece(in:readsWhole:_:)`` gives every byte once.
    @Test func aReaderIsFollowedAcrossFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 40 << 20 | 3
        var mapped: [MappedFile] = []
        for name in ["a", "b"] {
            // Sparse: a hole read as zeros, but for its last byte.
            let output = try OutputFile(directory.filePath(name), replacing: false)
            try output.write(([7] as [UInt8]).span.bytes, at: size - 1)
            try output.close()
            try mapped.append(MappedFile(path: directory.filePath(name)))
        }
        var ahead = MappedFile.ReadAhead()
        for (file, range) in [(0, 5..<size), (0, (30 << 20)..<size), (1, 4_096..<size), (0, (20 << 20)..<size), (0, 100..<200), (1, 0..<size)] {
            ahead.advance(mapped[file], from: range.lowerBound, to: range.upperBound)
            #expect(ahead.nextPosition > range.lowerBound && ahead.nextPosition <= range.upperBound, "\(file), \(range)")
            let next = ahead.nextPosition
            guard next < range.upperBound else { continue }
            ahead.advance(to: next - 1)
            #expect(ahead.nextPosition == next, "asked again before its time")
            ahead.advance(to: next)
            #expect(ahead.nextPosition > next && ahead.nextPosition <= range.upperBound)
        }
        // Of several files' bytes: where the reader is, in the file that holds it.
        let parts = MappedParts([.init(file: mapped[0], range: 1..<101), .init(file: mapped[1], range: 0..<size)])
        ahead.advance(parts, from: 0, to: parts.count)
        #expect(ahead.nextPosition > 1 && ahead.nextPosition <= 101)
        ahead.advance(parts, from: 100, to: parts.count)
        #expect(ahead.nextPosition > 0 && ahead.nextPosition <= size)
        ahead.reset()

        for range in [3..<size, 9..<9, 9..<20, 0..<size] {
            var count = 0, sum = 0, isLeftEmpty = false
            mapped[0].forEachPiece(in: range) { piece in
                isLeftEmpty = isLeftEmpty || piece.byteCount == 0
                count += piece.byteCount
                sum += Int(piece.byte(at: piece.byteCount - 1))
            }
            #expect(count == range.count && !isLeftEmpty && sum == (range.upperBound == size ? 7 : 0), "\(range)")
        }
    }

    #if DEBUG
    /// Mappings may keep their files' descriptors to ask through, but a set of hundreds of volumes leaves an app most of those it may have (256
    /// by default), and they're closed with their mappings.
    @Test func mappingsKeepFewDescriptors() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let output = try OutputFile(directory.filePath("volume"), replacing: false)
        try output.write(([1] as [UInt8]).span.bytes, at: (1 << 20) - 1)
        try output.close()
        let faults = SyscallFaults()
        try faults.run {
            var files: [MappedFile] = []
            for _ in 0..<300 {
                try files.append(MappedFile(path: directory.filePath("volume")))
            }
            #expect(faults.leftOpen.count < 128, "\(faults.leftOpen.count)")
            for file in files {
                file.willNeed(0..<file.count)
            }
            #expect(files.allSatisfy { $0.bytes.byte(at: $0.count - 1) == 1 })
            files = []
        }
        #expect(faults.leftOpen.isEmpty)
        #expect(faults.doubleCloses.isEmpty)
    }
    #endif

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

/// ``Extraction/run(into:source:settings:planning:of:failure:_:)``: what fails while it's planned and while it's written, in the archive's order.
@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct EntryByEntryTests {
    enum Failure: DiskFailing {
        case cancelled
        case disk(DiskError)
        case damaged(Int, name: String)
    }

    /// Entries whose number is in `damaged` fail when they're written.
    struct Source: ContentSource {
        let damaged: Set<Int>

        func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Failure>) {
            if damaged.contains(contents) { throw .source(.damaged(contents, name: "written")) }
            try await EntryError<Failure>.fromDisk { () async throws(DiskError) in try await output.write([UInt8(contents)].span.bytes) }
        }

        func release(_: Int) {}
    }

    /// Extracts `f0` to `f6`: 1 and 5 fail when planned, 0 and 3 when written; the summary, and the files made.
    private static func extract(stops: Bool, subset: EntrySubset? = nil) async throws -> (failures: [EntryExtractionFailure<String, Failure>], files: [String]) {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = stops
        settings.writers = 2
        let summary = try await Extraction.run(
            into: destination, source: Source(damaged: stops ? [] : [0, 3]), settings: settings, planning: 0..<7, of: subset,
            failure: { index, path, error in
                guard case .damaged = error, path == nil else { return .init(entry: "e\(index)", path: path ?? FilePath(""), error: error) }
                return .init(entry: "e\(index)", path: FilePath("own/f\(index)"), error: .damaged(index, name: "planned"))
            }
        ) { (index: Int, planner: inout Planner<Source>) async throws(Failure) in
            if index == 1 || index == 5 { throw .damaged(index, name: "") }
            do throws(DiskError) {
                _ = try await planner.file(EntryPath(validating: "f\(index)".utf8.span.bytes), size: 1, contents: index, tag: index)
            } catch {
                throw Failure(error)
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.filePath("out").string)
        return (summary.failures, files.sorted())
    }

    @Test func inTheArchivesOrder() async throws {
        let (failures, files) = try await Self.extract(stops: false)
        #expect(files == ["f2", "f4", "f6"])
        #expect(failures.map(\.entry) == ["e0", "e1", "e3", "e5"])
        #expect(failures.map(\.description) == [
            "f0: damaged(0, name: \"written\")", "own/f1: damaged(1, name: \"planned\")",
            "f3: damaged(3, name: \"written\")", "own/f5: damaged(5, name: \"planned\")",
        ])
    }

    @Test func aSelection() async throws {
        let (failures, files) = try await Self.extract(stops: false, subset: EntrySubset(selected: [1, 2, 3]))
        #expect(files == ["f2"] && failures.map(\.entry) == ["e1", "e3"])
    }

    /// The first failure is thrown as the format names it.
    @Test func theFirstFailure() async {
        await #expect(throws: Failure.damaged(1, name: "planned")) { _ = try await Self.extract(stops: true) }
    }
}
