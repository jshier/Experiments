import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Sparse files (``Planner/beginSparseFile(_:map:nothing:metadata:attachments:hardLinked:tag:)``): holes before, between, and
/// after the pieces, or nothing but a hole.
@Suite(.diskLifetimes) struct SparseFileTests {
    /// Where a file's bytes are (ascending), and its size.
    struct Layout: Sendable, CustomTestStringConvertible {
        var name: String
        var regions: [Range<Int>]
        var size: Int
        var testDescription: String { name }

        var dataByteCount: Int { regions.reduce(0) { $0 + $1.count } }

        /// The space its regions take in blocks of 4 KiB.
        var blockByteCount: Int {
            var end = 0, total = 0
            for region in regions {
                let start = max(end, region.lowerBound & ~4_095)
                end = (region.upperBound + 4_095) & ~4_095
                total += end - start
            }
            return total
        }
    }

    static let layouts = [
        Layout(name: "leading", regions: [65_536..<69_632], size: 69_632),
        Layout(name: "trailing", regions: [0..<4_096], size: 5_000_001),
        Layout(name: "only a hole", regions: [], size: 3_000_000),
        Layout(name: "one byte's hole", regions: [], size: 1),
        Layout(name: "empty", regions: [], size: 0),
        Layout(name: "whole", regions: [0..<100_000], size: 100_000),
        Layout(name: "adjacent", regions: [0..<8_192, 8_192..<8_704, 200_704..<200_705], size: 300_000),
        Layout(name: "unaligned", regions: [512..<1_024, 70_144..<71_680, 200_192..<200_193], size: 262_145),
        Layout(name: "many", regions: (0..<300).map { ($0 * 65_536 + 16_384)..<($0 * 65_536 + 20_480) }, size: 300 * 65_536),
        // Small holes: within a chunk's pieces, where its end cuts one (the pieces' sizes are the test's), and before the hole that
        // ends the file.
        Layout(name: "small", regions: (0..<200).map { ($0 * 20_480 + 8_192)..<($0 * 20_480 + 12_288) }, size: 200 * 20_480),
        Layout(name: "alternate", regions: (0..<200).map { ($0 * 8_192 + 4_096)..<($0 * 8_192 + 8_192) }, size: 200 * 8_192),
        Layout(name: "inside blocks", regions: (0..<200).map { ($0 * 20_480 + 8_200)..<($0 * 20_480 + 8_300) }, size: 200 * 20_480),
        Layout(name: "end inside a block", regions: [8_192..<8_704], size: 65_536),
        // Long enough that holes are punched while later pieces are written; holes on both sides of the largest filled with zeros.
        Layout(name: "long", regions: (0..<700).map { ($0 * 126_976 + 4_096)..<($0 * 126_976 + 8_192) }, size: 700 * 126_976),
        Layout(name: "mixed", regions: (0..<300).map { ($0 * 131_072 + $0 / 3 * 65_536)..<($0 * 131_072 + $0 / 3 * 65_536 + 4_096 * ($0 % 3 + 1)) }, size: 300 * 131_072 + 100 * 65_536),
        // Holes on both sides of 16 MiB, from where APFS fills only their edges.
        Layout(name: "large", regions: [0..<4_096, 20_971_520..<20_975_616, 22_020_096..<22_024_192, 38_801_407..<38_801_408], size: 60_000_000),
    ]

    /// `layout`'s map, an empty piece at its end as archives write one.
    static func map(_ layout: Layout) -> SparseMap {
        var map = SparseMap()
        for region in layout.regions + [layout.size..<layout.size] {
            map.append(region.lowerBound)
            map.append(region.count)
        }
        let ended = map.end(at: layout.size)
        #expect(ended)
        return map
    }

    /// Plans `layout` at `path`, its stored bytes `source`'s pieces (``pieces(_:_:)``).
    static func plan(
        _ layout: Layout, _ path: String, _ planner: inout Planner<ArraySource>, _ source: ArraySource, metadata: EntryMetadata = .init(),
        attachments: Bool = false, hardLinked: Bool = false, tag: Int = 0
    ) async throws(DiskError) -> LargeFileToken {
        let map = map(layout)
        let file = try await withPathAsync(path) { path async throws(DiskError) in
            try await planner.beginSparseFile(path, map: map, nothing: -1, metadata: metadata, attachments: attachments, hardLinked: hardLinked, tag: tag)
        }
        var offset = 0
        for (index, piece) in source.pieceStorage.enumerated() {
            try await planner.piece(-1 - index, of: file, at: offset, count: piece.count)
            offset += piece.count
        }
        return file
    }

    /// The bytes stored: no zeros, so a byte where a hole should be shows. Cut every `size` bytes, wherever that falls.
    static func pieces(_ layout: Layout, _ size: Int = 5_000) -> [[UInt8]] {
        let stored = layout.regions.enumerated().flatMap { index, region in region.map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ index) % 255 + 1) } }
        return stride(from: 0, to: stored.count, by: size).map { Array(stored[$0..<min(stored.count, $0 + size)]) }
    }

    static func contents(_ layout: Layout) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: layout.size)
        for (index, region) in layout.regions.enumerated() {
            bytes.replaceSubrange(region, with: region.map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ index) % 255 + 1) })
        }
        return bytes
    }

    /// Whether the tests' disk is APFS, the one volume whose holes need punching.
    static let isAPFS = VolumeTraits(at: FileManager.default.temporaryDirectory.path(percentEncoded: false)).fileSystemName == "apfs"

    @Test(arguments: layouts, [512, 100_000]) func holesReadAsZerosAndTakeNoSpace(_ layout: Layout, _ pieceSize: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = ArraySource([], pieces: Self.pieces(layout, pieceSize))
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress(expectedEntries: 1, expectedBytes: layout.dataByteCount)
        var settings = ExtractionSettings()
        settings.writers = 4
        settings.progress = progress
        let metadata = EntryMetadata(mode: 0o640, times: EntryTimes(modification: Timestamp(seconds: 1_000_000_000)))
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await Self.plan(layout, "sparse", &planner, source, metadata: metadata)
        }
        #expect(report.files == 1 && report.failures.isEmpty)
        // Each piece, and what stands for none.
        #expect(source.releaseCount == source.pieceStorage.count + 1)
        // The bytes written, not the holes.
        #expect(report.fileBytes == layout.dataByteCount)
        #expect(progress.bytes == layout.dataByteCount && progress.entries == 1)
        let url = directory.path("out/sparse")
        let item = try readItem(at: url, including: [.contents, .modification])
        #expect(item.contents == Self.contents(layout))
        #expect(item.mode == 0o640 && item.modification?.seconds == 1_000_000_000)
        guard TestDisk.current.has(.sparseFiles) else { return }
        // To the block, on APFS: measured so in every layout here. Filled, any one of the small holes takes its own. (ext4 counts the
        // blocks of its list of extents, 340 in each, where there are more than four.)
        let list = Self.isAPFS || layout.regions.count <= 4 ? 0 : (layout.regions.count + 339) / 340 * 4_096
        let taken = try #require(flushedByteCount(ofFileAt: url.path(percentEncoded: false)))
        #expect(taken == layout.blockByteCount || taken == layout.blockByteCount + list, "\(taken), for \(layout.blockByteCount)")
    }

    /// Volumes without holes, where zeros are written for them, and one attached for the test whose holes are punched.
    @Test(.needs(.diskImages), arguments: [TestVolume.FileSystem.exFAT, .hfsPlus, .apfs]) func otherVolumes(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let destination = try Destination(FilePath(volume.url.appending(path: "out").path(percentEncoded: false)))
        defer { destination.close() }
        for layout in Self.layouts where layout.size < 5_100_000 {
            let source = ArraySource([], pieces: Self.pieces(layout))
            let name = layout.name.filter(\.isLetter)
            let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await Self.plan(layout, name, &planner, source)
            }
            #expect(report.files == 1 && report.failures.isEmpty)
            let contents = try readItem(at: volume.url.appending(path: "out/\(name)")).contents
            #expect(contents == Self.contents(layout), "\(fileSystem): \(layout.name)")
        }
    }

    /// Numbers that aren't a map.
    @Test func refusesNumbersThatArentAMap() {
        for (numbers, size) in [([0], 10), ([0, 5, 4, 5], 10), ([5, 5, 0, 5], 10), ([0, 11], 10), ([11, 0], 10), ([-1, 1], 10), ([0, -1], 10), ([1, .max], .max), ([], -1)] {
            var map = SparseMap()
            numbers.forEach { map.append($0) }
            let ended = map.end(at: size)
            #expect(!ended, "\(numbers)")
        }
        // Empty pieces go, and pieces that meet are one.
        var map = SparseMap()
        [0, 0, 1, 2, 3, 4, 7, 0, 9, 1, 10, 0].forEach { map.append($0) }
        let ended = map.end(at: 10)
        #expect(ended && map.numbers == [1, 6, 9, 1] && map.storedByteCount == 7 && map.size == 10)
    }

    /// Stored bytes out of place, or a plan that ends before they do: the file fails, and what was made of it is removed.
    @Test(arguments: [false, true]) func refusesPlansThatDontFit(_ stops: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let layout = Layout(name: "", regions: [4_096..<8_192, 20_000..<24_096], size: 30_000)
        for (name, offsets) in [("gap", [0, 5_000]), ("again", [0, 0]), ("unfinished", [0])] {
            let source = ArraySource([[7]], pieces: Self.pieces(layout, 4_096))
            let destination = try Destination(directory.filePath(name))
            defer { destination.close() }
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = stops
            let run = { () async throws(ExtractionError<DiskError, DecodingFailure>) -> ExtractionReport<DecodingFailure> in
                try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    let file = try await withPathAsync("sparse") { path async throws(DiskError) in
                        try await planner.beginSparseFile(path, map: Self.map(layout), nothing: -1, tag: 5)
                    }
                    for (index, offset) in offsets.enumerated() {
                        try await planner.piece(-1 - index, of: file, at: offset, count: 4_096)
                    }
                }
            }
            if stops {
                await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self, "\(name)") { _ = try await run() }
            } else {
                let report = try await run()
                #expect(report.failures.map(\.tag) == [5] && report.files == 0, "\(name)")
            }
            #expect(!FileManager.default.fileExists(atPath: directory.path("\(name)/sparse").path), "\(name)")
        }
    }

    #if DEBUG
    /// A size the volume refuses fails the file; a hole it won't punch only takes space.
    @Test func systemFailures() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let layout = Self.layouts[7]
        for (kind, fails) in [(SyscallKind.ftruncate, true), (.punchHole, false), (.pwrite, true)] {
            // (Pieces with their holes go in one call, and one at a time once that fails.)
            let faults = SyscallFaults(failing: kind == .pwrite ? [.pwrite: EINVAL, .pwritev: EINVAL] : [kind: kind == .ftruncate ? EFBIG : EINVAL])
            let source = ArraySource([], pieces: Self.pieces(layout))
            let destination = try Destination(directory.filePath("\(kind)"))
            defer { destination.close() }
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = false
            let report = try await faults.run {
                try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    _ = try await Self.plan(layout, "sparse", &planner, source, tag: 3)
                }
            }
            #expect(report.failures.map(\.tag) == (fails ? [3] : []), "\(kind)")
            #expect(faults.injected > 0 || (kind == .punchHole && !Self.isAPFS), "\(kind)")
            #expect(FileManager.default.fileExists(atPath: directory.path("\(kind)/sparse").path) != fails, "\(kind)")
            if !fails { #expect(try readItem(at: directory.path("\(kind)/sparse")).contents == Self.contents(layout)) }
            #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty, "\(kind)")
        }
    }

    /// A call that writes pieces with their holes as zeros and fails, the first or a later one (a full disk): the pieces go in alone,
    /// the holes are kept, and the zeros take nothing.
    @Test(.enabled(if: isAPFS, "holes are filled on APFS alone"), arguments: layouts, [0, 1, 3]) func filledWritesThatFail(_ layout: Layout, _ passes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let faults = SyscallFaults(failing: [.pwritev: ENOSPC], after: [.pwritev: passes])
        let source = ArraySource([], pieces: Self.pieces(layout, 100_000))
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await faults.run {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await Self.plan(layout, "sparse", &planner, source)
            }
        }
        #expect(report.files == 1 && report.failures.isEmpty && report.fileBytes == layout.dataByteCount)
        // Only the first that fails is tried.
        #expect(faults.injected <= 1 && (passes > 0 || layout.regions.isEmpty || faults.injected == 1))
        let url = directory.path("out/sparse")
        #expect(try readItem(at: url).contents == Self.contents(layout))
        #expect(flushedByteCount(ofFileAt: url.path(percentEncoded: false)) == layout.blockByteCount)
    }

    /// A call a hole, and one for each stretch of pieces with their small holes (4 MiB): a call a piece where holes aren't filled.
    @Test func callsPerPiece() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var calls: [Int] = []
        for count in [128, 256] {
            let layout = Layout(name: "", regions: (0..<count).map { ($0 * 65_536 + 16_384)..<($0 * 65_536 + 20_480) }, size: count * 65_536)
            // One chunk.
            let source = ArraySource([], pieces: Self.pieces(layout, 4 << 20))
            let destination = try Destination(directory.filePath("\(count)"))
            defer { destination.close() }
            // Counts the calls, and cancels at none.
            let faults = SyscallFaults(cancelAtCall: .max)
            try await faults.run {
                _ = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    _ = try await Self.plan(layout, "sparse", &planner, source)
                }
            }
            calls.append(faults.callCount)
        }
        #expect(calls[1] - calls[0] == (Self.isAPFS ? 128 + 2 : 128), "\(calls)")
    }

    #endif

    /// Files whose data fits where their holes as zeros wouldn't, beside plain ones: each finds its room.
    @Test(.needs(.diskImages)) func fitWhereTheirZerosDont() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(.apfs, in: directory.url)
        defer { volume.remove() }
        let layout = Layout(name: "", regions: (0..<250).map { ($0 * 126_976)..<($0 * 126_976 + 8_192) }, size: 250 * 126_976)
        let destination = try Destination(FilePath(volume.url.appending(path: "out").path(percentEncoded: false)))
        defer { destination.close() }
        // 42 MB in 64: 34 plain files of 1 MiB, and four sparse ones of 2 MB and 30 of holes among them.
        let plain = [UInt8](repeating: 7, count: 1 << 20), pieces = Self.pieces(layout, 1 << 20)
        let source = ArraySource(Array(repeating: plain, count: 34), pieces: Array(repeating: pieces, count: 4).flatMap(\.self))
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for index in 0..<34 {
                if index % 9 == 0 {
                    let number = index / 9
                    let file = try await withPathAsync("sparse\(number)") { path async throws(DiskError) in
                        try await planner.beginSparseFile(path, map: Self.map(layout), nothing: -1)
                    }
                    var offset = 0
                    for piece in 0..<pieces.count {
                        try await planner.piece(-1 - number * pieces.count - piece, of: file, at: offset, count: pieces[piece].count)
                        offset += pieces[piece].count
                    }
                }
                _ = try await planFile(&planner, "plain\(index)", index: index, size: plain.count)
            }
        }
        #expect(report.files == 38 && report.failures.isEmpty)
        for number in 0..<4 { #expect(try readItem(at: volume.url.appending(path: "out/sparse\(number)")).contents == Self.contents(layout)) }
    }

    /// With ``ExistingItemPolicy/skip``, what's there stays, whatever kind of file the entry is, small or large; the entry is
    /// counted skipped, done in the progress, and other names of it link what's there.
    @Test func existingFilesAreKept() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let layout = Self.layouts[7], hole = Layout(name: "", regions: [], size: 100_000)
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        for name in ["small", "large", "streamed", "sparse", "hole"] { try Data("mine".utf8).write(to: directory.path("out/\(name)")) }
        let large = testBytes(200_000, seed: 3, compressible: true)
        let source = ArraySource([[7], [8]], pieces: Self.pieces(layout)), pieces = ArraySource([[7], [8]], pieces: [large, large])
        var options = DestinationOptions()
        options.existingItems = .skip
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var settings = ExtractionSettings()
        let sparse = ExtractionProgress()
        settings.progress = sparse
        let first = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "small", index: 0, size: 1)
            _ = try await Self.plan(layout, "sparse", &planner, source)
            _ = try await Self.plan(hole, "hole", &planner, ArraySource([]))
            _ = try await planFile(&planner, "after", index: 1, size: 1)
        }
        #expect(first.skipped == 3 && first.files == 1 && first.failures.isEmpty)
        #expect(sparse.entries == 4 && sparse.bytes == 2 + layout.dataByteCount)
        let progress = ExtractionProgress()
        settings.progress = progress
        let second = try await Extraction.run(into: destination, source: pieces, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("large") { path async throws(DiskError) in
                try await planner.beginLargeFile(
                    path, size: 400_000, metadata: EntryMetadata(mode: 0o600), storage: .compressed(.appleArchive), first: large.span.bytes,
                    minimumPieceSize: 200_000, attachments: true, hardLinked: true
                )
            }
            for index in 0..<2 { try await planner.piece(-1 - index, of: file, at: index * 200_000, count: 200_000) }
            try withPath("linked") { path throws(DiskError) in try planner.hardLink(path, to: file.entry) }
            let streamed = try await withPathAsync("streamed") { path async throws(DiskError) in try await planner.beginStreamedFile(path) }
            for index in 0..<2 { try await planner.piece(-1 - index, of: streamed, at: index * 200_000, count: 200_000, isLast: index == 1) }
        }
        #expect(second.skipped == 2 && second.files == 0 && second.failures.isEmpty)
        #expect(progress.entries == 3 && progress.bytes == 800_000)
        #expect(pieces.releaseCount == 4 + pieces.retainCount)
        for name in ["small", "large", "streamed", "sparse", "hole", "linked"] {
            let item = try readItem(at: directory.path("out/\(name)"))
            #expect(item.contents == Array("mine".utf8) && item.mode != 0o600, "\(name)")
        }
        #expect(try readItem(at: directory.path("out/after")).contents == [8])
    }

    /// Other names, a later entry in its place, and one dropped for an earlier one: as any large file's.
    @Test func linksAndDuplicates() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let layout = Self.layouts[7]
        for policy in [DuplicatePolicy.keepFirst, .keepLast] {
            let source = ArraySource([[7], [8]], pieces: Self.pieces(layout))
            let destination = try Destination(directory.filePath("\(policy)"))
            defer { destination.close() }
            var settings = ExtractionSettings()
            settings.duplicates = policy
            let progress = ExtractionProgress()
            settings.progress = progress
            let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "a", index: 0, size: 1)
                let file = try await Self.plan(layout, "a", &planner, source, hardLinked: true)
                try withPath("b") { path throws(DiskError) in try planner.hardLink(path, to: file.entry) }
            }
            #expect(report.failures.isEmpty && report.duplicatesDropped == 1, "\(policy)")
            #expect(progress.bytes == 1 + layout.dataByteCount, "\(policy)")
            let expected = Self.contents(layout)
            #expect(try readItem(at: directory.path("\(policy)/b")).contents == expected, "\(policy)")
            #expect(try readItem(at: directory.path("\(policy)/a")).contents == (policy == .keepLast ? expected : [7]), "\(policy)")
        }
    }

    /// The largest size APFS gives a file (2^55 - 1 bytes) costs nothing: every count is of the bytes written. A size past
    /// it fails the file.
    @Test(.enabled(if: SparseFileTests.isAPFS, "APFS alone takes a file this large")) func theLargestSize() async throws {
        let largest = (1 << 55) - 1
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let layout = Layout(name: "", regions: [8_192..<8_193], size: largest)
        let source = ArraySource([], pieces: Self.pieces(layout)), none = ArraySource([])
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.progress = progress
        settings.stopsOnFirstFailure = false
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await Self.plan(layout, "a", &planner, source)
            _ = try await Self.plan(Layout(name: "", regions: [], size: largest), "b", &planner, none)
            _ = try await Self.plan(Layout(name: "", regions: [], size: .max), "c", &planner, none, tag: 3)
        }
        #expect(report.files == 2 && report.fileBytes == 1 && progress.bytes == 1)
        #expect(report.failures.map(\.tag) == [3])
        for name in ["a", "b"] {
            #expect(stat(directory.path("out/\(name)"))?.st_size == off_t(largest), "\(name)")
        }
        #expect(stat(directory.path("out/c")) == nil)
    }
}
