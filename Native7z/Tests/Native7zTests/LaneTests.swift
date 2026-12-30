import Bytes
import BytesAsync
import BytesCompression
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Native7z
import Synchronization
import Testing

/// Large Deflate and bzip2 folders decoded by several tasks: the bytes and the failures of one decoder.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct LaneTests {
    static let text = SampleBytes.text(9 << 20, seed: 13)
    static let deflated = deflate(text)

    static func deflate(_ bytes: [UInt8]) -> [UInt8] {
        var compressor = try! Compressor(for: .deflate(.raw))
        return try! compressor.compressAll(bytes.span.bytes)
    }

    static func options(cores: Int) -> SevenZipExtractionOptions {
        SevenZipExtractionOptions(resources: SystemResources(coreLevels: [.init(.performance, count: cores)], memory: 32 << 30))
    }

    /// A folder of `data` in files of `fileSize`, compressed as `packed`.
    static func folder(_ data: [UInt8], _ packed: [UInt8], method: [UInt8] = [0x04, 0x01, 0x08], fileSize: Int, filter: (method: [UInt8], properties: [UInt8])? = nil) -> Crafted.Folder {
        let starts = Array(stride(from: 0, to: data.count, by: fileSize))
        let files = starts.map { Array(data[$0..<min(data.count, $0 + fileSize)]) }
        return Crafted.Folder(
            method: method, packed: packed, size: UInt64(data.count), substreams: files.map { UInt64($0.count) }, crcs: files.map { CRC32.checksum($0.span.bytes) }, filter: filter
        )
    }

    /// The archive of one folder checked and extracted on one core and on eight: the same failures, the same tree.
    ///
    /// - Returns: The entries that failed.
    @discardableResult
    static func compare(_ folder: Crafted.Folder, isDamaged: Bool = false, _ label: String) async throws -> [String] {
        let directory = try TemporaryDirectory(prefix: "Native7zLanes")
        defer { directory.remove() }
        let archive = try Crafted.open(Crafted.archive([folder], folder.substreamSizes.indices.map { .file("\($0)") }), named: "large.7z", in: directory)
        var failed: [[SevenZipError]] = [], trees: [[String: TreeItem]] = [], paths: [[String]] = []
        for cores in [1, 8] {
            var options = options(cores: cores)
            options.disk.stopsOnFirstFailure = false
            let splits = Atomic(0), givenUp = Atomic(0)
            options.onLanes = { event in
                switch event {
                case .split: splits.add(1, ordering: .relaxed)
                case .gaveUp: givenUp.add(1, ordering: .relaxed)
                }
            }
            let verified = try await archive.verify(options: options)
            let out = directory.path("out-\(cores)")
            let extracted = try await archive.extract(to: FilePath(out.path), options: options).failures
            failed.append(verified.map(\.error) + extracted.map(\.error))
            paths.append(verified.map(\.entry.path))
            try trees.append(readTree(out, including: [.contents]))
            // By the check, and by the extraction.
            #expect(splits.load(ordering: .relaxed) == (cores == 1 ? 0 : 2), "\(label), \(cores) cores")
            #expect(givenUp.load(ordering: .relaxed) == (cores == 1 || !isDamaged ? 0 : 2), "\(label), \(cores) cores")
        }
        #expect(failed[0] == failed[1] && paths[0] == paths[1], "\(label)")
        #expect(trees[0] == trees[1], "\(label)")
        return paths[1]
    }

    /// One file, and many whose ends are nowhere in particular.
    @Test(arguments: [9 << 20, 300_007]) func deflate(fileSize: Int) async throws {
        #expect(try await Self.compare(Self.folder(Self.text, Self.deflated, fileSize: fileSize), "\(fileSize)").isEmpty)
    }

    @Test func bzip2() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zLanes")
        defer { directory.remove() }
        try Data(Self.text).write(to: directory.path("text"))
        try ExternalTool.run(ExternalTool.systemTool("bzip2")!, ["-k", "text"], in: directory.url)
        let packed = try [UInt8](Data(contentsOf: directory.path("text.bz2")))
        #expect(try await Self.compare(Self.folder(Self.text, packed, method: [0x04, 0x02, 0x02], fileSize: 300_007), "bzip2").isEmpty)
    }

    /// Delta behind it, which one task undoes over the blocks as they come.
    @Test func filtered() async throws {
        let data = FreshStartTests.converted(Self.text[...], .delta(distance: 4), at: 0, startOffset: 0)
        #expect(try await Self.compare(Self.folder(data, Self.deflated, fileSize: 300_007, filter: ([3], [3])), "Delta").isEmpty)
    }

    /// Damaged, the files that fail are those that one decoder can't read, none of the intact ones near them. (Where and how else: ``LaneBulkTests``.)
    @Test func damage() async throws {
        #expect(try await !Self.compareDamaged(at: 0.9, stops: true).isEmpty)
    }

    static func compareDamaged(at part: Double, stops: Bool) async throws -> [String] {
        var damaged = deflated
        let position = Int(part * Double(damaged.count)) + 2
        for index in position..<(position + 24) {
            damaged[index] ^= 0xA5
        }
        return try await compare(folder(text, damaged, fileSize: 100_003), isDamaged: stops, "damaged at \(part)")
    }

    /// A compressor that puts out more than it's said to, behind a filter that has room for it: one decoder refuses that, so all do.
    @Test func moreThanSaidBehindAFilter() async throws {
        let data = FreshStartTests.converted(Self.text[..<((6 << 20) + 12_345)], .delta(distance: 4), at: 0, startOffset: 0)
        let failed = try await Self.compare(Self.folder(data, Self.deflated, fileSize: 300_007, filter: ([3], [3])), isDamaged: true, "more behind Delta")
        #expect(!failed.isEmpty)
    }

    /// Of a few files at a large folder's start only those are decoded: nothing to split.
    @Test func selection() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zLanes")
        defer { directory.remove() }
        let folder = Self.folder(Self.text, Self.deflated, fileSize: 100_003)
        let archive = try Crafted.open(Crafted.archive([folder], folder.substreamSizes.indices.map { .file("\($0)") }), named: "large.7z", in: directory)
        for (selected, isSplit) in [(1, false), (90, true)] {
            var options = Self.options(cores: 8)
            let splits = Atomic(0)
            options.subset = EntrySubset(selected: [selected])
            options.onLanes = { _ in splits.add(1, ordering: .relaxed) }
            let out = directory.path("out-\(selected)")
            _ = try await archive.extract(to: FilePath(out.path), options: options)
            #expect(splits.load(ordering: .relaxed) == (isSplit ? 1 : 0), "\(selected)")
            #expect(try Data(contentsOf: out.appending(path: "\(selected)")) == Data(Self.text[(selected * 100_003)..<((selected + 1) * 100_003)]))
        }
    }

    @Test func cancelled() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zLanes")
        defer { directory.remove() }
        let archive = try Crafted.open(Crafted.archive([Self.folder(Self.text, Self.deflated, fileSize: 9 << 20)], [.file("0")]), named: "large.7z", in: directory)
        var options = Self.options(cores: 8)
        options.onLanes = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let cancelling = options
        await #expect(throws: SevenZipError.cancelled) { try await archive.verify(options: cancelling) }
    }
}

/// ``LaneTests``' damage in other places, and streams that aren't as long as they're said to be.
@Suite(.bulk, .diskLifetimes) struct LaneBulkTests {
    /// (At 0.3 what's left is a stream still, of other bytes: only the CRCs say so.)
    @Test(arguments: [(0.0, true), (0.3, false)]) func damage(at part: Double, stops: Bool) async throws {
        #expect(try await !LaneTests.compareDamaged(at: part, stops: stops).isEmpty)
    }

    @Test func otherLengths() async throws {
        let cut = Array(LaneTests.deflated.prefix(LaneTests.deflated.count * 2 / 3))
        let failed = try await LaneTests.compare(LaneTests.folder(LaneTests.text, cut, fileSize: 100_003), isDamaged: true, "cut")
        #expect(!failed.isEmpty && failed.count < 60)
        // Less, and more, than the header says.
        try await LaneTests.compare(LaneTests.folder(LaneTests.text + [UInt8](repeating: 0, count: 1 << 20), LaneTests.deflated, fileSize: 100_003), isDamaged: true, "short")
        try await LaneTests.compare(LaneTests.folder(Array(LaneTests.text.prefix(6 << 20)), LaneTests.deflated, fileSize: 100_003), "long")
    }
}
