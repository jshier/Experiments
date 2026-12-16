import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// A resource fork the source writes (`FileOutput.writeResourceFork`): gathered and set when the file is finished, or
/// appended by position as it comes; in any order with the data.
@Suite(.diskLifetimes, .needs(.extendedAttributes)) struct ResourceForkTests {
    static let forkName = "com.apple.ResourceFork"

    /// Every fork size around the limits (the exFAT minimum of 286 bytes, the gathering capacity of 1 MiB), before,
    /// after, and between the data's writes, in one call and several, with data that's empty, staged, and streamed.
    @Test(arguments: [0, 285, 286, 1 << 20, (1 << 20) + 1])
    func writesForks(_ forkSize: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var files: [ForkFile] = []
        for dataSize in [0, 3000, (1 << 20) + 4097] {
            for order in ForkOrder.allCases {
                for calls in [1, 4] {
                    let seed = UInt64(files.count + 1)
                    let data = testBytes(dataSize, seed: seed, compressible: false)
                    let fork = testBytes(forkSize, seed: seed + 100, compressible: false)
                    files.append(ForkFile(data: data, fork: fork, steps: ForkFile.steps(data: dataSize, fork: forkSize, order: order, calls: calls)))
                }
            }
        }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: file.data.count, contents: index, resourceForkSize: file.fork.count, tag: index)
                }
            }
        }
        #expect(report.failures.isEmpty)
        #expect(report.files == files.count)
        #expect(source.releaseCount == files.count)
        for (index, file) in files.enumerated() {
            let url = directory.path("out/f\(index)")
            #expect(try readItem(at: url).contents == file.data, "f\(index)")
            #expect(extendedAttribute(Self.forkName, of: url) == (forkSize > 0 ? file.fork : nil), "f\(index)")
        }
    }

    /// More fork bytes than planned fail the file at the write; fewer fail it when it's finished. Either way it's
    /// removed, gathered or appended.
    @Test func refusesTheWrongForkSize() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let large = (1 << 20) + 1
        // (planned, written, fork first)
        let cases = [(300, 301, false), (300, 299, false), (300, 301, true), (large, large + 1, true), (large, large - 1, false), (large, 1000, true)]
        let files = cases.enumerated().map { index, item in
            ForkFile(
                data: testBytes(2000, seed: UInt64(index), compressible: false), fork: testBytes(item.1, seed: UInt64(index) + 50, compressible: false),
                steps: ForkFile.steps(data: 2000, fork: item.1, order: item.2 ? .before : .after, calls: 2)
            )
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, item) in cases.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: 2000, contents: index, resourceForkSize: item.0, tag: index)
                }
            }
        }
        #expect(Set(report.failures.map(\.tag)) == Set(cases.indices))
        for failure in report.failures {
            guard case .disk(.invalidMetadata) = failure.error else {
                Issue.record("f\(failure.tag): \(failure.error)")
                continue
            }
        }
        #expect(source.releaseCount == files.count)
        for index in cases.indices {
            #expect(stat(directory.path("out/f\(index)")) == nil, "f\(index)")
        }
    }

    /// A fork size out of `0...UInt32.max` is refused when planning, as the entry's failure.
    @Test func refusesForkSizesOutOfRange() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ForkSource([ForkFile(data: [1], fork: [], steps: [.data(0, 1)]), ForkFile(data: [2], fork: [], steps: [.data(0, 1)])])
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, size) in [-1, Int(UInt32.max) + 1].enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: 1, contents: index, resourceForkSize: size, tag: index)
                }
            }
        }
        #expect(Set(report.failures.map(\.tag)) == [0, 1])
        #expect(report.failures.allSatisfy { if case .disk(.invalidMetadata) = $0.error { true } else { false } })
        #expect(source.releaseCount == 2)
        #expect(report.files == 0)
    }

    /// A compressed storage policy stores a forked file plain (setting the fork would decompress it); a file without
    /// one beside it is compressed.
    @Test func storesForkedFilesPlain() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let data = testBytes(200_000, seed: 7, compressible: true)
        let files = [(1000, false), (0, false), ((1 << 20) + 1, true), (1000, true)].map { forkSize, first in
            ForkFile(
                data: data, fork: testBytes(forkSize, seed: 8, compressible: true),
                steps: ForkFile.steps(data: data.count, fork: forkSize, order: first ? .before : .after, calls: 1)
            )
        }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(
                        path, size: file.data.count, contents: index, storage: .compressed(.appleArchive), resourceForkSize: file.fork.count, tag: index
                    )
                }
            }
        }
        #expect(report.failures.isEmpty)
        #expect(report.plainFiles == 3)
        for (index, file) in files.enumerated() {
            let url = directory.path("out/f\(index)")
            #expect(try readItem(at: url).contents == data, "f\(index)")
            if file.fork.isEmpty {
                #expect(decmpfsType(url) != nil, "f\(index)")
            } else {
                #expect(decmpfsType(url) == nil, "f\(index)")
                #expect(extendedAttribute(Self.forkName, of: url) == file.fork, "f\(index)")
            }
        }
    }

    /// The fork is set before the quarantine and the attributes: a read-only mode doesn't stop it (`fsetxattr` checks
    /// the file's mode), and the times given stay (the fork doesn't touch them after they're set).
    @Test(.needs(.creationTimes)) func setsQuarantineAndTimesAfterTheFork() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let quarantine = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: quarantine)
        options.permissions = .exact
        let times = EntryTimes(modification: Timestamp(seconds: 1_000_000_000, nanoseconds: 123), creation: Timestamp(seconds: 900_000_000))
        let metadata = EntryMetadata(mode: 0o444, times: times)
        var files: [ForkFile] = []
        for forkSize in [286, (1 << 20) + 1] {
            for order in ForkOrder.allCases {
                let fork = testBytes(forkSize, seed: UInt64(files.count), compressible: false)
                let data = testBytes(5000, seed: UInt64(files.count) + 9, compressible: false)
                files.append(ForkFile(data: data, fork: fork, steps: ForkFile.steps(data: data.count, fork: forkSize, order: order, calls: 2)))
            }
        }
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: file.data.count, contents: index, metadata: metadata, resourceForkSize: file.fork.count, tag: index)
                }
            }
        }
        #expect(report.failures.isEmpty)
        for (index, file) in files.enumerated() {
            let url = directory.path("out/f\(index)")
            #expect(try readItem(at: url).contents == file.data, "f\(index)")
            #expect(extendedAttribute(Self.forkName, of: url) == file.fork, "f\(index)")
            #expect(extendedAttribute("com.apple.quarantine", of: url) == quarantine, "f\(index)")
            let info = try #require(stat(url))
            #expect(info.st_mode & 0o7777 == 0o444, "f\(index)")
            #expect(info.modificationTimespec.tv_sec == 1_000_000_000 && info.modificationTimespec.tv_nsec == 123, "f\(index)")
            #expect(info.creationTimespec.tv_sec == 900_000_000, "f\(index)")
        }
    }

    /// A source that fails after writing its fork (gathered, or appended to a file it made) leaves no file.
    @Test func aFailingSourceRemovesTheFile() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var files: [ForkFile] = []
        for forkSize in [500, (1 << 20) + 1] {
            for order in ForkOrder.allCases {
                let data = testBytes(4000, seed: UInt64(files.count), compressible: false)
                var file = ForkFile(
                    data: data, fork: testBytes(forkSize, seed: 3, compressible: false),
                    steps: ForkFile.steps(data: data.count, fork: forkSize, order: order, calls: 2)
                )
                file.fails = true
                files.append(file)
            }
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: file.data.count, contents: index, resourceForkSize: file.fork.count, tag: index)
                }
            }
        }
        #expect(Set(report.failures.map(\.tag)) == Set(files.indices))
        #expect(report.failures.allSatisfy { $0.error == .source(DecodingFailure(file: $0.tag)) })
        for index in files.indices {
            #expect(stat(directory.path("out/f\(index)")) == nil, "f\(index)")
        }
    }

    /// Under `ExistingItemPolicy.skip`, a forked file whose item is there takes its fork's bytes and writes nothing.
    @Test func skipsForksOfSkippedFiles() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.existingItems = .skip
        var files: [ForkFile] = []
        for forkSize in [500, (1 << 20) + 1] {
            for order in ForkOrder.allCases {
                let data = testBytes(4000, seed: UInt64(files.count), compressible: false)
                files.append(ForkFile(
                    data: data, fork: testBytes(forkSize, seed: 3, compressible: false),
                    steps: ForkFile.steps(data: data.count, fork: forkSize, order: order, calls: 2)
                ))
            }
        }
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        for index in files.indices {
            try Data([9]).write(to: directory.path("out/f\(index)"))
        }
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let source = ForkSource(files)
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: file.data.count, contents: index, resourceForkSize: file.fork.count, tag: index)
                }
            }
        }
        #expect(report.failures.isEmpty)
        #expect(report.skipped == files.count)
        #expect(source.releaseCount == files.count)
        for index in files.indices {
            let url = directory.path("out/f\(index)")
            #expect(try readItem(at: url).contents == [9], "f\(index)")
            #expect(extendedAttribute(Self.forkName, of: url) == nil, "f\(index)")
        }
    }
}

/// Where a file's fork goes among its data's writes.
enum ForkOrder: CaseIterable {
    /// `interleavedFromData`: a data write first, so data is staged when a fork too big to gather makes the file.
    case before, after, interleaved, interleavedFromData
}

/// A file for ``ForkSource``: its data, its fork, and the writes that give them.
struct ForkFile: Sendable {
    enum Step: Sendable {
        /// Data bytes `start..<start + count`.
        case data(Int, Int)
        /// Fork bytes `start..<start + count`.
        case fork(Int, Int)
    }

    var data: [UInt8]
    var fork: [UInt8]
    var steps: [Step]
    /// Fail after every write (a checksum that comes out wrong).
    var fails = false

    /// The data's and the fork's bytes in `calls` writes each (none for no bytes), in `order`.
    static func steps(data: Int, fork: Int, order: ForkOrder, calls: Int) -> [Step] {
        func split(_ count: Int, _ make: (Int, Int) -> Step) -> [Step] {
            guard count > 0 else { return [] }
            let step = max(1, (count + calls - 1) / calls)
            return stride(from: 0, to: count, by: step).map { make($0, min(step, count - $0)) }
        }
        let dataSteps = split(data) { .data($0, $1) }
        let forkSteps = split(fork) { .fork($0, $1) }
        switch order {
        case .before: return forkSteps + dataSteps
        case .after: return dataSteps + forkSteps
        case .interleaved:
            var result: [Step] = []
            for index in 0..<max(dataSteps.count, forkSteps.count) {
                if index < forkSteps.count { result.append(forkSteps[index]) }
                if index < dataSteps.count { result.append(dataSteps[index]) }
            }
            return result
        case .interleavedFromData:
            var result: [Step] = []
            for index in 0..<max(dataSteps.count, forkSteps.count) {
                if index < dataSteps.count { result.append(dataSteps[index]) }
                if index < forkSteps.count { result.append(forkSteps[index]) }
            }
            return result
        }
    }
}

/// Files with resource forks, written in each file's steps; counts releases.
final class ForkSource: ContentSource, @unchecked Sendable {
    // Unchecked: `files` is set before the extraction and only read during it; the count is a `Watched`.
    let files: [ForkFile]
    let released = Watched(0)

    init(_ files: [ForkFile]) {
        self.files = files
    }

    var releaseCount: Int { released.value }

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        let file = files[contents]
        for step in file.steps {
            do throws(DiskError) {
                switch step {
                case let .data(start, count): try await output.write(file.data.span.bytes.extracting(start..<start + count))
                case let .fork(start, count): try await output.writeResourceFork(file.fork.span.bytes.extracting(start..<start + count))
                }
            } catch {
                throw .disk(error)
            }
        }
        if file.fails { throw .source(DecodingFailure(file: contents)) }
    }

    func release(_ contents: Int) {
        released.update { $0 += 1 }
    }
}

// MARK: - Volumes, duplicates, progress

/// A planned forked file for ``ForkPlan``: where, its data and fork sizes, and how the source writes them.
struct PlannedFork {
    var path: String
    var data: Int
    var fork: Int
    var order = ForkOrder.after
    var calls = 2
    var attachments = false
}

/// Files with forks extracted by ``ForkSource``, with a hook to plan more around them.
enum ForkPlan {
    static func files(_ planned: [PlannedFork]) -> [ForkFile] {
        planned.enumerated().map { index, item in
            ForkFile(
                data: testBytes(item.data, seed: UInt64(index) + 1, compressible: false),
                fork: testBytes(item.fork, seed: UInt64(index) + 1001, compressible: false),
                steps: ForkFile.steps(data: item.data, fork: item.fork, order: item.order, calls: item.calls)
            )
        }
    }

    static func extract(
        _ planned: [PlannedFork], _ files: [ForkFile], into destination: Destination, settings: ExtractionSettings = ExtractionSettings(),
        after: @escaping @Sendable (inout Planner<ForkSource>, Int, EntryToken) throws(DiskError) -> Void = { _, _, _ throws(DiskError) in }
    ) async throws -> ExtractionReport<DecodingFailure> {
        try await Extraction.run(into: destination, source: ForkSource(files), settings: settings) { (planner: inout Planner<ForkSource>) throws(DiskError) in
            for (index, item) in planned.enumerated() {
                let token = try await withPathAsync(item.path) { path throws(DiskError) in
                    try await planner.file(
                        path, size: item.data, contents: index, attachments: item.attachments, resourceForkSize: item.fork, tag: index
                    )
                }
                try after(&planner, index, token)
            }
        }
    }

    static let other: [UInt8] = [7, 8, 9]

    /// An `XAT` blob with a resource fork of `fork` bytes and another attribute.
    static func blob(fork: [UInt8]) -> [UInt8] {
        var blob = ExtendedAttributeBlob()
        blob.append(name: ResourceForkTests.forkName, value: fork.span.bytes)
        blob.append(name: "com.example.other", value: Self.other.span.bytes)
        return blob.bytes
    }
}

extension ResourceForkTests {
    /// exFAT and FAT32 refuse a resource fork under 286 bytes (`EINVAL` on the first write): the file is kept without
    /// it, counted as a shortfall, whether the source wrote the fork or attachments gave it. A 4 KiB fork is kept, a
    /// large one too (set a buffer at a time, its pieces as small as the source likes).
    @Test(.needs(.diskImages), .timeLimit(.minutes(1)), arguments: [TestVolume.FileSystem.exFAT, .fat32])
    func smallForksAreShortfallsOnFAT(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let planned = [
            PlannedFork(path: "small", data: 1000, fork: 100),
            PlannedFork(path: "medium", data: 1000, fork: 4096),
            PlannedFork(path: "large", data: 1000, fork: (1 << 20) + 1, order: .before, calls: 5000),
            PlannedFork(path: "attached-small", data: 1000, fork: 0, attachments: true),
            PlannedFork(path: "attached-medium", data: 1000, fork: 0, attachments: true),
        ]
        let files = ForkPlan.files(planned)
        let blobs = [3: ForkPlan.blob(fork: testBytes(100, seed: 77, compressible: false)), 4: ForkPlan.blob(fork: testBytes(4096, seed: 78, compressible: false))]
        let destination = try Destination(FilePath(volume.path("out").path(percentEncoded: false)))
        defer { destination.close() }
        let report = try await ForkPlan.extract(planned, files, into: destination) { planner, index, token throws(DiskError) in
            if let blob = blobs[index] { try planner.addExtendedAttributes(blob.span.bytes, to: token) }
        }
        #expect(report.failures.isEmpty, "\(fileSystem): \(report.failures)")
        #expect(report.shortfalls == VolumeShortfalls(filesWithoutResourceForks: 2), "\(fileSystem): \(report.shortfalls)")
        for (index, item) in planned.enumerated() {
            let url = volume.path("out/\(item.path)")
            #expect(try readItem(at: url).contents == files[index].data, "\(fileSystem): \(item.path)")
        }
        #expect(extendedAttribute(Self.forkName, of: volume.path("out/small")) == nil, "\(fileSystem)")
        #expect(extendedAttribute(Self.forkName, of: volume.path("out/medium")) == files[1].fork, "\(fileSystem)")
        #expect(extendedAttribute(Self.forkName, of: volume.path("out/large")) == files[2].fork, "\(fileSystem)")
        #expect(extendedAttribute(Self.forkName, of: volume.path("out/attached-small")) == nil, "\(fileSystem)")
        #expect(extendedAttribute("com.example.other", of: volume.path("out/attached-small")) == [7, 8, 9], "\(fileSystem)")
        #expect(extendedAttribute(Self.forkName, of: volume.path("out/attached-medium")) == testBytes(4096, seed: 78, compressible: false), "\(fileSystem)")
    }

    /// A fork in a file's attachments, for a file whose source writes its own fork, is passed over and counted as a
    /// duplicate (both would write the same attribute in place): given with the entry's token, and by path. The blob's
    /// other attributes are set.
    @Test func attachedForksOfForkedFilesAreDuplicates() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let planned = [
            PlannedFork(path: "token", data: 2000, fork: 300, attachments: true),
            PlannedFork(path: "by-path", data: 2000, fork: (1 << 20) + 1),
            PlannedFork(path: "unforked", data: 2000, fork: 0),
        ]
        let files = ForkPlan.files(planned)
        let blob = ForkPlan.blob(fork: testBytes(5000, seed: 99, compressible: false))
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await ForkPlan.extract(planned, files, into: destination) { planner, index, token throws(DiskError) in
            switch index {
            case 0: try planner.addExtendedAttributes(blob.span.bytes, to: token)
            default:
                try withPath(planned[index].path) { path throws(DiskError) in
                    try planner.addAttachments(attributes: blob.span.bytes, accessControlList: RawSpan(), toPath: path)
                }
            }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.duplicatesDropped == 2)
        #expect(report.resourceForkBytes == 300 + (1 << 20) + 1)
        for (index, item) in planned.enumerated() {
            let url = directory.path("out/\(item.path)")
            #expect(try readItem(at: url).contents == files[index].data, "\(item.path)")
            #expect(extendedAttribute(Self.forkName, of: url) == (item.fork > 0 ? files[index].fork : testBytes(5000, seed: 99, compressible: false)), "\(item.path)")
            #expect(extendedAttribute("com.example.other", of: url) == [7, 8, 9], "\(item.path)")
        }
    }

    /// Fork bytes count in the progress wherever a file's bytes do: written (and in `finishedBytes` and
    /// `storedBytes`), skipped (`ExistingItemPolicy.skip`), replaced or superseded (`.keepLast`), dropped
    /// (`.keepFirst`), and refused (`.fail`). The report's `fileBytes` stays data only.
    @Test func progressCountsForks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let planned = [
            PlannedFork(path: "a", data: 1000, fork: 300),
            PlannedFork(path: "b", data: 0, fork: (1 << 20) + 1, order: .before),
            PlannedFork(path: "c", data: 3000, fork: 0),
            PlannedFork(path: "dup", data: 500, fork: 400),
            PlannedFork(path: "dup", data: 600, fork: 350),
        ]
        let files = ForkPlan.files(planned)
        let total = planned.reduce(0) { $0 + $1.data + $1.fork }
        let entries = planned.count
        for policy in [DuplicatePolicy.keepLast, .keepFirst, .fail] {
            for skips in [false, true] {
                let out = directory.path("out-\(policy)")
                var options = DestinationOptions()
                options.existingItems = skips ? .skip : .replace
                let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: options)
                defer { destination.close() }
                let progress = ExtractionProgress(expectedEntries: entries, expectedBytes: total)
                var settings = ExtractionSettings()
                settings.progress = progress
                settings.duplicates = policy
                settings.stopsOnFirstFailure = false
                let report = try await ForkPlan.extract(planned, files, into: destination, settings: settings)
                let label = "\(policy), skips: \(skips)"
                #expect(progress.bytes == total && progress.entries == entries, "\(label): \(progress.bytes) of \(total)")
                #expect(report.failures.count == (policy == .fail ? 1 : 0), "\(label): \(report.failures)")
                if skips {
                    // Everything there from the first run: skipped (the refused duplicate fails before it's planned).
                    #expect(report.files == 0 && progress.finishedBytes == 0, "\(label)")
                    continue
                }
                // The survivor at `dup`: the last with `.keepLast`, else the first.
                let survivor = policy == .keepLast ? 4 : 3
                let written = [0, 1, 2, survivor]
                let writtenData = written.reduce(0) { $0 + planned[$1].data }
                let writtenForks = written.reduce(0) { $0 + planned[$1].fork }
                #expect(report.fileBytes >= writtenData && report.resourceForkBytes >= writtenForks, "\(label)")
                if policy != .keepLast {
                    // `.keepLast` may write the replaced file too (under way when the later came).
                    #expect(report.fileBytes == writtenData && report.resourceForkBytes == writtenForks, "\(label)")
                    #expect(progress.finishedBytes == writtenData + writtenForks && progress.storedBytes == progress.finishedBytes, "\(label)")
                }
                #expect(extendedAttribute(Self.forkName, of: out.appending(path: "dup")) == files[survivor].fork, "\(label)")
            }
        }
    }

    /// A forked file claiming a size near `Int.max`, superseded (`.keepLast`) before its writer starts it: its progress
    /// saturates, as the planner's sum does, rather than trapping (the progress counters themselves wrap).
    @Test func supersededHostileSizeSaturates() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let gate = AsyncLatch(count: 1)
        let source = GatedSource(Array(repeating: Array(repeating: 1, count: 10), count: 3), gates: [0: gate])
        var settings = ExtractionSettings()
        settings.writers = 1
        settings.stopsOnFirstFailure = false
        settings.progress = ExtractionProgress(expectedEntries: 3, expectedBytes: 30)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
            // The one writer held on `a` while `x` is planned twice: the first `x` is superseded in the queue.
            _ = try await withPathAsync("a") { path throws(DiskError) in try await planner.file(path, size: 10, contents: 0) }
            _ = try await withPathAsync("x") { path throws(DiskError) in
                try await planner.file(path, size: .max - 10, contents: 1, resourceForkSize: 1000)
            }
            _ = try await withPathAsync("x") { path throws(DiskError) in try await planner.file(path, size: 10, contents: 2) }
            gate.arrive()
        }
        #expect(report.failures.isEmpty && report.files == 2)
        #expect(settings.progress?.entries == 3)
    }
}

#if DEBUG
extension ResourceForkTests {
    /// A volume that refuses extended attributes (`ENOTSUP`, `EOPNOTSUPP`) gets forked files without their forks,
    /// counted, whether gathered or set a buffer at a time; a fork refused after its first buffer is removed. `EINVAL`
    /// is a shortfall only for a fork under 286 bytes; any other error fails the file.
    @Test(arguments: [ENOTSUP, EOPNOTSUPP, EINVAL, EIO])
    func refusedForksAreShortfalls(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let planned = [
            PlannedFork(path: "small", data: 1000, fork: 100),
            PlannedFork(path: "medium", data: 1000, fork: 4096, order: .before),
            PlannedFork(path: "large", data: 1000, fork: (2 << 20) + 1, order: .interleaved, calls: 3),
        ]
        let files = ForkPlan.files(planned)
        for (index, item) in planned.enumerated() {
            // The large fork's second buffer fails: its first is set, then removed.
            let passes = index == 2 ? 1 : 0
            let out = directory.path("out-\(index)")
            let faults = SyscallFaults(failing: [.fsetxattr: code], after: [.fsetxattr: passes])
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = false
            let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
                let destination = try Destination(FilePath(out.path(percentEncoded: false)))
                defer { destination.close() }
                return try await ForkPlan.extract([item], [files[index]], into: destination, settings: settings)
            }
            let label = "\(item.path), \(Errno(rawValue: code))"
            let shortfall = code != EIO && (code != EINVAL || item.fork < 286)
            if shortfall {
                #expect(report.failures.isEmpty && report.shortfalls == VolumeShortfalls(filesWithoutResourceForks: 1), "\(label): \(report.failures)")
                #expect(try readItem(at: out.appending(path: item.path)).contents == files[index].data, "\(label)")
                #expect(extendedAttribute(Self.forkName, of: out.appending(path: item.path)) == nil, "\(label)")
            } else {
                #expect(report.failures.count == 1 && report.shortfalls.isEmpty, "\(label): \(report.failures)")
                #expect(stat(out.appending(path: item.path)) == nil, "\(label)")
            }
            #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty, "\(label)")
        }
    }

    /// The same for a fork given in attachments (the blob's only attribute: every `fsetxattr` fails here).
    @Test(arguments: [ENOTSUP, EINVAL])
    func refusedAttachedForksAreShortfalls(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let planned = [PlannedFork(path: "f", data: 1000, fork: 0, attachments: true)]
        let files = ForkPlan.files(planned)
        var attributes = ExtendedAttributeBlob()
        attributes.append(name: Self.forkName, value: testBytes(100, seed: 5, compressible: false).span.bytes)
        let blob = attributes.bytes
        let out = directory.path("out")
        let faults = SyscallFaults(failing: [.fsetxattr: code], after: [.fsetxattr: 0])
        let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)))
            defer { destination.close() }
            return try await ForkPlan.extract(planned, files, into: destination) { planner, _, token throws(DiskError) in
                try planner.addExtendedAttributes(blob.span.bytes, to: token)
            }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.shortfalls == VolumeShortfalls(filesWithoutResourceForks: 1), "\(report.shortfalls)")
        #expect(try readItem(at: out.appending(path: "f")).contents == files[0].data)
    }
}
#endif
