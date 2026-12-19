import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Testing

/// Extraction of a subset of the entries (``StuffItExtractionOptions/subset``): the full extraction restricted to the
/// selected entries and the folders above them; unselected entries not checked.
@Suite(.diskLifetimes)
struct SubsetTests {
    /// Extracts `archive` whole and with `selected` (indices), and compares the trees.
    static func compare(_ archive: StuffItArchive, selected: [Int], in directory: TemporaryDirectory, run: Int) async throws -> [String] {
        let full = directory.url.appending(path: "full-\(run)")
        let part = directory.url.appending(path: "part-\(run)")
        var options = StuffItExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let whole = try await archive.extract(to: FilePath(full.path(percentEncoded: false)), options: options)
        options.subset = EntrySubset(selected: selected)
        let summary = try await archive.extract(to: FilePath(part.path(percentEncoded: false)), options: options)
        // Only selected entries fail (the same as they did in the whole extraction).
        let selectedSet = Set(selected)
        #expect(summary.failures.map(\.entry.index) == whole.failures.map(\.entry.index).filter(selectedSet.contains))
        let parts: TreeParts = [.contents, .attributes, .modification]
        let fullTree = try readTree(full, including: parts)
        let partTree = try readTree(part, including: parts)
        // Paths as the destination spells them (its keys may be decomposed).
        let byForm = Dictionary(fullTree.keys.map { ($0.decomposedStringWithCanonicalMapping, $0) }, uniquingKeysWith: { first, _ in first })
        let failed = Set(whole.failures.map(\.entry.index))
        let paths = selected.filter { !failed.contains($0) }.map { index in
            let path = archive.entries[index].path
            return byForm[path.decomposedStringWithCanonicalMapping] ?? path
        }
        return subsetDifferences(partTree, full: fullTree, selected: Set(paths))
    }

    /// Classic, StuffIt 5, and StuffIt X archives (solid streams shared by several files) from the samples: every third
    /// entry, a single file deep in the tree, and the last entry alone.
    @Test(.enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"), arguments: [
        "archive.org-mg-icons/dilbert_icons.sit", "archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx", "archive.org-macgarden-sitx/iGlasses.sitx",
        "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx",
    ])
    func samples(_ name: String) async throws {
        let archive = try StuffItArchive(path: StuffItSamples.path(name))
        defer { archive.close() }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let count = archive.entries.count
        let file = archive.entries.last { $0.kind == .file }?.index ?? 0
        for (run, selected) in [Array(stride(from: 1, to: count, by: 3)), [file], [count - 1]].enumerated() {
            let differences = try await Self.compare(archive, selected: selected, in: directory, run: run)
            #expect(differences.isEmpty, "\(name), \(selected.count) selected: \(differences.prefix(10))")
        }
    }

    /// Unselected entries aren't checked: a fork of an unknown method and one failing its CRC fail nothing (each would
    /// fail its entry if selected), and aren't made.
    @Test func unselectedAreNotChecked() async throws {
        var unknown = ClassicWriter.file("unknown", data: [1])
        unknown.dataMethod = 4
        var wrong = ClassicWriter.file("wrong", data: [1, 2, 3])
        wrong.dataCRC = 0x1234
        let items = [unknown, ClassicWriter.folder("A"), ClassicWriter.file("fine", data: [4]), ClassicWriter.end, wrong]
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(ClassicWriter.archive(items)) { archive in
            var options = StuffItExtractionOptions()
            options.subset = EntrySubset(selected: [2])
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty)
            #expect(summary.report.files == 1)
        }
        let tree = try readTree(out, including: [.contents])
        #expect(Set(tree.keys) == ["A", "A/fine"])
        #expect(tree["A/fine"]?.contents == [4])
    }

    /// An empty subset extracts nothing, without an error.
    @Test func emptySubset() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(ClassicWriter.archive([ClassicWriter.folder("A"), ClassicWriter.file("1", data: [1]), ClassicWriter.end])) { archive in
            var options = StuffItExtractionOptions()
            options.subset = EntrySubset(selected: [Int]())
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty)
        }
        #expect(try readTree(out).isEmpty)
    }
}
