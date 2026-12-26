import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Native7z
import Synchronization
import Testing

/// Extracting a subset of the entries (``SevenZipExtractionOptions/subset``): the full extraction's tree restricted to
/// them and the folders above them; unselected entries not checked, folders without a selected entry not decoded, a
/// solid folder decoded only up to its last selected entry.
@Suite(.diskLifetimes)
struct SubsetTests {
    /// Every entry's path, for the comparison.
    static func paths(_ archive: SevenZipArchive, _ indices: [Int]) -> Set<String> {
        Set(indices.map { archive.entries[$0].path })
    }

    /// The subsets tried on each archive: the last file (the very end of a solid folder), the first, every third entry,
    /// and a directory alone (where the archive has one).
    static func subsets(_ archive: SevenZipArchive) -> [[Int]] {
        let entries = Array(archive.entries)
        let files = entries.filter { $0.kind == .file }.map(\.index)
        var subsets: [[Int]] = []
        if let last = files.last { subsets.append([last]) }
        if let first = files.first { subsets.append([first]) }
        subsets.append(entries.indices.filter { $0 % 3 == 1 })
        if let directory = entries.last(where: { $0.kind == .directory }) { subsets.append([directory.index]) }
        return subsets
    }

    @Test(
        .fixtures, .ownThreads(timeLimit: .minutes(5)),
        arguments: [("lzma2", 1 << 30), ("lzma2-nonsolid", 1 << 30), ("solid-blocks", 0), ("lzma2-blocks", 0), ("copy", 1 << 30), ("times", 1 << 30)]
    )
    func subsetIsTheFullTreeRestricted(name: String, minimumSegment: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Fixtures.archive(name)
        var options = SevenZipExtractionOptions()
        // 0: a segment per LZMA2 block (the runs after the last selected entry dropped).
        options.minimumSegment = minimumSegment
        // A pool of two chunks: an unselected file's chunks not given back stall its folder.
        options.chunkSize = 64 << 10
        options.decodingMemory = 128 << 10
        let (summary, fullRoot) = try await Fixtures.extract(archive, into: directory, name: "full", options: options)
        #expect(summary.failures.isEmpty)
        let parts: TreeParts = [.contents, .modification]
        let full = try readTree(fullRoot, including: parts)
        for (number, subset) in Self.subsets(archive).enumerated() {
            options.subset = EntrySubset(selected: subset)
            let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "subset-\(number)", options: options)
            #expect(summary.failures.isEmpty, "\(name) \(subset): \(summary.failures)")
            let differences = try subsetDifferences(readTree(root, including: parts), full: full, selected: Self.paths(archive, subset))
            #expect(differences.isEmpty, "\(name) \(subset): \(differences.prefix(10).joined(separator: "\n"))")
        }
    }

    /// An empty subset extracts nothing and fails nothing.
    @Test(.fixtures)
    func emptySubsetExtractsNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.subset = EntrySubset(selected: [Int]())
        let (summary, root) = try await Fixtures.extract(Fixtures.archive("lzma2"), into: directory, options: options)
        #expect(summary.failures.isEmpty)
        #expect(try readTree(root).isEmpty)
    }

    /// Folders that can't be decoded (encrypted without a password, an unknown method) fail only their own entries,
    /// and none when they aren't selected: they aren't checked.
    @Test
    func unselectedFoldersAreNotChecked() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let folders = [
            Crafted.Folder(packed: Array("plain".utf8)),
            // AES without a password, then a method no one knows.
            Crafted.Folder(method: [0x06, 0xF1, 0x07, 0x01], packed: [UInt8](repeating: 0x5A, count: 16), crcs: .some(nil)),
            Crafted.Folder(method: [0x7F], packed: [UInt8](repeating: 0x5A, count: 16), crcs: .some(nil)),
        ]
        let archive = try Crafted.open(Crafted.archive(folders, [.file("d/a"), .file("d/secret"), .file("unknown")]), named: "mixed.7z", in: directory)
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let (whole, fullRoot) = try await Fixtures.extract(archive, into: directory, name: "full", options: options)
        #expect(whole.failures.map(\.entry.index) == [1, 2])
        options.disk.stopsOnFirstFailure = true
        options.subset = EntrySubset(selected: [0])
        let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "subset", options: options)
        #expect(summary.failures.isEmpty)
        let differences = try subsetDifferences(readTree(root), full: readTree(fullRoot), selected: ["d/a"])
        #expect(differences.isEmpty, "\(differences)")
    }

    /// A solid folder decoded whole is decoded only up to its last selected entry: a block past it that can't be
    /// decoded, in the same 4 MiB chunk, fails every entry of the full extraction, and nothing when only the first is
    /// selected (1 MiB between them: past what the decoder reads ahead).
    @Test
    func solidFolderStopsAtTheLastSelectedEntry() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let first = [UInt8](repeating: 0x61, count: 8192), middle = [UInt8](repeating: 0x63, count: 1 << 20)
        let last = [UInt8](repeating: 0x62, count: 200)
        // The first two files in uncompressed chunks; the last an LZMA chunk (a new dictionary and properties, a valid
        // range coder start) whose 6 packed bytes can't make its 200: decoding it fails, reading its header doesn't.
        var packed = Array(Crafted.lzma2([first] + Array(repeating: [UInt8](repeating: 0x63, count: 1 << 16), count: 16)).dropLast())
        packed += [0xE0, 0x00, UInt8(last.count - 1), 0x00, 0x05, 0x5D, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0x00]
        let sizes = [first.count, middle.count, last.count].map { UInt64($0) }
        let folder = Crafted.Folder(
            method: [0x21], properties: [24], packed: packed, size: sizes.reduce(0, +), substreams: sizes,
            crcs: [first, middle, last].map { CRC32.checksum($0.span.bytes) }
        )
        let archive = try Crafted.open(Crafted.archive([folder], [.file("a"), .file("c"), .file("b")]), named: "broken-tail.7z", in: directory)
        var options = SevenZipExtractionOptions()
        options.minimumSegment = 1 << 24
        options.disk.stopsOnFirstFailure = false
        let (whole, _) = try await Fixtures.extract(archive, into: directory, name: "full", options: options)
        #expect(whole.failures.map(\.entry.index) == [0, 1, 2])
        options.disk.stopsOnFirstFailure = true
        options.subset = EntrySubset(selected: [0])
        let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "subset", options: options)
        #expect(summary.failures.isEmpty)
        #expect(try readTree(root).mapValues(\.contents) == ["a": first])
    }

    /// A folder split at its LZMA2 blocks (a segment each) isn't decoded past the segment holding its last selected
    /// entry: the decoder memory granted is the first small block's, never a later large one's.
    @Test
    func splitFolderDropsLaterSegments() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let first = [UInt8](repeating: 0x61, count: 4096), later = [UInt8](repeating: 0x63, count: 1 << 16)
        let pieces = [first] + Array(repeating: later, count: 4)
        let folder = Crafted.Folder(
            method: [0x21], properties: [24], packed: Crafted.lzma2(pieces), size: UInt64(first.count + 4 * later.count),
            substreams: [UInt64(first.count), UInt64(4 * later.count)], crcs: [first, Array(pieces.dropFirst().joined())].map { CRC32.checksum($0.span.bytes) }
        )
        let archive = try Crafted.open(Crafted.archive([folder], [.file("a"), .file("b")]), named: "blocks.7z", in: directory)
        var options = SevenZipExtractionOptions()
        options.minimumSegment = 0
        options.maxDecoders = 1
        let held = Mutex(0)
        options.decoderMemoryHeld = { largest in held.withLock { $0 = largest } }
        let (whole, _) = try await Fixtures.extract(archive, into: directory, name: "full", options: options)
        #expect(whole.failures.isEmpty)
        let full = held.withLock { $0 }
        options.subset = EntrySubset(selected: [0])
        let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "subset", options: options)
        #expect(summary.failures.isEmpty)
        #expect(try readTree(root).mapValues(\.contents) == ["a": first])
        #expect(held.withLock { $0 } < full, "\(held.withLock { $0 }) of \(full)")
    }
}
