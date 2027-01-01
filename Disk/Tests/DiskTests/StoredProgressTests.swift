import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// `ExtractionProgress`' finished and stored bytes and codecs, on every path a file is finished by, against what's on
/// disk: a compressed file's `decmpfs` attribute and resource fork, a plain file's size.
@Suite(.diskLifetimes) struct StoredProgressTests {
    /// How the files come: in one write, the small ones gathered first or none; or in several, past what's gathered.
    enum Path: CaseIterable, CustomTestStringConvertible {
        case gathered, whole, streamed

        var testDescription: String { "\(self)" }

        var settings: ExtractionSettings {
            var settings = ExtractionSettings()
            settings.stagingCapacity = self == .gathered ? 64 << 10 : 1
            return settings
        }

        var writesPerFile: Int { self == .streamed ? 3 : 1 }
    }

    /// Files for every form: empty, one byte (an attribute larger than itself), one that fits an attribute, forks of a chunk, of a few,
    /// and of more than are written at once, and files that don't pay at each size (plain, or rewritten plain).
    static let files: [(path: String, bytes: [UInt8])] = [
        ("empty", []),
        ("tiny", Array("x".utf8)),
        ("inline", [UInt8](repeating: 0x61, count: 2_000) + Array("end".utf8)),
        ("fork", DecmpfsTests.zlibData(60_000, seed: 1)),
        ("random", testBytes(30_000, seed: 2, compressible: false)),
        ("chunks", DecmpfsTests.zlibData(140_007, seed: 3)),
        ("random-chunks", testBytes(90_000, seed: 4, compressible: false)),
        ("many-chunks", SampleTree.runs(1_100_013)),
        ("random-many-chunks", testBytes(1_060_000, seed: 6, compressible: false)),
    ]

    /// A file's bytes as stored: its `decmpfs` attribute and resource fork if it's compressed, else its size, and its own resource fork's.
    static func storedSize(_ url: URL) -> Int {
        if decmpfsType(url) != nil { return decmpfsStoredBytes(url).count }
        return stat(url).map { Int($0.st_size) + (extendedAttribute("com.apple.ResourceFork", of: url)?.count ?? 0) } ?? -1
    }

    /// Checks `progress` against the files at `names` in `directory`: their sizes (their sources' resource forks with them), what they're stored in, and by which codecs.
    static func expectStored(
        _ progress: ExtractionProgress, _ directory: URL, _ names: [(path: String, size: Int)], _ comment: Comment = "",
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var stored = 0
        var codecs = Set<DiskCodec>()
        for (path, _) in names {
            let url = directory.appending(path: path)
            stored += storedSize(url)
            if let type = decmpfsType(url), let codec = DiskCodec(decmpfsType: type) { codecs.insert(codec) }
        }
        let finished = names.reduce(0) { $0 + $1.size }
        #expect(progress.finishedBytes == finished, comment, sourceLocation: sourceLocation)
        #expect(progress.storedBytes == stored, comment, sourceLocation: sourceLocation)
        #expect(progress.codecs == codecs, comment, sourceLocation: sourceLocation)
        let reading = progress.read()
        #expect(reading.finishedBytes == finished && reading.storedBytes == stored && reading.codecs == codecs, comment, sourceLocation: sourceLocation)
    }

    @Test(.needs(.fileCompression), arguments: [StoragePolicy.appleArchive, .appleArchiveLZFSE, .compressing(.lz4), .lzvnForks, .compressing(.zlib)], Path.allCases)
    func everyWholeFilePath(_ policy: StoragePolicy, _ path: Path) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = path.settings
        settings.progress = progress
        // (Over a second in a debug build to find that a megabyte of noise doesn't compress: two codecs' alone.)
        let files = Self.files.filter { $0.path != "random-many-chunks" || [.lzfse, .zlib].contains(policy.codec) }
        let (report, _) = try await extract(files, into: destination, options: settings, storage: .compressed(policy), writesPerFile: path.writesPerFile)
        #expect(report.files == files.count)
        let out = directory.path("out")
        Self.expectStored(progress, out, files.map { ($0.path, $0.bytes.count) })
        // Something of both kinds: what compresses well is compressed, and noise isn't.
        #expect(decmpfsType(out.appending(path: "chunks")) != nil && decmpfsType(out.appending(path: "random-chunks")) == nil)
        #expect(progress.codecs == [policy.codec] && progress.storedBytes < progress.finishedBytes)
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
        Self.expectStored(progress, directory.path("out"), Self.files.map { ($0.path, $0.bytes.count) })
    }

    /// A large file in pieces: a fork that pays, and one that doesn't (read back and rewritten plain), with an Apple codec's table and with
    /// zlib's (type 4, its table and resource map counted).
    @Test(arguments: [(DiskCodec.lzfse, true), (.lz4, true), (.zlib, true), (.lzfse, false), (.zlib, false)])
    func largeFilesInPieces(_ codec: DiskCodec, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 1_100_017, pieceSize = 100_000
        let bytes = compressible ? DecmpfsTests.zlibData(size, seed: 11) : testBytes(size, seed: 12, compressible: false)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.writers = 4
        settings.progress = progress
        try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, storage: .compressed(.compressing(codec)), first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        #expect(progress.bytes == size)
        Self.expectStored(progress, directory.path("out"), [("big", size)])
        #expect(progress.codecs == (compressible ? kept([codec], .fileCompression) ?? [] : []))
    }

    /// Files under two policies in one extraction: both codecs.
    @Test(.needs(.fileCompression)) func codecsOfEveryPolicy() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files: [(path: String, bytes: [UInt8], storage: Storage)] = [
            ("bitmap", DecmpfsTests.zlibData(60_000, seed: 21), .compressed(.appleArchive)),
            ("vn", DecmpfsTests.zlibData(70_000, seed: 22), .compressed(.lzvnForks)),
            ("plain", DecmpfsTests.zlibData(80_000, seed: 23), .plain),
            ("big-vn", SampleTree.runs(1_100_000), .compressed(.lzvnForks)),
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
        Self.expectStored(progress, directory.path("out"), files.map { ($0.path, $0.bytes.count) })
    }

    /// A resource fork among a compressed file's attachments (AppleDouble from a ZIP, cpio, or tar carries one): setting it makes the
    /// kernel decompress the file, its data intact, the fork the archive's. What it takes is its size then, though it was written
    /// compressed (in an attribute and in a fork, with attachments planned or given by path). Its codec stays among the codecs used.
    @Test(.needs(.fileCompression), arguments: [false, true])
    func filesTheKernelDecompressesAreStoredPlain(_ byPath: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [testBytes(70_000, seed: 1, compressible: true), [UInt8](repeating: 0x61, count: 20_000)]
        let fork = Array("RESOURCE FORK DATA".utf8)
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.apple.ResourceFork", value: fork.span.bytes)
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
        #expect(report.files == 2)
        for (index, name) in ["forked", "inline"].enumerated() {
            let url = directory.path("out/" + name), item = try readItem(at: url, including: [.contents, .flags])
            #expect(item.contents == files[index] && item.isCompressed == false, "\(name)")
            #expect(extendedAttribute("com.apple.ResourceFork", of: url) == fork, "\(name)")
        }
        let total = files.reduce(0) { $0 + $1.count }
        #expect(progress.finishedBytes == total && progress.storedBytes == total)
        #expect(progress.codecs == [.lzbitmap])
    }

    /// What a client counts itself: every writer's counts add up, however many write, and a reading has them.
    @Test func readingsCarryTheCounts() {
        let progress = ExtractionProgress()
        #expect(progress.read() == ExtractionProgress.Reading())
        #expect(ExtractionProgress.Reading().codecs.isEmpty && ExtractionProgress.Reading().storedBytes == 0)
        for index in 0...64 {
            progress.slot(index).add(entries: 2, bytes: index)
        }
        let reading = progress.read()
        #expect(reading.entries == 130 && reading.bytes == 64 * 65 / 2 && reading.finishedBytes == 0 && reading.storedBytes == 0)
        #expect(progress.entries == 130 && progress.bytes == 64 * 65 / 2)
    }
}
