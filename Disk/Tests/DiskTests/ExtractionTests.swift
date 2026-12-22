import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// The scheduler: every entry kind planned, written by writers, finished after them.
@Suite(.diskLifetimes) struct ExtractionTests {
    /// A tree with every kind of entry and metadata item, written through the planner.
    @Test(arguments: [(1, 1), (4, 2), (16, 6)])
    func extractsEveryKindOfEntry(_ writers: Int, _ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var destinationOptions = DestinationOptions()
        destinationOptions.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: destinationOptions)
        defer { destination.close() }
        let files: [[UInt8]] = [
            testBytes(100, seed: 1, compressible: true), testBytes(70_000, seed: 2, compressible: true), [],
            testBytes(5_000, seed: 3, compressible: false), testBytes(2_000_000, seed: 4, compressible: true), Array("ro".utf8),
        ]
        let source = ArraySource(files)
        var options = ExtractionSettings()
        options.writers = writers
        options.fileSystemWidth = width
        let progress = ExtractionProgress(expectedEntries: 11, expectedBytes: files.reduce(0) { $0 + $1.count })
        options.progress = progress
        let time = EntryTimes(modification: Timestamp(seconds: 1_500_000_000))
        var attributes = ExtendedAttributeBlob()
        attributes.append(name: "com.example.a", value: ([1, 2] as [UInt8]).span.bytes)
        let blob = attributes.bytes
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("top") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o755, times: time)) }
            try withPath("top/locked") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o555, times: time)) }
            let first = try await planFile(&planner, "top/a.txt", index: 0, size: 100, metadata: EntryMetadata(mode: 0o600, times: time), hardLinked: true)
            _ = try await planFile(&planner, "top/locked/b.bin", index: 1, size: 70_000, metadata: EntryMetadata(times: time), storage: .compressed(.appleArchive))
            _ = try await planFile(&planner, "implicit/parents/empty", index: 2, size: 0)
            _ = try await planFile(&planner, "top/random", index: 3, size: 5_000, storage: .compressed(.appleArchive))
            _ = try await planFile(&planner, "top/large", index: 4, size: 2_000_000, metadata: EntryMetadata(times: time), storage: .compressed(.appleArchive))
            let readOnly = try await planFile(&planner, "top/ro", index: 5, size: 2, metadata: EntryMetadata(mode: 0o444), attachments: true)
            try planner.addExtendedAttributes(blob.span.bytes, to: readOnly)
            try withPath("top/link") { path throws(DiskError) in try planner.symbolicLink(path, target: Array("a.txt".utf8).span.bytes, metadata: EntryMetadata(times: time)) }
            try withPath("other-name") { path throws(DiskError) in try planner.hardLink(path, to: first) }
            try withPath("top/pipe") { path throws(DiskError) in try planner.specialFile(path, .fifo, metadata: EntryMetadata(mode: 0o600)) }
        }
        #expect(source.releaseCount == files.count)
        #expect(report.files == 6 && report.directories == 2 && report.symbolicLinks == 1 && report.hardLinks == 1 && report.specialFiles == 1)
        #expect(report.fileBytes == files.reduce(0) { $0 + $1.count })
        let forks = kept(2, .fileCompression) ?? 0
        #expect(report.forkFiles == forks && report.plainFiles == 6 - forks)
        #expect(progress.entries == 11)
        #expect(progress.bytes == files.reduce(0) { $0 + $1.count })
        #expect(progress.fractionCompleted == 1)
        let out = directory.path("out")
        let tree = try readTree(out, including: [.contents, .modification])
        let restored = TreeItem.Time(seconds: 1_500_000_000)
        #expect(tree["top/a.txt"]?.contents == files[0] && tree["top/a.txt"]?.mode == 0o600 && tree["top/a.txt"]?.modification == restored)
        #expect(tree["top/locked/b.bin"]?.contents == files[1])
        #expect(tree["top/locked"]?.mode == 0o555 && tree["top/locked"]?.modification == restored)
        #expect(tree["top"]?.modification == restored)
        #expect(tree["implicit/parents/empty"]?.contents == [])
        #expect(tree["top/large"]?.contents == files[4] && tree["top/large"]?.modification == restored)
        #expect(tree["top/ro"]?.mode == 0o444)
        #expect(extendedAttribute("com.example.a", of: out.appending(path: "top/ro")) == kept([1, 2], .extendedAttributes))
        #expect(tree["top/link"]?.linkTarget == "a.txt" && tree["top/link"]?.modification == restored)
        #expect(tree["top/pipe"]?.kind == .fifo)
        #expect(stat(out.appending(path: "other-name"))!.st_ino == stat(out.appending(path: "top/a.txt"))!.st_ino)
        #expect(decmpfsType(out.appending(path: "top/locked/b.bin")) == kept(14, .fileCompression))
        #expect(decmpfsType(out.appending(path: "top/random")) == nil)
    }

    /// The passes after the writers reach every item whatever their width: 13 hard links and 7 folders with times, so
    /// most widths leave the last of the passes' spread strides short.
    @Test(arguments: 1...7)
    func passesReachEveryItem(_ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = (0..<13).map { testBytes(10 + $0, seed: UInt64($0), compressible: true) }
        var options = ExtractionSettings()
        options.passWidth = width
        let time = EntryTimes(modification: Timestamp(seconds: 1_500_000_000))
        let report = try await Extraction.run(into: destination, source: ArraySource(files), settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for folder in 0..<7 {
                try withPath("d\(folder)") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o755, times: time)) }
            }
            for index in 0..<13 {
                let file = try await planFile(&planner, "d\(index % 7)/f\(index)", index: index, size: files[index].count, hardLinked: true)
                try withPath("d\((index + 3) % 7)/l\(index)") { path throws(DiskError) in try planner.hardLink(path, to: file) }
            }
        }
        #expect(report.hardLinks == 13 && report.directories == 7)
        let out = directory.path("out")
        let tree = try readTree(out, including: [.modification])
        for index in 0..<13 {
            let file = stat(out.appending(path: "d\(index % 7)/f\(index)"))
            #expect(file != nil && stat(out.appending(path: "d\((index + 3) % 7)/l\(index)"))?.st_ino == file?.st_ino, "link \(index)")
        }
        for folder in 0..<7 {
            #expect(tree["d\(folder)"]?.modification == TreeItem.Time(seconds: 1_500_000_000), "folder \(folder)")
        }
    }

    /// Several writes per file, gathered (small) or streamed (large), give the same tree as one write.
    @Test(arguments: [1, 3])
    func gathersAndStreams(_ writes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let entries = (0..<40).map { ("d\($0 % 4)/f\($0)", testBytes($0 * 9_973 % 300_000, seed: UInt64($0), compressible: $0 % 3 != 0)) }
        var options = ExtractionSettings()
        options.stagingCapacity = 100_000
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let (report, source) = try await extract(entries, into: destination, options: options, storage: .compressed(.appleArchive), writesPerFile: writes)
        #expect(report.files == entries.count && source.releaseCount == entries.count)
        for (path, bytes) in entries {
            #expect(try readItem(at: directory.path("out/\(path)")).contents == bytes, "\(path)")
        }
    }

    /// A file in pieces, compressed in parallel and in place, across bridges (pieces smaller than a chunk), and one
    /// whose fork doesn't pay (rewritten plain from it).
    @Test(arguments: [(12_000, true), (100_000, true), (1 << 20, true), (12_000, false), (200_000, false)])
    func writesLargeFilesInPieces(_ pieceSize: Int, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 3_000_000 + 17
        let bytes = testBytes(size, seed: 11, compressible: compressible)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var options = ExtractionSettings()
        options.writers = 6
        // Every byte counted, those of pieces bridged into a later piece's job (no chunk ends in them) included.
        let progress = ExtractionProgress(expectedEntries: 1, expectedBytes: size)
        options.progress = progress
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: .compressed(.appleArchive),
                                                 first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            #expect(file.isCompressed == TestDisk.current.has(.fileCompression))
            #expect(file.entry == .none)
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        #expect(source.releaseCount == pieces.count + source.retainCount)
        #expect(report.files == 1)
        #expect(progress.bytes == size && progress.entries == 1)
        #expect(progress.fractionCompleted == 1)
        let url = directory.path("out/big")
        #expect(try readItem(at: url).contents == bytes)
        #expect(decmpfsType(url) == (compressible ? kept(14, .fileCompression) : nil))
        // The same file written whole is stored the same.
        let whole = try Destination(directory.filePath("whole"))
        defer { whole.close() }
        var writer = FileWriter(whole)
        try withPath("big") { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.appleArchive)) }
        #expect(decmpfsStoredBytes(url) == decmpfsStoredBytes(directory.path("whole/big")))
    }

    /// Entries skipped under `ExistingItemPolicy.skip` (something kept there) never counted done: the progress ended at
    /// 1 of 2. A file written whole or streamed, a symbolic link, and a FIFO, each kept, count done with their bytes.
    @Test func countsSkippedEntriesDone() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.filePath("out")
        var options = DestinationOptions()
        options.existingItems = .skip
        let destination = try Destination(out, options: options)
        defer { destination.close() }
        for name in ["whole", "streamed", "link", "fifo"] {
            _ = FileManager.default.createFile(atPath: out.string + "/" + name, contents: Data([9]))
        }
        let files = [[UInt8](repeating: 1, count: 2), testBytes(200_000, seed: 14, compressible: false), [3, 3, 3]]
        let progress = ExtractionProgress(expectedEntries: 5, expectedBytes: files.reduce(0) { $0 + $1.count })
        var settings = ExtractionSettings()
        settings.progress = progress
        settings.stagingCapacity = 64 << 10
        let report = try await Extraction.run(into: destination, source: ArraySource(files, writesPerFile: 4), settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "whole", index: 0, size: files[0].count)
            _ = try await planFile(&planner, "streamed", index: 1, size: files[1].count)
            _ = try await planFile(&planner, "new", index: 2, size: files[2].count)
            try withPath("link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("new".utf8).span.bytes) }
            try withPath("fifo") { path throws(DiskError) in try planner.specialFile(path, .fifo) }
        }
        #expect(report.skipped == 4 && report.files == 1)
        #expect(progress.entries == 5 && progress.bytes == progress.expectedBytes)
        #expect(progress.fractionCompleted == 1)
    }

    /// Pieces that don't tile the file (a gap, an overlap, an empty one, one past its end) were taken as given: a
    /// compressed file's chunk lengths came out negative and trapped. And a plan that ended with the file still open
    /// dropped it without a word. Each fails the file now (removed), recorded for its tag or stopping the extraction.
    @Test(arguments: [false, true])
    func refusesPiecesThatDontTileTheFile(_ stops: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 100_000
        let bytes = testBytes(size, seed: 13, compressible: true)
        // (where, count) after a first piece of 30,000 at 0; `nil`: the plan ends there.
        let cases: [(String, (Int, Int)?)] = [
            ("gap", (40_000, 30_000)), ("overlap", (20_000, 30_000)), ("empty", (30_000, 0)), ("past", (30_000, 80_000)), ("unfinished", nil),
        ]
        for (name, second) in cases {
            let pieces = [Array(bytes[0..<30_000]), Array(bytes[30_000..<100_000])]
            let source = ArraySource([[7]], pieces: pieces)
            let destination = try Destination(directory.filePath("\(name)-\(stops)"))
            defer { destination.close() }
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = stops
            let run = { () async throws(ExtractionError<DiskError, DecodingFailure>) -> ExtractionReport<DecodingFailure> in
                try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    let file = try await withPathAsync("big") { path async throws(DiskError) in
                        try await planner.beginLargeFile(path, size: size, storage: .compressed(.appleArchive), first: bytes.span.bytes, minimumPieceSize: 10_000, tag: 5)
                    }
                    try await planner.piece(-1, of: file, at: 0, count: 30_000)
                    if let (offset, count) = second {
                        try await planner.piece(-2, of: file, at: offset, count: count)
                        // The planner goes on with other entries.
                        _ = try await planFile(&planner, "after", index: 0, size: 1)
                    }
                }
            }
            if stops {
                await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self, "\(name)") { _ = try await run() }
            } else {
                let report = try await run()
                #expect(report.failures.map(\.tag) == [5], "\(name)")
                #expect(report.files == (second == nil ? 0 : 1), "\(name)")
            }
            #expect(!FileManager.default.fileExists(atPath: directory.path("\(name)-\(stops)/big").path), "\(name)")
            // Every piece given is released once (and `after`'s file, planned only when the failure didn't stop).
            #expect(source.releaseCount == (second == nil ? 1 : stops ? 2 : 3) + source.retainCount, "\(name)")
        }
    }

    /// A streamed file (a single compressed stream's output: its size known only at its last piece) is written plain,
    /// whatever the pieces' sizes, its size and bytes counted; one cut off before its last piece is removed.
    @Test(arguments: [1, 3, 47])
    func writesStreamedFiles(_ pieceCount: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // Uneven pieces, the last short: a decoder's chunks.
        let pieceSize = 65_536 + 13
        let size = pieceSize * (pieceCount - 1) + 1_001
        let bytes = testBytes(size, seed: 12, compressible: true)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        #expect(pieces.count == pieceCount)
        for cutOff in [false, true] {
            let source = ArraySource([], pieces: pieces)
            let destination = try Destination(directory.filePath("out-\(cutOff)"))
            defer { destination.close() }
            var options = ExtractionSettings()
            options.writers = 4
            let progress = ExtractionProgress(expectedEntries: 1, expectedBytes: size)
            options.progress = progress
            let run = { () async throws(ExtractionError<DiskError, DecodingFailure>) -> ExtractionReport<DecodingFailure> in
                try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    let file = try await withPathAsync("streamed") { path async throws(DiskError) in
                        try await planner.beginStreamedFile(path, metadata: EntryMetadata(mode: 0o640))
                    }
                    #expect(!file.isCompressed)
                    var offset = 0
                    for index in pieces.indices {
                        let isLast = index == pieces.count - 1
                        if cutOff, isLast { throw .invalidMetadata("cut off") }
                        try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count, isLast: isLast)
                        offset += pieces[index].count
                    }
                }
            }
            if cutOff {
                await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) { _ = try await run() }
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("out-true").path).isEmpty)
                #expect(source.releaseCount == pieces.count - 1 + source.retainCount)
                continue
            }
            let report = try await run()
            #expect(source.releaseCount == pieces.count + source.retainCount)
            #expect(report.files == 1)
            #expect(progress.bytes == size && progress.entries == 1)
            let item = try readItem(at: directory.path("out-false/streamed"))
            #expect(item.contents == bytes)
            #expect(item.mode == 0o640)
            #expect(decmpfsType(directory.path("out-false/streamed")) == nil)
        }
    }

    /// With failures recorded instead of stopping: the rest is extracted, failures listed by tag, contents released.
    @Test func recordsFailuresAndGoesOn() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<20).map { testBytes(1_000 + $0, seed: UInt64($0), compressible: true) }
        let source = ArraySource(files, failing: 7)
        var options = ExtractionSettings()
        options.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        // An existing file where one entry goes.
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        try Data([9]).write(to: directory.path("out/f3"))
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count, tag: index)
            }
        }
        #expect(source.releaseCount == files.count)
        #expect(Set(report.failures.map(\.tag)) == [3, 7])
        // The source's own error, as it threw it.
        let decoding = report.failures.first { $0.tag == 7 }?.error
        #expect(decoding == .source(DecodingFailure(file: 7)))
        #expect(report.files == 18)
        #expect(!FileManager.default.fileExists(atPath: directory.path("out/f7").path))
        #expect(try readItem(at: directory.path("out/f3")).contents == [9])
    }

    /// A source can fail a file after writing all of it (a checksum it computes as it goes): whole, gathered, streamed,
    /// batched, plain and compressed, the file is removed and its permit given back (with a width of 1, a permit kept
    /// would stop every later file), and the rest is written.
    @Test(arguments: [1, 3])
    func failsFilesAfterTheirLastWrite(_ writes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // Small (whole or gathered), 300 KB (gathered with 3 writes: one batch), 2 MB (several batches, or streamed), empty.
        let sizes = [100, 5_000, 300_000, 2_000_000, 0, 7_000]
        let files = sizes.enumerated().map { testBytes($0.element, seed: UInt64($0.offset), compressible: true) }
        for (name, storage) in [("plain", Storage.plain), ("compressed", .compressed(.appleArchive))] {
            let source = ArraySource(files, writesPerFile: writes, failingAfterWriting: [0, 2, 3, 4])
            var options = ExtractionSettings()
            options.writers = 2
            options.fileSystemWidth = 1
            options.stopsOnFirstFailure = false
            let out = "out-\(name)"
            let destination = try Destination(directory.filePath(out))
            defer { destination.close() }
            let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                for index in files.indices {
                    _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count, storage: storage, tag: index)
                }
            }
            #expect(Set(report.failures.map(\.tag)) == [0, 2, 3, 4])
            #expect(report.failures.allSatisfy { $0.error == .source(DecodingFailure(file: $0.tag)) })
            #expect(report.files == 2 && source.releaseCount == files.count)
            for index in files.indices {
                let exists = FileManager.default.fileExists(atPath: directory.path("\(out)/f\(index)").path)
                #expect(exists == !source.failingAfterWriting.contains(index), "\(index)")
            }
            #expect(try readItem(at: directory.path("\(out)/f5")).contents == files[5])
        }
    }

    /// The first failure stops everything and is thrown; contents are still all released.
    @Test func stopsAtTheFirstFailure() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<200).map { testBytes(500, seed: UInt64($0), compressible: true) }
        let source = ArraySource(files, failing: 3)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let calls = RelaxedCounter()
        do {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                for index in files.indices {
                    calls.add()
                    _ = try await planFile(&planner, "f\(index)", index: index, size: 500)
                }
            }
            Issue.record("no error")
        } catch {
            // The source's own error, as it threw it.
            guard case let .source(failure) = error else { Issue.record("\(error)"); return }
            #expect(failure == DecodingFailure(file: 3))
        }
        // Every file handed to the planner (it stops taking them once stopped) is released once.
        #expect(source.releaseCount == calls.value)
    }

    /// A size that doesn't match the contents fails the file (and removes it).
    @Test func checksContentsAgainstTheSize() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = ArraySource([[1, 2, 3]], writesPerFile: 3)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "short", index: 0, size: 4)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path("out/short").path))
    }

    /// A plan's own error comes back as `.plan`, after the writers finish what was queued.
    @Test func returnsThePlansOwnError() async throws {
        struct WalkerError: Error {}
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = ArraySource([[1]])
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        do {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(WalkerError) in
                _ = try? await planFile(&planner, "one", index: 0, size: 1)
                throw WalkerError()
            }
            Issue.record("no error")
        } catch {
            guard case .plan = error else { Issue.record("\(error)"); return }
        }
        #expect(source.releaseCount == 1)
    }
}

/// `withPath` for async bodies.
func withPathAsync<R>(_ path: String, _ body: (EntryPath) async throws(DiskError) -> R) async throws(DiskError) -> R {
    let bytes = Array(path.utf8)
    return try await body(EntryPath(validating: bytes.span.bytes))
}

extension ExtractionTests {
    /// A queue of two jobs and one writer: the planner waits for room again and again (`JobQueue.push`'s full path,
    /// which a debug build trapped on, destroying the `.full` it switched on as a continuation).
    @Test func plannerWaitsForRoomInTheQueue() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let entries = (0..<200).map { index in ("d\(index % 7)/f\(index)", testBytes(index * 37, seed: UInt64(index), compressible: true)) }
        var options = ExtractionSettings()
        options.writers = 1
        options.queueCapacity = 2
        options.queuePathBytes = 64
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let (report, source) = try await extract(entries, into: destination, options: options, storage: .compressed(.appleArchive))
        #expect(report.files == entries.count && source.releaseCount == entries.count)
        for (path, bytes) in entries {
            #expect(try readItem(at: directory.path("out/\(path)")).contents == bytes)
        }
    }
}

@Suite(.bulk, .diskLifetimes) struct ExtractionBulkTests {
    /// Thousands of files, every writer and width combination, random sizes and storage: the tree matches, every
    /// content released once.
    @Test(arguments: [(1, 1), (2, 1), (8, 4), (24, 6), (32, 12)])
    func stress(_ writers: Int, _ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var generator = SplitMix64(seed: UInt64(writers * 100 + width))
        let entries = (0..<3_000).map { index -> (String, [UInt8]) in
            let size = Int(generator.next() % 200_000) >> Int(generator.next() % 8)
            return ("d\(index % 37)/e\(index % 5)/f\(index)", testBytes(size, seed: UInt64(index), compressible: index % 4 != 0))
        }
        var options = ExtractionSettings()
        options.writers = writers
        options.fileSystemWidth = width
        options.queueCapacity = 64
        options.queuePathBytes = 4_096
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let (report, source) = try await extract(entries, into: destination, options: options, storage: .compressed(.appleArchive), writesPerFile: Int(generator.next() % 3) + 1)
        #expect(report.files == entries.count && source.releaseCount == entries.count)
        for (path, bytes) in entries {
            #expect(try readItem(at: directory.path("out/\(path)")).contents == bytes)
        }
    }
}

/// Progress as a bar reads it: bytes and entries together, never going back.
@Suite(.diskLifetimes) struct ProgressTests {
    /// Each entry weighs 64 KiB against bytes; counts past a total count as the total.
    @Test func weighsEntriesAgainstBytes() {
        let weight = ExtractionProgress.defaultEntryWeight
        func fraction(_ entries: Int, of expectedEntries: Int, _ bytes: Int, of expectedBytes: Int) -> Double? {
            ExtractionProgress.fraction(entries: entries, of: expectedEntries, bytes: bytes, of: expectedBytes)
        }
        #expect(fraction(50, of: 0, 500, of: 0) == nil)
        #expect(fraction(50, of: 0, 500, of: 1_000) == 0.5)
        #expect(fraction(50, of: 200, 500, of: 0) == 0.25)
        #expect(fraction(50, of: 100, 0, of: 100 * weight) == 0.25)
        #expect(fraction(50, of: 100, 100 * weight, of: 100 * weight) == 0.75)
        #expect(fraction(100, of: 100, 100 * weight, of: 100 * weight) == 1)
        // A `.xip`'s hard links: every byte written, a fifth of the entries still to make.
        let bytes = 4_000_000_000
        #expect(fraction(80_000, of: 100_000, bytes, of: bytes)! < 0.96)
        #expect(fraction(300, of: 200, 2_000, of: 1_000) == 1)
        #expect(fraction(-5, of: 10, -5, of: 10) == 0)
        #expect(ExtractionProgress.fraction(entries: 1, of: 2, bytes: 0, of: 0, entryWeight: 1) == 0.5)
    }

    /// A reading's fraction never goes below an earlier one's, when the totals grow under it.
    @Test func readingsNeverGoBack() {
        let progress = ExtractionProgress(expectedEntries: 10, expectedBytes: 0)
        #expect(progress.read().fraction == 0)
        progress.slot(0).add(entries: 5, bytes: 1_000)
        let half = progress.read()
        #expect(half == ExtractionProgress.Reading(entries: 5, bytes: 1_000, expectedEntries: 10, expectedBytes: 0, fraction: 0.5))
        // The walk finds twice as many entries: the bar stays where it was.
        progress.addExpected(entries: 10, bytes: 0)
        #expect(progress.read().fraction == 0.5 && progress.fractionCompleted == 0.5)
        progress.slot(1).add(entries: 11, bytes: 0)
        #expect(progress.read().fraction == 0.8)
        #expect(ExtractionProgress().read().fraction == nil)
    }
}

/// Errors composed, not flattened: a source's own error and Disk's stay apart, each as it was thrown.
@Suite(.diskLifetimes) struct ErrorTests {
    /// An entry's error is Disk's or the source's; the extraction's adds the plan's own.
    @Test func composesEntryAndExtractionErrors() {
        let disk = EntryError<DecodingFailure>.disk(.exists("a"))
        let source = EntryError<DecodingFailure>.source(DecodingFailure(file: 2))
        #expect(disk != source && disk == .disk(.exists("a")))
        #expect(ExtractionError<Never, DecodingFailure>(source) == .source(DecodingFailure(file: 2)))
        #expect(ExtractionError<Never, DecodingFailure>(disk) == .disk(.exists("a")))
        #expect("\(EntryFailure(path: "d/f", tag: 1, error: disk))" == "d/f: already exists: a")
    }

    /// A planner call after a source's failure stopped the extraction throws `.stopped` (the plan's closure can't
    /// carry the source's type); the extraction's error is the source's own.
    @Test(.ownThreads(timeLimit: .minutes(1))) func plannerCallsAfterASourceFailureThrowStopped() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource((0..<50).map { [UInt8(truncatingIfNeeded: $0)] }, failing: 0)
        let seen = Mutex<DiskError?>(nil)
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.source(DecodingFailure(file: 0))) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                // The rest planned once the failing file is released (its failure handled), however long that takes.
                do throws(DiskError) {
                    _ = try await planFile(&planner, "f0", index: 0, size: 1)
                    await source.released.until { $0 >= 1 }
                    for index in 1..<50 {
                        _ = try await planFile(&planner, "f\(index)", index: index, size: 1)
                    }
                } catch {
                    seen.withLock { $0 = error }
                    throw error
                }
            }
        }
        #expect(seen.withLock { $0 } == .stopped)
    }
}
