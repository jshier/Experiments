import BytesTestSupport
import Darwin
import Disk
import DiskTestSupport
import Foundation
import ObjectiveC
import Synchronization
import System
import Testing

/// `ExtractionProgress`' finished and stored bytes and codecs, on every path a file is finished by, against what's on
/// disk: a compressed file's `decmpfs` attribute and resource fork, a plain file's size.
@Suite(.diskLifetimes) struct StoredProgressTests {
    /// How the files are written: prepared and made together (small ones; larger ones whole, one batch or several),
    /// each whole on its own, or streamed (several writes past the staging buffer).
    enum Path: CaseIterable, CustomTestStringConvertible {
        case prepared, whole, streamed

        var testDescription: String { "\(self)" }

        var settings: ExtractionSettings {
            var settings = ExtractionSettings()
            // A file is prepared up to the staging capacity: 64 KiB prepares the small ones, 1 byte none.
            settings.stagingCapacity = self == .prepared ? 64 << 10 : 1
            return settings
        }

        var writesPerFile: Int { self == .streamed ? 3 : 1 }
    }

    /// Files for every form: empty, one byte (inline, stored larger than itself), inline, a one-chunk fork, one batch
    /// and several batches, and files that don't pay at each size (plain, or rewritten plain).
    static let files: [(path: String, bytes: [UInt8])] = [
        ("empty", []),
        ("tiny", Array("x".utf8)),
        ("inline", [UInt8](repeating: 0x61, count: 2_000) + Array("end".utf8)),
        ("fork", DecmpfsTests.zlibData(60_000, seed: 1)),
        ("random", testBytes(30_000, seed: 2, compressible: false)),
        ("batch", DecmpfsTests.zlibData(300_007, seed: 3)),
        ("random-batch", testBytes(200_000, seed: 4, compressible: false)),
        ("batches", DecmpfsTests.zlibData(1_500_013, seed: 5)),
        ("random-batches", testBytes(1_200_000, seed: 6, compressible: false)),
    ]

    /// A file's bytes as stored: its `decmpfs` attribute and resource fork if it's compressed, else its size.
    static func storedSize(_ url: URL) -> Int {
        if decmpfsType(url) != nil { return decmpfsStoredBytes(url).count }
        return stat(url).map { Int($0.st_size) } ?? -1
    }

    /// Checks `progress` against the files at `names` in `directory` (and their codecs: `codecs`, or none if no file
    /// ended up compressed).
    static func expectStored(
        _ progress: ExtractionProgress, _ directory: URL, _ names: [(path: String, size: Int)], codecs: Set<DiskCodec>,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var stored = 0
        var anyCompressed = false
        for (path, _) in names {
            let url = directory.appending(path: path)
            stored += storedSize(url)
            anyCompressed = anyCompressed || decmpfsType(url) != nil
        }
        let finished = names.reduce(0) { $0 + $1.size }
        #expect(progress.finishedBytes == finished, sourceLocation: sourceLocation)
        #expect(progress.storedBytes == stored, sourceLocation: sourceLocation)
        #expect(progress.codecs == (anyCompressed ? codecs : []), sourceLocation: sourceLocation)
        let reading = progress.read()
        #expect(reading.finishedBytes == finished && reading.storedBytes == stored && reading.codecs == progress.codecs, sourceLocation: sourceLocation)
    }

    @Test(arguments: [StoragePolicy.appleArchive, .appleArchiveLZFSE, .lzvnForks, .compressing(.zlib)], Path.allCases)
    func everyWholeFilePath(_ policy: StoragePolicy, _ path: Path) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = path.settings
        settings.progress = progress
        let (report, _) = try await extract(Self.files, into: destination, options: settings, storage: .compressed(policy), writesPerFile: path.writesPerFile)
        #expect(report.files == Self.files.count)
        // Both forms where they can be made: a fork always; inline except LZVN's (none) and streamed files'.
        #expect(report.forkFiles > 0)
        #expect(report.inlineFiles > 0 || policy.codec == .lzvn || path == .streamed)
        #expect(report.plainFiles > 0)
        Self.expectStored(progress, directory.path("out"), Self.files.map { ($0.path, $0.bytes.count) }, codecs: [policy.codec])
    }

    @Test func plainExtraction() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.progress = progress
        try await extract(Self.files, into: destination, options: settings)
        let total = Self.files.reduce(0) { $0 + $1.bytes.count }
        #expect(progress.finishedBytes == total && progress.storedBytes == total && progress.codecs.isEmpty)
        Self.expectStored(progress, directory.path("out"), Self.files.map { ($0.path, $0.bytes.count) }, codecs: [])
    }

    /// A large file in pieces: a fork that pays, and one that doesn't (read back and rewritten plain), with LZBITMAP
    /// and zlib (type 4, its table and resource map counted).
    @Test(arguments: [(DiskCodec.lzbitmap, true), (.zlib, true), (.lzbitmap, false), (.zlib, false)])
    func largeFilesInPieces(_ codec: DiskCodec, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 3_000_017, pieceSize = 100_000
        let bytes = compressible ? DecmpfsTests.zlibData(size, seed: 11) : testBytes(size, seed: 12, compressible: false)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.writers = 4
        settings.progress = progress
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, storage: .compressed(.compressing(codec)), first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        #expect(report.forkFiles == (compressible ? 1 : 0))
        #expect(progress.bytes == size)
        Self.expectStored(progress, directory.path("out"), [("big", size)], codecs: [codec])
    }

    /// Files under two policies in one extraction: both codecs.
    @Test func codecsOfEveryPolicy() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files: [(path: String, bytes: [UInt8], storage: Storage)] = [
            ("bitmap", DecmpfsTests.zlibData(60_000, seed: 21), .compressed(.appleArchive)),
            ("vn", DecmpfsTests.zlibData(70_000, seed: 22), .compressed(.lzvnForks)),
            ("plain", DecmpfsTests.zlibData(80_000, seed: 23), .plain),
            ("big-vn", DecmpfsTests.zlibData(2_000_000, seed: 24), .compressed(.lzvnForks)),
        ]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.progress = progress
        let source = ArraySource(files.map(\.bytes))
        try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, file) in files.enumerated() {
                _ = try await planFile(&planner, file.path, index: index, size: file.bytes.count, storage: file.storage)
            }
        }
        #expect(progress.codecs == [.lzbitmap, .lzvn])
        Self.expectStored(progress, directory.path("out"), files.map { ($0.path, $0.bytes.count) }, codecs: [.lzbitmap, .lzvn])
    }

    /// A compressed file the deferred pass gives a resource fork is decompressed by the kernel: stored at its size
    /// afterwards (inline and in a fork, attachments planned or given by path). Its codec stays among the codecs used.
    @Test(arguments: [false, true])
    func filesTheKernelDecompressesAreStoredPlain(_ byPath: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [testBytes(200_000, seed: 1, compressible: true), [UInt8](repeating: 0x61, count: 20_000)]
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.apple.ResourceFork", value: Array("RESOURCE FORK DATA".utf8).span.bytes)
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.progress = progress
        let report = try await Extraction.run(into: destination, source: ArraySource(files), settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, name) in ["forked", "inline"].enumerated() {
                let token = try await planFile(&planner, name, index: index, size: files[index].count, storage: .compressed(.appleArchive), attachments: !byPath)
                if byPath {
                    try withPath(name) { path throws(DiskError) in
                        try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
                    }
                } else {
                    try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
                }
            }
        }
        #expect(report.plainFiles == 2)
        let total = files.reduce(0) { $0 + $1.count }
        #expect(progress.finishedBytes == total && progress.storedBytes == total)
        #expect(progress.codecs == [.lzbitmap])
    }

    /// The counts by hand, and a reading's defaults.
    @Test func readingsCarryTheCounts() {
        let progress = ExtractionProgress()
        #expect(progress.read() == ExtractionProgress.Reading())
        #expect(ExtractionProgress.Reading().codecs.isEmpty && ExtractionProgress.Reading().storedBytes == 0)
        progress.slot(3).add(entries: 2, bytes: 10)
        let reading = progress.read()
        #expect(reading.entries == 2 && reading.bytes == 10 && reading.finishedBytes == 0 && reading.storedBytes == 0)
    }

    /// A slot's fields fill 256 bytes after the object's 16-byte header: its five counters (40 bytes) and padding, so
    /// whatever 16-byte boundary the object starts on, no 128-byte line its counters touch holds another slot's
    /// counters or header (with 128 bytes, two slots' counters were 104 bytes apart).
    @Test func slotsKeepTheirLinesToThemselves() {
        #expect(MemoryLayout<Atomic<Int>>.size == 8 && MemoryLayout<InlineArray<27, Int>>.size == 27 * 8)
        let objectSize = class_getInstanceSize(ExtractionProgress.Slot.self)
        #expect(objectSize == 16 + 256)
        // Every 16-byte alignment, the counters at 16..<56 in each object, objects back to back.
        let counters = 16..<56
        for start in stride(from: 0, to: 128, by: 16) {
            let lines = Set(counters.map { (start + $0) / 128 })
            let neighbours = (counters.map { start + objectSize + $0 } + (0..<16).map { start + objectSize + $0 }
                + counters.map { start - objectSize + $0 }).map { $0 >= 0 ? $0 / 128 : ($0 - 127) / 128 }
            #expect(lines.isDisjoint(with: neighbours), "at \(start)")
        }
    }
}
