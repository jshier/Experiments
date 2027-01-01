import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// What a user of the library relies on, whichever way a file's bytes come (``Handing``), however they're stored, and whatever the
/// machine is: the same tree, all of it or what was asked for, every content given back, the counts true.
///
/// Nothing here says how Disk gets there: a change of its scheduler, of what it keeps in memory, or of what goes to which thread changes
/// no line of this suite. What only one way does has a suite of its own.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct EveryWayTests {
    static let quarantine = Array("0083;673e3000;Safari;".utf8)

    /// Extracts a tree of `source`'s files into `name`.
    static func extract(
        _ source: SampleSource, into destination: Destination, settings: ExtractionSettings, storage: Storage
    ) async throws -> ExtractionReport<DecodingFailure> {
        try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<SampleSource>) throws(DiskError) in
            try await source.decoding { () async throws(DiskError) in try await SampleTree.plan(&planner, source, storage: storage) }
        }
    }

    /// As archives' extractors open one: modes as given, and a quarantine or none.
    static func destination(_ name: String, in directory: TemporaryDirectory, _ change: (inout DestinationOptions) -> Void = { _ in }) throws -> Destination {
        var options = DestinationOptions()
        options.permissions = .exact
        change(&options)
        return try Destination(directory.filePath(name), options: options)
    }

    /// How a tree is stored on each machine: plain and compressed where that saves a block, with little memory and with the machine's own;
    /// and by the rules of one of Apple's tools.
    static func storages(_ machine: Machine) -> [(storage: Storage, isTight: Bool)] {
        let apple: StoragePolicy = switch machine {
        case .oneAtATime, .thirtyTwoCores: .xipExpand
        case .twoCores: .appleArchiveLZFSE
        case .tenCores: .lzvnForks
        }
        let any = Storage.compressed(.compressing(.zlib, level: 1))
        return [(.plain, false), (.plain, true), (any, false), (any, true), (.compressed(apple), machine == .twoCores)]
    }

    @Test(arguments: Handing.allCases, Machine.allCases)
    func theSameTree(_ handing: Handing, _ machine: Machine) async throws {
        let files = SampleTree.files
        // Pieces of less than a chunk, of one, of more, and larger than most files.
        let pieceSize = [Machine.oneAtATime: 65_536, .twoCores: 20_011, .tenCores: 300_007, .thirtyTwoCores: 12_001][machine]!
        for (index, (storage, isTight)) in Self.storages(machine).enumerated() {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let isQuarantined = index % 2 == 0
            let destination = try Self.destination("out", in: directory) { options in
                options.quarantine = isQuarantined ? Quarantine(value: Self.quarantine) : nil
                options.directoryResolution = index % 3 == 1 ? .descriptors : .paths
            }
            defer { destination.close() }
            let byteCount = files.reduce(0) { $0 + $1.bytes.count + $1.resourceFork.count }
            let progress = ExtractionProgress(expectedEntries: files.count + SampleTree.folders.count + SampleTree.otherEntries, expectedBytes: byteCount)
            var settings = machine.settings(isTight: isTight)
            settings.progress = progress
            let source = SampleSource(files, handing, pieceSize: pieceSize)
            let report = try await Self.extract(source, into: destination, settings: settings, storage: storage)

            let what = "\(storage), \(isTight ? "little memory" : "the machine's memory")"
            let out = directory.path("out")
            let differences = try SampleTree.differences(SampleTree.read(out), SampleTree.expected(files, quarantine: isQuarantined ? Self.quarantine : nil))
            #expect(differences == [], "\(what)")
            #expect(source.isEverythingReleased, "\(what): \(source.given.value) given, \(source.released.value) released")
            #expect(report.failures.isEmpty && report.skipped == 0 && report.duplicatesDropped == 0, "\(what): \(report.failures)")
            // (A copy is a file.)
            #expect(report.files == files.count + 1 && report.directories == SampleTree.folders.count && report.hardLinks == 3, "\(what): \(report)")
            #expect(report.symbolicLinks == 1 && report.specialFiles == 1, "\(what): \(report)")
            #expect(report.fileBytes == files.reduce(0) { $0 + $1.bytes.count }, "\(what)")
            #expect(report.resourceForkBytes == files.reduce(0) { $0 + $1.resourceFork.count }, "\(what)")
            #expect(progress.fractionCompleted == 1 && progress.entries == progress.expectedEntries && progress.bytes == byteCount, "\(what): \(progress.read())")
            // What it says the files take is what they take.
            StoredProgressTests.expectStored(progress, out, files.map { ($0.path, $0.bytes.count + $0.resourceFork.count) }, "\(what)")
        }
    }

    /// One file whose source fails after its last byte: gone, its failure its own, the rest as if nothing had happened. Or the
    /// extraction ends with that failure, and nothing is there that isn't whole.
    @Test(arguments: Handing.allCases, [false, true])
    func oneFileFails(_ handing: Handing, _ stops: Bool) async throws {
        let files = SampleTree.smallFiles
        // A file of a few bytes, one of a chunk, and one of more.
        for (failing, machine) in [("many/1/f22", Machine.thirtyTwoCores), ("listed/closed/chunk", .twoCores), ("un/listed/over", .oneAtATime)] {
            let index = try #require(files.firstIndex { $0.path == failing })
            for storage in [Storage.plain, .compressed(.compressing(.zlib, level: 1))] {
                let directory = try TemporaryDirectory()
                defer { directory.remove() }
                let destination = try Self.destination("out", in: directory)
                defer { destination.close() }
                let source = SampleSource(files, handing, failing: index)
                var settings = machine.settings(isTight: index % 2 == 0)
                settings.stopsOnFirstFailure = stops
                let error: EntryError<DecodingFailure> = handing.isInPieces ? .disk(.invalidMetadata("a bad piece")) : .source(DecodingFailure(file: index))
                var expected = SampleTree.expected(files)
                expected[failing] = nil
                if stops {
                    await #expect(throws: ExtractionError<DiskError, DecodingFailure>(error), "\(failing)") {
                        _ = try await Self.extract(source, into: destination, settings: settings, storage: storage)
                    }
                    for (path, item) in try readTree(directory.path("out")) where item.kind == .file {
                        #expect(item.contents == expected[path]?.contents, "\(failing): \(path)")
                    }
                } else {
                    let report = try await Self.extract(source, into: destination, settings: settings, storage: storage)
                    #expect(report.failures.map(\.path) == [failing] && report.failures.map(\.tag) == [index] && report.failures.first?.error == error, "\(report.failures)")
                    #expect(report.files == files.count, "\(failing)")
                    let differences = try SampleTree.differences(SampleTree.read(directory.path("out")), expected)
                    #expect(differences == [], "\(failing)")
                }
                #expect(source.isEverythingReleased, "\(failing)")
            }
        }
    }

    #if DEBUG
    /// Cancelled at a call of its own, from among the first to among the last: the extraction ends, as cancelled or done; what it was
    /// given comes back; no file is there by half, and nothing stays open.
    @Test(arguments: Handing.allCases, [Machine.twoCores, .thirtyTwoCores])
    func cancelledAtAnyCall(_ handing: Handing, _ machine: Machine) async throws {
        let files = SampleTree.smallFiles, expected = SampleTree.expected(files)
        func run(cancellingAt call: Int) async throws -> (calls: Int, isCancelled: Bool) {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let destination = try Self.destination("out", in: directory)
            defer { destination.close() }
            let source = SampleSource(files, handing), faults = SyscallFaults(cancelAtCall: call)
            let settings = machine.settings(isTight: call % 2 == 0)
            let started = AsyncLatch(count: 1)
            let task = Task(executorPreference: OwnThreads.executor) {
                await started.wait()
                return try await faults.run {
                    try await Self.extract(source, into: destination, settings: settings, storage: .compressed(.compressing(.zlib, level: 1)))
                }
            }
            faults.onCancel { task.cancel() }
            started.arrive()
            let result = await task.result
            if case let .failure(error) = result {
                #expect(error as? ExtractionError<DiskError, DecodingFailure> == .disk(.cancelled), "call \(call): \(error)")
            }
            #expect(source.isEverythingReleased, "call \(call)")
            #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty, "call \(call): \(faults.leftOpen) \(faults.doubleCloses)")
            for (path, item) in try readTree(directory.path("out")) where item.kind == .file {
                #expect(item.contents == expected[path]?.contents, "call \(call): \(path)")
            }
            if case .failure = result { return (faults.callCount, true) }
            return (faults.callCount, false)
        }
        let (calls, isCancelled) = try await run(cancellingAt: .max)
        #expect(!isCancelled && calls > files.count)
        for share in [1, 10, 30, 60, 90] {
            let isCancelled = try await run(cancellingAt: max(1, calls * share / 100)).isCancelled
            // (Near the end it may be done before it hears of it.)
            if share <= 30 { #expect(isCancelled, "at \(share)% of \(calls) calls") }
        }
    }
    #endif

    /// Something at two of the paths already: refused without touching it, left with the entry counted done, or replaced. The rest is
    /// extracted whatever it is.
    @Test(arguments: Handing.allCases, [ExistingItemPolicy.fail, .skip, .replace])
    func itemsThereAlready(_ handing: Handing, _ policy: ExistingItemPolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = SampleTree.files
        let taken = ["un/listed/over", "late/runs", "many/0/f3"]
        var expected = SampleTree.expected(files)
        for path in taken {
            let url = directory.path("out/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
            if policy != .replace { expected[path] = try readItem(at: url, including: [.contents, .modification, .attributes]) }
        }
        if policy != .replace {
            for path in taken {
                expected[path]!.hardLinks = [path]
            }
        }
        // Folders that were there have the mode they had, where no entry lists them.
        for path in ["un", "un/listed", "many", "many/0"] {
            expected[path]!.mode = try readItem(at: directory.path("out/" + path), including: []).mode
        }
        let destination = try Self.destination("out", in: directory) { $0.existingItems = policy }
        defer { destination.close() }
        let source = SampleSource(files, handing)
        let progress = ExtractionProgress(
            expectedEntries: files.count + SampleTree.folders.count + SampleTree.otherEntries, expectedBytes: files.reduce(0) { $0 + $1.bytes.count + $1.resourceFork.count }
        )
        var settings = Machine.tenCores.settings(isTight: true)
        settings.stopsOnFirstFailure = false
        settings.progress = progress
        let report = try await Self.extract(source, into: destination, settings: settings, storage: .plain)
        let differences = try SampleTree.differences(SampleTree.read(directory.path("out")), expected)
        #expect(differences == [])
        #expect(Set(report.failures.map(\.path)) == (policy == .fail ? Set(taken) : []), "\(report.failures)")
        for failure in report.failures {
            #expect(failure.error == .disk(.exists(failure.path)) && files[failure.tag].path == failure.path)
        }
        #expect(report.skipped == (policy == .skip ? taken.count : 0) && source.isEverythingReleased)
        // (A file of no known size that's kept counts what its source wrote of it.)
        if policy != .fail { #expect(progress.fractionCompleted == 1, "\(progress.read())") }
    }

    /// Two entries at one path, other names linked to each: the policy says which stays there, and each link has its own file's
    /// bytes, though that file has no name of its own any more.
    @Test(arguments: Handing.allCases, [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func twoEntriesAtOnePath(_ handing: Handing, _ policy: DuplicatePolicy) async throws {
        // Small files, files of several chunks, and a large one and a small one, either first.
        let sizes = [(700, 300), (150_001, 200_003), (150_001, 40), (40, 150_001)]
        var files: [SampleFile] = []
        for (number, size) in sizes.enumerated() {
            for (turn, count) in [size.0, size.1].enumerated() {
                files.append(SampleFile(path: "d/f\(number)", bytes: SampleTree.runs(count, seed: UInt8(number * 2 + turn + 1)), attributes: .afterwards, isLinked: true))
                // One without a link: it's just not there.
                files.append(SampleFile(path: "d/g\(number)", bytes: SampleTree.runs(count, seed: UInt8(number * 2 + turn + 101)), attributes: .withFile))
            }
        }
        for machine in [Machine.oneAtATime, .tenCores] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let destination = try Self.destination("out", in: directory)
            defer { destination.close() }
            let source = SampleSource(files, handing), progress = ExtractionProgress(expectedEntries: files.count * 3 / 2, expectedBytes: files.reduce(0) { $0 + $1.bytes.count })
            var settings = machine.settings(isTight: true)
            settings.duplicates = policy
            settings.stopsOnFirstFailure = false
            settings.progress = progress
            let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<SampleSource>) throws(DiskError) in
                try await source.decoding { () async throws(DiskError) in
                    for index in files.indices {
                        let token = try await source.plan(index, &planner, storage: .plain, tag: index)
                        if files[index].isLinked { try withPath("links/\(index)") { path throws(DiskError) in try planner.hardLink(path, to: token) } }
                    }
                }
            }
            let tree = try readTree(directory.path("out"), including: [.contents, .attributes, .hardLinks])
            #expect(tree.values.count { $0.kind == .file } == sizes.count * 2 + files.count / 2, "\(tree.keys.sorted())")
            for number in sizes.indices {
                let first = number * 4, last = first + 2
                let winner = policy == .keepLast ? last : first
                for index in [first, last] {
                    let link = tree["links/\(index)"]
                    #expect(link?.contents == files[index].bytes, "\(machine), the link of \(index)")
                    #expect(link?.attributes == kept([SampleFile.attribute.name: SampleFile.attribute.value], .extendedAttributes) ?? link?.attributes, "\(machine), the link of \(index)")
                }
                #expect(tree["d/f\(number)"]?.contents == files[winner].bytes, "\(machine), f\(number)")
                #expect(tree["d/f\(number)"]?.hardLinks == (TestDisk.current.has(.hardLinks) ? ["d/f\(number)", "links/\(winner)"] : ["d/f\(number)"]), "\(machine), f\(number)")
                #expect(tree["d/g\(number)"]?.contents == files[winner + 1].bytes, "\(machine), g\(number)")
            }
            #expect(source.isEverythingReleased)
            #expect(report.duplicatesDropped == (policy == .fail ? 0 : files.count / 2), "\(report)")
            #expect(Set(report.failures.map(\.tag)) == (policy == .fail ? Set(files.indices.filter { $0 % 4 >= 2 }) : []), "\(report.failures)")
            // (Nobody knows how many bytes a file of no known size had that was never written.)
            if handing != .unsized { #expect(progress.fractionCompleted == 1, "\(progress.read())") }
            #expect(noProbeLeft(directory.path("out")))
        }
    }

    /// Entries that only selected ones are made from, as NativeRar and NativeAEA's `.xar` plan a selection: a file nobody chose, linked
    /// and copied under the names chosen, and a copy of it, with its own metadata, linked too. They're nowhere else.
    @Test(arguments: Handing.allCases.filter { !$0.isInPieces }, Machine.allCases)
    func sourcesOfASelection(_ handing: Handing, _ machine: Machine) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Self.destination("out", in: directory)
        defer { destination.close() }
        let files = [SampleFile(path: "first", bytes: SampleTree.runs(90_001)), SampleFile(path: "second", bytes: testBytes(900, seed: 2, compressible: true))]
        let source = SampleSource(files, handing)
        let copied = EntryMetadata(mode: 0o604, times: SampleTree.copyTime)
        let report = try await Extraction.run(into: destination, source: source, settings: machine.settings()) { (planner: inout Planner<SampleSource>) throws(DiskError) in
            try await source.decoding { () async throws(DiskError) in
                for index in files.indices {
                    let file = files[index]
                    source.given.update { $0 += 1 }
                    let hidden = try await planner.hiddenFile(
                        size: handing == .unsized ? nil : file.bytes.count, contents: .file(index), metadata: file.metadata, storage: .compressed(.compressing(.zlib, level: 1)), tag: index
                    )
                    let copy = try planner.hiddenCopy(of: hidden, metadata: copied, tag: index)
                    for name in ["a", "b"] {
                        try withPath("\(file.path)/link-\(name)") { path throws(DiskError) in try planner.hardLink(path, to: hidden) }
                        try withPath("\(file.path)/link-of-copy-\(name)") { path throws(DiskError) in try planner.hardLink(path, to: copy) }
                    }
                    try withPath("\(file.path)/copy") { path throws(DiskError) in try planner.fileCopy(path, of: hidden, metadata: copied) }
                }
            }
        }
        #expect(report.failures.isEmpty && source.isEverythingReleased, "\(report.failures)")
        #expect(report.topLevelNames.first == Array("first".utf8) && report.topLevelNames.hasOthers)
        let tree = try readTree(directory.path("out"), including: [.contents, .modification, .hardLinks])
        #expect(tree.count == 2 * 6, "\(tree.keys.sorted())")
        for file in files {
            let names = { (names: [String]) in TestDisk.current.has(.hardLinks) ? names.map { "\(file.path)/\($0)" } : nil }
            for name in ["link-a", "link-b"] {
                let item = tree["\(file.path)/\(name)"]
                #expect(item?.contents == file.bytes && item?.mode == 0o644 && item?.modification?.seconds == 1_500_000_000, "\(file.path)/\(name): \(String(describing: item))")
                #expect(item?.hardLinks == names(["link-a", "link-b"]) ?? item?.hardLinks)
            }
            for name in ["copy", "link-of-copy-a", "link-of-copy-b"] {
                let item = tree["\(file.path)/\(name)"]
                #expect(item?.contents == file.bytes && item?.mode == 0o604 && item?.modification?.seconds == 1_450_000_000, "\(file.path)/\(name): \(String(describing: item))")
            }
            #expect(tree["\(file.path)/link-of-copy-a"]?.hardLinks == names(["link-of-copy-a", "link-of-copy-b"]) ?? tree["\(file.path)/link-of-copy-a"]?.hardLinks)
            #expect(tree["\(file.path)/copy"]?.hardLinks == ["\(file.path)/copy"])
        }
        #expect(noProbeLeft(directory.path("out")))
    }

    /// What a copy can't be made of: a token that names no file, which fails the entry alone.
    @Test func copiesOfNothing() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Self.destination("out", in: directory)
        defer { destination.close() }
        let source = SampleSource([SampleFile(path: "file", bytes: [1, 2, 3])], .whole)
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<SampleSource>) throws(DiskError) in
            // Planned without other names to come.
            let token = try await source.plan(0, &planner, storage: .plain, tag: 0)
            try withPath("copy") { path throws(DiskError) in try planner.fileCopy(path, of: token, tag: 1) }
            let hidden = try planner.hiddenCopy(of: token, tag: 2)
            #expect(hidden == .none)
        }
        #expect(report.failures.map(\.tag) == [1] && report.files == 1, "\(report.failures)")
        #expect(try treePaths(under: directory.path("out")) == ["file"])
    }

    /// Parts of one archive extracted one after another into one folder, or beside each other, each on its own share of the machine and
    /// with its own paths: as NativeArchives expands an archive within an archive.
    @Test(arguments: [false, true])
    func severalIntoOneFolder(_ atOnce: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Self.destination("out", in: directory) { $0.quarantine = Quarantine(value: Self.quarantine) }
        defer { destination.close() }
        let files = SampleTree.smallFiles, parts = Handing.allCases
        let progress = ExtractionProgress()
        @Sendable func extract(_ part: Handing) async throws {
            let name = Array("parts/\(part)".utf8)
            let folder = try destination.beneath(EntryPath(validating: name.span.bytes))
            defer { try! destination.finish(folder, at: EntryPath(validating: name.span.bytes)) }
            let source = SampleSource(files, part)
            var settings = Machine.twoCores.settings()
            settings.progress = progress
            settings.setsStage = false
            progress.addExpected(entries: files.count + SampleTree.folders.count + SampleTree.otherEntries, bytes: files.reduce(0) { $0 + $1.bytes.count + $1.resourceFork.count })
            let report = try await Self.extract(source, into: folder, settings: settings, storage: .plain)
            #expect(report.failures.isEmpty && source.isEverythingReleased, "\(part)")
        }
        if atOnce {
            try await withThrowingTaskGroup { group in
                for part in parts {
                    group.addTask(executorPreference: OwnThreads.executor) { try await extract(part) }
                }
                try await group.waitForAll()
            }
        } else {
            for part in parts {
                try await extract(part)
            }
        }
        let expected = SampleTree.expected(files, quarantine: Self.quarantine)
        for part in parts {
            let differences = try SampleTree.differences(SampleTree.read(directory.path("out/parts/\(part)")), expected)
            #expect(differences == [], "\(part)")
        }
        // The stage is the caller's.
        #expect(progress.fractionCompleted == 1 && progress.stage == .preparing, "\(progress.read())")
    }
}

/// The same tree on the disks people carry around, each with its own idea of what a file has.
@Suite(.bulk, .diskLifetimes, .needs(.diskImages)) struct EveryWayBulkTests {
    /// Every item that the volume can hold is there, with its bytes; what it can't is counted, and nothing fails.
    @Test(.timeLimit(.minutes(5)), arguments: TestVolume.FileSystem.allCases)
    func everyVolume(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let files = SampleTree.files, hasPipes = fileSystem == .hfsPlus || fileSystem == .apfs || fileSystem == .caseSensitiveAPFS
        var expected = SampleTree.expected(files)
        if !hasPipes { expected["pipe"] = nil }
        for handing in Handing.allCases {
            for (number, machine) in [Machine.twoCores, .thirtyTwoCores].enumerated() {
                let name = "\(handing)-\(machine)"
                let destination = try Destination(FilePath(volume.path(name).path(percentEncoded: false)))
                defer { destination.close() }
                let source = SampleSource(files, handing)
                let report = try await EveryWayTests.extract(
                    source, into: destination, settings: machine.settings(isTight: number % 2 == 0), storage: number == 0 ? .plain : .compressed(.compressing(.zlib, level: 1))
                )
                #expect(report.failures.isEmpty && source.isEverythingReleased, "\(name): \(report.failures)")
                #expect(report.files == files.count + 1 && report.hardLinks == 3, "\(name): \(report)")
                #expect((report.shortfalls.copiedHardLinks == 0) == fileSystem.hasHardLinks && (report.shortfalls.unsupportedItems > 0) == !hasPipes, "\(name): \(report.shortfalls)")
                // (`._` files are where a volume without extended attributes has them.)
                var tree = try readTree(volume.path(name)).filter { !$0.key.split(separator: "/").last!.hasPrefix("._") }
                if tree["symbolic"] == nil { #expect(!hasPipes, "\(name): no symbolic link") }
                tree["symbolic"] = nil
                #expect(tree.keys.sorted() == expected.keys.filter { $0 != "symbolic" }.sorted(), "\(name)")
                for (path, item) in tree where item.kind != expected[path]?.kind || item.contents != expected[path]?.contents {
                    Issue.record("\(name): \(path) is \(item)")
                }
                TreeRemoval.remove(volume.path(name).path(percentEncoded: false))
            }
        }
    }
}
