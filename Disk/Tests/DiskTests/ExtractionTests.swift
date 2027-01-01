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

/// Extractions, one matter at a time. (Every way a file's bytes come, on every machine, in one tree: ``EveryWayTests``.)
@Suite(.diskLifetimes) struct ExtractionTests {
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

    /// A file in pieces: smaller than a 64 KiB chunk, of some chunks, and of more than are written at once, their ends on a chunk's and
    /// off it; of bytes that compress, and of bytes that don't (stored plain in the end). Stored as the same file written whole is.
    @Test(arguments: [(12_000, 1_100_017, true), (100_000, 1_100_017, true), (1 << 20, 2_100_017, true), (12_000, 300_001, false), (200_000, 1_100_017, false), (1_048_573, 2_200_000, false)])
    func writesLargeFilesInPieces(_ pieceSize: Int, _ size: Int, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(size, seed: 11, compressible: compressible)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var options = ExtractionSettings()
        options.writers = 6
        // Every byte is counted, those of pieces that end no chunk too.
        let progress = ExtractionProgress(expectedEntries: 1, expectedBytes: size)
        options.progress = progress
        let storage = Storage.compressed(.appleArchiveLZFSE)
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: storage, first: bytes.span.bytes, minimumPieceSize: pieceSize)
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
        #expect((decmpfsType(url) != nil) == (compressible && TestDisk.current.has(.fileCompression)))
        let whole = try Destination(directory.filePath("whole"))
        defer { whole.close() }
        var writer = FileWriter(whole)
        try withPath("big") { try writer.writeFile($0, contents: bytes.span.bytes, storage: storage) }
        #expect(decmpfsStoredBytes(url) == decmpfsStoredBytes(directory.path("whole/big")))
    }

    /// Entries of every kind that can't be made, beneath a file that was there: each fails alone, with its own path and tag, its contents
    /// given back and what comes after it for it passed over; the rest is extracted.
    @Test(arguments: [false, true]) func everyKindOfEntryFailsAlone(_ stops: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: directory.path("out/taken"))
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let large = SampleTree.runs(150_000)
        let source = ArraySource([[1], [2, 3]], pieces: [large, large])
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = stops
        let attribute = WriterAttributeTests.blobs[0], given = Watched(0)
        let kinds = ["file", "attributes", "folder", "symbolic", "reserved", "pipe", "copy", "hard", "large", "streamed", "sparse"]
        @Sendable func plan(_ kind: String, at path: String, _ tag: Int, _ planner: inout Planner<ArraySource>) async throws(DiskError) {
            func add(to token: EntryToken) throws(DiskError) { if token != .none { try planner.addExtendedAttributes(attribute.span.bytes, to: token) } }
            switch kind {
            case "file", "attributes":
                given.update { $0 += 1 }
                try await add(to: planFile(&planner, path, index: 1, size: 2, attachments: true, tag: tag))
            case "folder": try add(to: withPath(path) { path throws(DiskError) in try planner.directory(path, attachments: true, tag: tag) })
            case "symbolic": try add(to: withPath(path) { path throws(DiskError) in try planner.symbolicLink(path, target: Array("x".utf8).span.bytes, attachments: true, tag: tag) })
            case "reserved":
                let link = try withPath(path) { path throws(DiskError) in try planner.reserveSymbolicLink(path, tag: tag) }
                try planner.fillSymbolicLink(link, target: Array("x".utf8).span.bytes)
            case "pipe": try withPath(path) { path throws(DiskError) in try planner.specialFile(path, .fifo, tag: tag) }
            case "copy", "hard":
                try withPath(path) { path throws(DiskError) in
                    try withPath("first") { target throws(DiskError) in
                        if kind == "copy" { try planner.fileCopy(path, ofPath: target, tag: tag) } else { try planner.hardLink(path, toPath: target, tag: tag) }
                    }
                }
            case "large", "streamed":
                let file = try await withPathAsync(path) { path async throws(DiskError) in
                    kind == "large"
                        ? try await planner.beginLargeFile(path, size: large.count, first: RawSpan(), minimumPieceSize: large.count, attachments: true, tag: tag)
                        : try await planner.beginStreamedFile(path, attachments: true, tag: tag)
                }
                try add(to: file.entry)
                given.update { $0 += 1 }
                try await planner.piece(kind == "large" ? -1 : -2, of: file, at: 0, count: large.count, isLast: true)
            default:
                given.update { $0 += 1 }
                let layout = SparseFileTests.Layout(name: "", regions: [], size: 100_000)
                _ = try await SparseFileTests.plan(layout, path, &planner, ArraySource([]), tag: tag)
            }
        }
        for kind in stops ? kinds : ["all"] {
            given.update { $0 = 0 }
            let before = source.releaseCount, name = stops ? "first-\(kind)" : "first"
            let run = { () async throws(ExtractionError<DiskError, DecodingFailure>) -> ExtractionReport<DecodingFailure> in
                try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    given.update { $0 += 1 }
                    _ = try await planFile(&planner, name, index: 0, size: 1, tag: 100)
                    for (tag, each) in kinds.enumerated() where !stops || each == kind {
                        try await plan(each, at: "taken/\(each)", tag, &planner)
                    }
                    given.update { $0 += 1 }
                    _ = try await planFile(&planner, "last", index: 1, size: 2, tag: 101)
                }
            }
            if stops {
                do {
                    _ = try await run()
                    Issue.record("\(kind) didn't fail")
                } catch {
                    guard case .disk = error else { Issue.record("\(kind): \(error)"); continue }
                }
            } else {
                let report = try await run()
                #expect(report.failures.map(\.tag).sorted() == Array(kinds.indices), "\(report.failures)")
                for failure in report.failures {
                    #expect(failure.path == "taken/" + kinds[failure.tag])
                }
                #expect(report.files == 2 && report.hardLinks == 0 && report.symbolicLinks == 0 && report.specialFiles == 0, "\(report)")
                #expect(try readTree(directory.path("out")).mapValues(\.contents) == ["taken": Array("mine".utf8), "first": [1], "last": [2, 3]])
            }
            // (What stands for a sparse file's nothing needn't come back: releasing it does nothing.)
            if !stops || kind != "sparse" { #expect(source.releaseCount - before == given.value, "\(kind): \(source.releaseCount - before) of \(given.value) released") }
        }
        #expect(try readItem(at: directory.path("out/taken")).contents == Array("mine".utf8))
    }

    /// Where the time went, when asked (`unwrap -v`): some for each kind of work there was, and for none there wasn't; otherwise nothing.
    @Test(arguments: [false, true]) func timings(_ collects: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var settings = ExtractionSettings()
        settings.collectsTimings = collects
        let files = [testBytes(1_000, seed: 1, compressible: true), SampleTree.runs(200_000), SampleTree.runs(1_200_000)]
        let source = ArraySource(files, pieces: [files[1]])
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count, storage: .compressed(.compressing(.zlib, level: 1)))
            }
            let file = try await withPathAsync("large") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: files[1].count, first: RawSpan(), minimumPieceSize: files[1].count)
            }
            try await planner.piece(-1, of: file, at: 0, count: files[1].count)
        }
        #expect(report.files == 4 && report.seconds > 0 && report.phaseSeconds[.planning] != nil)
        #expect(report.writerSeconds.values.allSatisfy { $0 > 0 })
        #expect(report.writerSeconds.isEmpty == !collects)
        if collects { #expect(report.writerSeconds[.compress] != nil || TestDisk.current.has(.fileCompression) == false, "\(report.writerSeconds)") }
    }

    /// Contents in memory for the whole extraction, by where they are in it: a source ready made.
    @Test func contentsInMemory() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let bytes = testBytes(90_000, seed: 3, compressible: true), cuts = [0, 0, 1, 700, 70_000, 90_000]
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 16)
        defer { memory.deallocate() }
        memory.copyBytes(from: bytes)
        let source = MemorySource(base: UnsafeRawPointer(memory.baseAddress!), count: bytes.count)
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<MemorySource>) throws(DiskError) in
            for index in 1..<cuts.count {
                _ = try await planFile(&planner, "f\(index)", index: cuts[index - 1]..<cuts[index], size: cuts[index] - cuts[index - 1])
            }
        }
        #expect(report.files == cuts.count - 1 && report.fileBytes == bytes.count)
        for index in 1..<cuts.count {
            #expect(try readItem(at: directory.path("out/f\(index)")).contents == Array(bytes[cuts[index - 1]..<cuts[index]]), "\(index)")
        }
    }

    /// Nothing to extract is no failure, and no work: the folder is there, and that's all.
    @Test(arguments: Machine.allCases)
    func nothingToExtract(_ machine: Machine) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = machine.settings()
        settings.progress = progress
        let report = try await Extraction.run(into: destination, source: ArraySource([]), settings: settings) { (_: inout Planner<ArraySource>) throws(DiskError) in }
        #expect(report.files == 0 && report.directories == 0 && report.failures.isEmpty && report.topLevelNames.first == nil)
        #expect(progress.entries == 0 && progress.stage == .finishing)
        #expect(try treePaths(under: directory.path("out")).isEmpty)
    }

    /// One small extraction after another, whatever their width: each is complete, and leaves nothing the next one trips over.
    @Test func oneExtractionAfterAnother() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<30).map { testBytes(100 + $0, seed: UInt64($0), compressible: false) }
        for round in 0..<40 {
            var settings = ExtractionSettings()
            settings.writers = 1 + round % 4
            settings.fileSystemWidth = 1 + round % 3
            let destination = try Destination(directory.filePath("out\(round)"))
            defer { destination.close() }
            let (report, _) = try await extract(files.indices.map { ("f\($0)", files[$0]) }, into: destination, options: settings)
            #expect(report.files == files.count)
        }
    }

    /// Small files planned before, between, and after a large one's pieces, as an archive's walker comes to them: each has its own bytes,
    /// whoever waits for whom.
    @Test(.timeLimit(.minutes(1)), arguments: [(1, true), (2, true), (3, false)])
    func smallFilesAroundALargeOne(_ writers: Int, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 600_003, pieceSize = 40_000
        let bytes = testBytes(size, seed: 5, compressible: compressible)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let small = (0..<60).map { testBytes(300 + $0 * 7, seed: UInt64(100 + $0), compressible: $0 % 2 == 0) }
        let source = ArraySource(small, pieces: pieces)
        let storage = Storage.compressed(.compressing(.zlib, level: 1))
        var settings = ExtractionSettings()
        settings.writers = writers
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for index in 0..<20 {
                _ = try await planFile(&planner, "a/f\(index)", index: index, size: small[index].count, storage: storage)
            }
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: storage, first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
                guard index == pieces.count / 2 else { continue }
                for index in 20..<40 {
                    _ = try await planFile(&planner, "b/f\(index)", index: index, size: small[index].count, storage: storage)
                }
            }
            for index in 40..<60 {
                _ = try await planFile(&planner, "c/f\(index)", index: index, size: small[index].count, storage: storage)
            }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.files == small.count + 1)
        #expect(try readItem(at: directory.path("out/big")).contents == bytes)
        for index in small.indices {
            let folder = index < 20 ? "a" : index < 40 ? "b" : "c"
            #expect(try readItem(at: directory.path("out/\(folder)/f\(index)")).contents == small[index])
        }
    }

    /// Several failures of two kinds among small files (something's there already; a source that fails after its last byte): each names its
    /// own entry and tag, and every other file is made.
    @Test(arguments: [1, 4])
    func everyFailureIsItsOwn(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let entries = (0..<40).map { ("d/f\($0)", testBytes(100 + $0 * 61, seed: UInt64($0), compressible: $0 % 3 != 0)) }
        let taken: Set = [7, 23], failing: Set = [11, 30]
        try FileManager.default.createDirectory(at: directory.path("out/d"), withIntermediateDirectories: true)
        for index in taken {
            try Data([9]).write(to: directory.path("out/d/f\(index)"))
        }
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource(entries.map(\.1), failingAfterWriting: failing)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, entry) in entries.enumerated() {
                _ = try await planFile(&planner, entry.0, index: index, size: entry.1.count, storage: .compressed(.appleArchive), tag: 1_000 + index)
            }
        }
        let failed = Dictionary(uniqueKeysWithValues: report.failures.map { ($0.tag - 1_000, $0) })
        #expect(Set(failed.keys) == taken.union(failing), "\(report.failures)")
        for index in taken {
            #expect(failed[index]?.path == "d/f\(index)" && failed[index]?.error == .disk(.exists("d/f\(index)")))
            #expect(try readItem(at: directory.path("out/d/f\(index)")).contents == [9])
        }
        for index in failing {
            #expect(failed[index]?.path == "d/f\(index)" && failed[index]?.error == .source(DecodingFailure(file: index)))
            #expect(!FileManager.default.fileExists(atPath: directory.path("out/d/f\(index)").path))
        }
        #expect(report.files == entries.count - taken.count - failing.count && source.releaseCount == entries.count)
        for (index, entry) in entries.enumerated() where !taken.contains(index) && !failing.contains(index) {
            #expect(try readItem(at: directory.path("out/\(entry.0)")).contents == entry.1, "\(entry.0)")
        }
    }

    /// A source can fail a file after writing all of it (a checksum it computes as it goes), whatever the file's size, in one write or
    /// several, plain and compressed: the file is removed, and the next ones are written, though only one may be at a time.
    @Test(arguments: [1, 3])
    func failsFilesAfterTheirLastWrite(_ writes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let sizes = [100, 5_000, 300_000, 1_100_000, 0, 7_000]
        let files = sizes.enumerated().map { SampleTree.runs($0.element, seed: UInt8($0.offset)) }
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

    #if DEBUG
    /// A large file whose piece can't be written (a full volume: its `pwrite`, or its resource fork's `fsetxattr`) while later ones wait
    /// for it: the volume's error, once, and the file is gone. (A piece woken by the failure said "an earlier piece of the file failed",
    /// and that became the extraction's error, in most compressed runs.) Compressed only where the disk stores forks.
    @Test(.timeLimit(.minutes(2)), arguments: [(false, true), (true, true), (false, false), (true, false)].filter { !$0.0 || TestDisk.current.has(.fileCompression) })
    func aFullVolumeIsReportedAsItself(_ compressed: Bool, _ stops: Bool) async throws {
        let size = 800_000, pieceSize = 50_000
        let bytes = testBytes(size, seed: 4, compressible: true)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let storage = compressed ? Storage.compressed(.compressing(.zlib, level: 1)) : .plain
        for _ in 0..<12 {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let source = ArraySource([], pieces: pieces)
            var settings = ExtractionSettings()
            settings.writers = 4
            settings.fileSystemWidth = 2
            settings.stopsOnFirstFailure = stops
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let faults = SyscallFaults(failing: compressed ? [.fsetxattr: ENOSPC] : [.pwrite: ENOSPC])
            var errors: [EntryError<DecodingFailure>] = []
            do {
                let report = try await faults.run { () async throws in
                    try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                        let file = try await withPathAsync("big") { path async throws(DiskError) in
                            try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: storage, first: bytes.span.bytes, minimumPieceSize: pieceSize)
                        }
                        var offset = 0
                        for index in pieces.indices {
                            try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                            offset += pieces[index].count
                        }
                    }
                }
                errors = report.failures.map(\.error)
            } catch let failure as ExtractionError<DiskError, DecodingFailure> {
                guard case let .disk(error) = failure else { Issue.record("\(failure)"); continue }
                errors = [.disk(error)]
            }
            #expect(errors.count == 1, "\(errors)")
            if case let .disk(error)? = errors.first { #expect(error.isVolumeFull, "\(error)") }
            #expect(!FileManager.default.fileExists(atPath: directory.path("out/big").path))
        }
    }
    #endif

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

    /// A source that writes more than the plan's size, goes on after the last byte, or writes nothing of a file that has some: the file fails
    /// and is gone, whichever way it's written.
    @Test(arguments: [(size: 4, writes: [3, 3]), (4, [5]), (4, [4, 1]), (4, []), (0, [1]), (3_000_000, [2_000_000, 1_000_001]), (3_000_000, [])] as [(size: Int, writes: [Int])])
    func contentsThatArentTheSize(_ size: Int, _ writes: [Int]) async throws {
        final class Source: ContentSource, Sendable {
            let writes: [Int]
            init(_ writes: [Int]) { self.writes = writes }
            func write(_: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
                for count in writes {
                    let bytes = [UInt8](repeating: 1, count: count)
                    do throws(DiskError) { try await output.write(bytes.span.bytes) } catch { throw .disk(error) }
                }
            }

            func release(_: Int) {}
        }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let report = try await Extraction.run(into: destination, source: Source(writes), settings: settings) { (planner: inout Planner<Source>) throws(DiskError) in
            _ = try await planFile(&planner, "file", index: 0, size: size, tag: 7)
        }
        #expect(report.failures.map(\.tag) == [7] && report.files == 0, "\(report.failures)")
        if case .disk(.invalidMetadata)? = report.failures.first?.error {} else { Issue.record("\(report.failures)") }
        #expect(try treePaths(under: directory.path("out")).isEmpty)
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
    /// A plan far ahead of one writer: it waits for room in the queue again and again, for entries and for their paths' bytes, and every
    /// file is written. (Archives fill both: 16,384 entries, or 4 MiB of paths. `queuePathBytes` is a setting only so that a test can.)
    @Test func plannerWaitsForRoomInTheQueue() async throws {
        let entries = (0..<200).map { index in ("d\(index % 7)/f\(index)", testBytes(index * 37, seed: UInt64(index), compressible: true)) }
        for (capacity, pathBytes) in [(2, 4_096), (1_024, 64)] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            var options = ExtractionSettings()
            options.writers = 1
            options.queueCapacity = capacity
            options.queuePathBytes = pathBytes
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let (report, source) = try await extract(entries, into: destination, options: options)
            #expect(report.files == entries.count && source.releaseCount == entries.count)
            for (path, bytes) in entries {
                #expect(try readItem(at: directory.path("out/\(path)")).contents == bytes)
            }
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
