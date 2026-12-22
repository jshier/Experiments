import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Selects the entries at `wanted` (destination paths), each path's first entry only, and is complete once each was
/// found (``EntryFilter/isComplete``): the shape of the archive layer's exact selections. Called from the walk's task
/// and read after the extraction: no lock.
final class ExactFilter: EntryFilter, @unchecked Sendable {
    let wanted: Set<String>
    private(set) var found: Set<String> = []
    /// Entries asked about.
    private(set) var asked = 0

    init(_ wanted: Set<String>) {
        self.wanted = wanted
    }

    var isComplete: Bool { found.count == wanted.count }

    func selects(_ path: RawSpan, kind _: FilteredEntryKind, linkTarget _: RawSpan?, ordinal _: Int) -> Bool {
        asked += 1
        // Unsafe: the path's bytes, copied during the call. Safe: valid for the call.
        let name = RecordingFilter.destinationPath(path.withUnsafeBytes { unsafe String(decoding: $0, as: UTF8.self) })
        return wanted.contains(name) && found.insert(name).inserted
    }
}

/// A complete filter stops the Apple Archive and `.xip` walks (and a second walk for late files after its last file):
/// what's extracted is the full extraction restricted to the selection, and fewer entries are read.
@Suite(.diskLifetimes) struct EarlyStopTests {
    static let parts: TreeParts = [.contents, .attributes, .hardLinks]

    /// An Apple Archive extraction of a coverage fixture.
    static func extract(_ name: String, into out: URL, filter: any EntryFilter?) async throws -> AEAStatistics {
        var options = AEAExtractionOptions()
        options.filter = filter
        let progress = ExtractionProgress()
        options.disk.progress = progress
        defer {
            // Progress ends at its totals, lowered to what a stopped walk planned.
            #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(name): \(progress.read())")
        }
        let statistics: AEAStatistics
        if name.hasSuffix(".aea") {
            let archive = try Coverage.open(name)
            defer { archive.close() }
            statistics = try await archive.extract(to: FilePath(out.path), options: options)
        } else {
            let archive = try AppleArchiveFile(path: FilePath(Coverage.file(name).path))
            defer { archive.close() }
            statistics = try await archive.extract(to: FilePath(out.path), options: options)
        }
        #expect(statistics.unreleasedBuffers == 0, "\(name)")
        return statistics
    }

    /// The first, a middle, and the last file selected (alone, then together), and the hard link whose file is the first
    /// of its cluster (made in a second walk): each extraction stops after its last selected entry, and equals the full
    /// extraction restricted to it.
    @Test(arguments: ["tree-raw.aar", "tree-lzfse-1m.aar", "tree-p2-lz4-1m.aea"])
    func stopsAfterTheLastSelectedEntry(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let full = directory.url.appending(path: "full")
        let everything = RecordingFilter { _, _, _ in true }
        let walked = try await Self.extract(name, into: full, filter: everything)
        let total = walked.walkedEntries
        #expect(total == everything.asked.count)
        let fullTree = try readTree(full, including: Self.parts)
        let order = everything.asked.map { RecordingFilter.destinationPath($0) }
        let files = order.indices.filter { everything.kinds[$0] == .file && (fullTree[order[$0]]?.hardLinks?.count ?? 1) == 1 }
        try #require(files.count >= 3)
        let picks = [files[0], files[files.count / 2], files[files.count - 1]]
        for selection in picks.map({ [$0] }) + [picks] {
            let paths = Set(selection.map { order[$0] })
            let out = directory.url.appending(path: "part-\(selection.map(String.init).joined(separator: "-"))")
            let filter = ExactFilter(paths)
            let statistics = try await Self.extract(name, into: out, filter: filter)
            let differences = try subsetDifferences(readTree(out, including: Self.parts), full: fullTree, selected: paths)
            #expect(differences.isEmpty, "\(name) \(paths): \(differences.prefix(10))")
            // Read up to the last selected entry, no further.
            #expect(filter.asked == selection.max()! + 1, "\(name) \(paths)")
            #expect(statistics.walkedEntries == selection.max()! + 1, "\(name) \(paths)")
        }
    }

    /// A selected hard link whose cluster's file (its first name) was refused is made in a second walk, which stops
    /// after that file's entry (the first walk after the link's): neither reads the entries past them.
    @Test func secondWalkStopsAfterItsLastFile() async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        var writer = ArchiveStreamWriter()
        writer.directory("d")
        writer.file("d/f", Array("data".utf8), cluster: 7, attributes: [("user.a", [0x61])])
        writer.file("d/other", Array("other".utf8))
        writer.file("d/l", [], cluster: 7)
        for index in 0..<20 {
            writer.file("d/after-\(index)", testBytes(100, seed: UInt64(index), compressible: false))
        }
        let url = directory.path("late.aar")
        try writer.write(to: url)
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        let full = directory.path("full")
        _ = try await archive.extract(to: FilePath(full.path))
        var options = AEAExtractionOptions()
        let filter = ExactFilter(["d/l"])
        options.filter = filter
        let out = directory.path("out")
        let statistics = try await archive.extract(to: FilePath(out.path), options: options)
        #expect(statistics.unreleasedBuffers == 0)
        // (The link alone is a file of its own: compared without hard links.)
        let differences = try subsetDifferences(
            readTree(out, including: [.contents, .attributes]), full: readTree(full, including: [.contents, .attributes]), selected: ["d/l"]
        )
        #expect(differences.isEmpty, "\(differences.prefix(10))")
        // `d`, `d/f`, `d/other`, `d/l`; then `d`, `d/f` again.
        #expect(filter.asked == 4)
        #expect(statistics.walkedEntries == 4 + 2)
    }

    /// Without `isComplete`, the same selection reads everything (the walks' check is the filter's, not the count's).
    @Test func incompleteFiltersReadToTheEnd() async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let everything = RecordingFilter { _, _, _ in true }
        let total = try await Self.extract("tree-raw.aar", into: directory.url.appending(path: "full"), filter: everything).walkedEntries
        let first = try #require(everything.asked.indices.first { everything.kinds[$0] == .file })
        let one = RecordingFilter { name, _, _ in name == everything.asked[first] }
        let statistics = try await Self.extract("tree-raw.aar", into: directory.url.appending(path: "one"), filter: one)
        #expect(statistics.walkedEntries == total)
        #expect(one.asked.count == total)
    }

    /// tar and cpio never stop early: a `._NAME` may come anywhere after its file.
    @Test func tarReadsToTheEnd() async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try StreamFilterLinkTests.tar(directory) { source in
            try Data("a".utf8).write(to: source.appending(path: "a"))
            try Data("b".utf8).write(to: source.appending(path: "b"))
        }
        defer { archive.close() }
        let filter = ExactFilter(["Tree/a"])
        let statistics = try await StreamFilterLinkTests.extract(archive, into: directory.url.appending(path: "out"), filter: filter)
        #expect(filter.isComplete)
        #expect(filter.asked == statistics.walkedEntries)
        #expect(filter.asked == 3)
    }

    /// A `.xip` stops after its selection too, and a selected extraction skips the content's SHA-1 unless asked: damage
    /// past the selection (in a stored block, which nothing else checks) fails a full extraction, not a selected one.
    @Test func xipStopsAndSkipsTheContentHash() async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        var cpio = CpioBuilder()
        cpio.directory(".")
        let first = testBytes(1_000, seed: 1, compressible: false)
        cpio.file("./first", first)
        cpio.hardLinks(["./linked", "./again"], testBytes(2_000, seed: 2, compressible: false))
        cpio.file("./data", testBytes(100_000, seed: 3, compressible: false))
        cpio.file("./last", testBytes(10, seed: 4, compressible: false))
        cpio.end()
        let url = try makeXIP(pbzx(cpio.bytes, blockSize: 65_536, store: true), in: directory)
        let intact = try XIPArchive(path: FilePath(url.path), signature: .none)
        let fullOut = directory.path("full")
        _ = try await intact.extract(to: FilePath(fullOut.path))
        // (Without hard links: `again` alone is a file of its own.)
        let fullTree = try readTree(fullOut, including: [.contents, .attributes])
        for paths: Set<String> in [["first"], ["again"], ["last"]] {
            let out = directory.path("part-\(paths.first!)")
            let filter = ExactFilter(paths)
            let statistics = try await intact.extract(to: FilePath(out.path), options: { var options = AEAExtractionOptions(); options.filter = filter; return options }())
            #expect(statistics.unreleasedBuffers == 0)
            let differences = try subsetDifferences(readTree(out, including: [.contents, .attributes]), full: fullTree, selected: paths)
            #expect(differences.isEmpty, "\(paths): \(differences.prefix(10))")
            // `.`, `first`, `linked` (refused, its data read), `again`: given after it, then the stop.
            let expected = ["first": 2, "again": 4, "last": 6][paths.first!]!
            #expect(filter.asked == expected, "\(paths)")
        }
        let start = intact.contentStart
        intact.close()

        var bytes = try Array(Data(contentsOf: url))
        bytes[start + 12 + 16 + 5 * 80 + 3_000 + 50_000] ^= 1 // In `data`'s contents.
        try Data(bytes).write(to: url)
        let damaged = try XIPArchive(path: FilePath(url.path), signature: .none)
        defer { damaged.close() }
        await #expect(throws: AEAError.authenticationFailed("the xip's Content SHA-1")) {
            _ = try await damaged.extract(to: FilePath(directory.path("damaged-full").path))
        }
        var options = AEAExtractionOptions()
        options.filter = ExactFilter(["first"])
        let out = directory.path("damaged-first")
        _ = try await damaged.extract(to: FilePath(out.path), options: options)
        #expect(try readTree(out, including: .contents)["first"]?.contents == first)
        options.filter = ExactFilter(["first"])
        options.authenticatesContent = true
        await #expect(throws: AEAError.authenticationFailed("the xip's Content SHA-1")) {
            _ = try await damaged.extract(to: FilePath(directory.path("damaged-authenticated").path), options: options)
        }
    }

    /// A later name repeating a selected hard link's (whose file was refused, so made in a second walk) is a duplicate
    /// Disk drops under `keepFirst`: its extended attributes never reach the file the first name made.
    @Test func duplicateLinksAddNothingToLateFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "EarlyStopTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        var writer = ArchiveStreamWriter()
        writer.file("f", Array("data".utf8), cluster: 7)
        writer.file("l", [], cluster: 7, attributes: [("user.first", [0x31])])
        writer.file("l", [], cluster: 7, attributes: [("user.duplicate", [0x32])])
        let url = directory.path("dup.aar")
        try writer.write(to: url)
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        var options = AEAExtractionOptions()
        options.disk.duplicates = .keepFirst
        options.filter = RecordingFilter { name, _, _ in name == "l" }
        let out = directory.path("out")
        let statistics = try await archive.extract(to: FilePath(out.path), options: options)
        #expect(statistics.unreleasedBuffers == 0)
        let tree = try readTree(out, including: [.contents, .attributes])
        #expect(Set(tree.keys) == ["l"])
        #expect(tree["l"]?.contents == Array("data".utf8))
        #expect(tree["l"]?.attributes == TestDisk.current.kept(["user.first": [0x31]], .extendedAttributes) ?? [:])
    }
}
