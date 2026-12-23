import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// A filter deciding by path and recording what it was asked, in order. Called from one task (the walk's), and read
/// after the extraction returns: no lock (`@unchecked Sendable`).
final class RecordingFilter: EntryFilter, @unchecked Sendable {
    let decide: (String, FilteredEntryKind, Int) -> Bool
    /// Every path asked about, in order, and the selected ones.
    var asked: [String] = []
    var selected: [String] = []
    var ordinals: [Int] = []
    /// Each asked entry's kind and link target, in order.
    var kinds: [FilteredEntryKind] = []
    var linkTargets: [String?] = []

    init(_ decide: @escaping (String, FilteredEntryKind, Int) -> Bool) {
        self.decide = decide
    }

    func selects(_ path: RawSpan, kind: FilteredEntryKind, linkTarget: RawSpan?, ordinal: Int) -> Bool {
        // Unsafe: the path's bytes, copied during the call. Safe: valid for the call.
        let name = path.withUnsafeBytes { unsafe String(decoding: $0, as: UTF8.self) }
        asked.append(name)
        ordinals.append(ordinal)
        kinds.append(kind)
        // Unsafe: the target's bytes, copied during the call. Safe: valid for the call.
        if let linkTarget {
            linkTargets.append(linkTarget.withUnsafeBytes { unsafe String(decoding: $0, as: UTF8.self) })
        } else {
            linkTargets.append(nil)
        }
        let answer = decide(name, kind, ordinal)
        if answer { selected.append(name) }
        return answer
    }

    /// A path as the destination names it: no `./`, no trailing `/`, relative to `root`'s prefix (`Tree/`).
    static func destinationPath(_ path: String, dropping prefix: String = "") -> String {
        var path = Substring(path)
        while path.hasPrefix("./") { path = path.dropFirst(2) }
        while path.hasPrefix("/") { path = path.dropFirst() }
        while path.hasSuffix("/") { path = path.dropLast() }
        if !prefix.isEmpty {
            if path == prefix { return "" }
            if path.hasPrefix(prefix + "/") { path = path.dropFirst(prefix.count + 1) }
        }
        return String(path)
    }
}

/// Filtered extraction of the stream formats (``AEAExtractionOptions/filter``): the full extraction restricted to the
/// selected entries and the folders above them, hard links whose file was refused made from it.
@Suite(.diskLifetimes) struct StreamFilterTests {
    /// A file's ACL comes once when it's made for a selected hard link, the file refused: one link selected or two, each with
    /// the ACL in its own `._NAME` too, as macOS's `tar` writes it.
    @Test(.needs(.accessControlLists), .systemTools("tar")) func aSelectedLinksACLComesOnce() async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterTests")
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("acl".utf8).write(to: source.appending(path: "h"))
        for name in ["h2", "h3"] {
            try FileManager.default.linkItem(at: source.appending(path: "h"), to: source.appending(path: name))
        }
        try ExternalTool.run("/bin/chmod", ["+a", "group:staff deny delete", source.appending(path: "h").path])
        let file = directory.path("acl.tar")
        try ExternalTool.run(ExternalTool.systemTool("tar")!, ["-cf", file.path, "h", "h2", "h3"], in: source)
        let expected = try readItem(at: source.appending(path: "h"), including: .accessControlList).accessControlList
        #expect(expected != nil)
        let archive = try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        for names in [["h2"], ["h2", "h3"], ["h", "h2"]] {
            var options = AEAExtractionOptions()
            options.filter = RecordingFilter { path, _, _ in names.contains(path) }
            let out = directory.path("out-\(names.joined())")
            let destination = try Destination(FilePath(out.path(percentEncoded: false)))
            defer { destination.close() }
            try await archive.extract(into: destination, options: options)
            for name in names {
                let actual = try readItem(at: out.appending(path: name), including: .accessControlList).accessControlList
                #expect(actual == expected, "\(name) of \(names)")
            }
        }
    }

    static let parts: TreeParts = [.contents, .attributes, .hardLinks]

    /// Runs `extract` whole, with a filter selecting everything (which records the order), with one refusing the
    /// first name of every hard-linked file and every third other entry, and with one refusing everything; compares
    /// each with the whole (`root` the tree's folder in a destination, `prefix` its name in the archive).
    static func check(
        _ label: String, in directory: URL, prefix: String = "", root: (URL) -> URL = { $0 },
        _ extract: (URL, AEAExtractionOptions) async throws -> AEAStatistics
    ) async throws {
        let full = directory.appending(path: "full")
        _ = try await extract(full, AEAExtractionOptions())
        let fullTree = try readTree(root(full), including: parts)

        // Everything selected: the same tree.
        let all = RecordingFilter { _, _, _ in true }
        var options = AEAExtractionOptions()
        options.filter = all
        let everything = directory.appending(path: "all")
        _ = try await extract(everything, options)
        #expect(try readTree(root(everything), including: parts) == fullTree, "\(label): everything selected")
        #expect(all.ordinals == Array(0..<all.ordinals.count), "\(label)")
        // Symbolic links, and only they, come with a target.
        for (index, kind) in all.kinds.enumerated() {
            #expect((kind == .symbolicLink) == (all.linkTargets[index] != nil), "\(label): \(all.asked[index]), \(kind)")
        }

        // The first name of each hard-linked file refused (its other names selected), and every third other entry.
        let order = all.asked.map { RecordingFilter.destinationPath($0, dropping: prefix) }
        var firstNames = Set<String>()
        var seenGroups = Set<[String]>()
        for path in order {
            guard let links = fullTree[path]?.hardLinks, links.count > 1, !seenGroups.contains(links) else { continue }
            seenGroups.insert(links)
            firstNames.insert(path)
        }
        #expect(!firstNames.isEmpty, "\(label): no hard links")
        let some = RecordingFilter { name, _, ordinal in
            let path = RecordingFilter.destinationPath(name, dropping: prefix)
            return !firstNames.contains(path) && (ordinal % 3 != 1 || fullTree[path]?.hardLinks?.count ?? 0 > 1)
        }
        options.filter = some
        let part = directory.appending(path: "part")
        _ = try await extract(part, options)
        let selected = Set(some.selected.map { RecordingFilter.destinationPath($0, dropping: prefix) }.filter { !$0.isEmpty })
        let differences = try subsetDifferences(readTree(root(part), including: parts), full: fullTree, selected: selected)
        #expect(differences.isEmpty, "\(label): \(differences.prefix(10))")

        // The file with an extended attribute refused (ditto's `._attr.txt` comes after it, given by path): its attributes
        // go with it.
        if fullTree.keys.contains(where: { $0.hasSuffix("attr.txt") }) {
            let noAttributes = RecordingFilter { name, _, _ in !name.hasSuffix("attr.txt") }
            options.filter = noAttributes
            let out = directory.appending(path: "no-attributes")
            _ = try await extract(out, options)
            let selected = Set(noAttributes.selected.map { RecordingFilter.destinationPath($0, dropping: prefix) }.filter { !$0.isEmpty })
            let differences = try subsetDifferences(readTree(root(out), including: parts), full: fullTree, selected: selected)
            #expect(differences.isEmpty, "\(label), attr.txt refused: \(differences.prefix(10))")
        }

        // Nothing selected: nothing made, no error.
        options.filter = RecordingFilter { _, _, _ in false }
        let none = directory.appending(path: "none")
        _ = try await extract(none, options)
        #expect(try readTree(none).isEmpty, "\(label): nothing selected")
    }

    /// tar and cpio from the system's archivers (StreamArchiveTests' makers and tree: a hard link to an earlier file;
    /// ditto's `._NAME` attributes after their files).
    @Test(.systemTools("ditto"), arguments: StreamArchiveTests.makers)
    func streamArchives(_ maker: StreamArchiveTests.Maker) async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let names = try StreamArchiveTests.makeTree(in: directory.url, fifo: maker.takesFIFOs)
        let source = directory.url.appending(path: "source")
        let archive = directory.url.appending(path: maker.fileName)
        if maker.namesOnStdin {
            _ = try ExternalTool.run(maker.tool, maker.arguments + [archive.path], in: source, input: Array((names.joined(separator: "\n") + "\n").utf8))
        } else if maker.tool == "/usr/bin/ditto" {
            _ = try ExternalTool.run(maker.tool, maker.arguments + ["Tree", archive.path], in: source)
        } else {
            _ = try ExternalTool.run(maker.tool, maker.arguments + [archive.path, "Tree"], in: source)
        }
        let opened = try StreamArchive(path: FilePath(archive.path(percentEncoded: false)))
        defer { opened.close() }
        let isDitto = maker.tool == "/usr/bin/ditto"
        try await Self.check(maker.name, in: directory.url, prefix: isDitto ? "" : "Tree", root: { isDitto ? $0 : $0.appending(path: "Tree") }) { out, options in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)))
            defer { destination.close() }
            let statistics = try await opened.extract(into: destination, options: options)
            #expect(statistics.unreleasedBuffers == 0)
            return statistics
        }
    }

    /// Apple Archive (`aa archive`'s coverage tree: hard links across directories), plain and as an `.aea`.
    @Test(arguments: ["tree-raw.aar", "tree-p2-lz4-1m.aea"])
    func appleArchives(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        try await Self.check(name, in: directory.url) { out, options in
            if name.hasSuffix(".aea") {
                let archive = try Coverage.open(name)
                defer { archive.close() }
                return try await archive.extract(to: FilePath(out.path), options: options)
            }
            let archive = try AppleArchiveFile(path: FilePath(Coverage.file(name).path))
            defer { archive.close() }
            return try await archive.extract(to: FilePath(out.path), options: options)
        }
    }
}

/// The review's cases (2026-12-18): hard links whose file was refused, made in a second walk.
@Suite(.diskLifetimes) struct StreamFilterLinkTests {
    static let parts: TreeParts = [.contents, .attributes, .hardLinks]

    /// A tar of `Tree`, built in `directory/source` by `build`, made by the system's tar with `flags`.
    static func tar(_ directory: TemporaryDirectory, flags: String = "-cf", name: String = "a.tar", _ build: (URL) throws -> Void) throws -> StreamArchive {
        let source = directory.path("source")
        let tree = source.appending(path: "Tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try build(tree)
        let archive = directory.path(name)
        _ = try ExternalTool.run(bsdtar, [flags, archive.path, "Tree"], in: source)
        return try StreamArchive(path: FilePath(archive.path(percentEncoded: false)))
    }

    static func extract(_ archive: StreamArchive, into url: URL, filter: any EntryFilter?) async throws -> AEAStatistics {
        var options = AEAExtractionOptions()
        options.filter = filter
        options.disk.stopsOnFirstFailure = false
        let progress = ExtractionProgress()
        options.disk.progress = progress
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let destination = try Destination(FilePath(url.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination, options: options)
        #expect(statistics.failures.isEmpty, "\(statistics.failures)")
        #expect(statistics.unreleasedBuffers == 0)
        // Progress ends at its totals (a late file's bytes included).
        #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(progress.read())")
        return statistics
    }

    /// A refused empty file and a refused file with an extended attribute (tar's `._NAME` before it), each with a
    /// selected hard link: the links are made, the second with the attribute; statistics count what's extracted.
    @Test func tarLinksToRefusedFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterLinkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.tar(directory) { tree in
            _ = FileManager.default.createFile(atPath: tree.appending(path: "empty").path, contents: Data())
            #expect(link(tree.appending(path: "empty").path, tree.appending(path: "emptyLink").path) == 0)
            _ = FileManager.default.createFile(atPath: tree.appending(path: "attr").path, contents: Data("hello".utf8))
            if TestDisk.current.has(.extendedAttributes) { try ExtendedAttributes.set("user.note", to: Array("value".utf8), onItemAt: tree.appending(path: "attr").path) }
            #expect(link(tree.appending(path: "attr").path, tree.appending(path: "attrLink").path) == 0)
        }
        defer { archive.close() }
        let full = directory.path("full")
        _ = try await Self.extract(archive, into: full, filter: nil)
        let fullTree = try readTree(full.appending(path: "Tree"), including: Self.parts)
        #expect(fullTree["attrLink"]?.attributes?["user.note"] == TestDisk.current.kept(Array("value".utf8), .extendedAttributes))
        let filter = RecordingFilter { name, _, _ in !name.hasSuffix("Tree/empty") && !name.hasSuffix("Tree/attr") }
        let part = directory.path("part")
        let statistics = try await Self.extract(archive, into: part, filter: filter)
        let selected = Set(filter.selected.map { RecordingFilter.destinationPath($0, dropping: "Tree") }.filter { !$0.isEmpty })
        #expect(selected == ["emptyLink", "attrLink"])
        let differences = try subsetDifferences(readTree(part.appending(path: "Tree"), including: Self.parts), full: fullTree, selected: selected)
        #expect(differences.isEmpty, "\(differences)")
        // The folder and the two links: the refused files aren't counted.
        #expect(statistics.entries == 3 && statistics.files == 2, "\(statistics.entries) entries, \(statistics.files) files")
    }

    /// The filter is given a symbolic link's target as stored, refused or selected, and no target for a hard link or a
    /// file.
    @Test(arguments: [false, true]) func symbolicLinkTargets(selected: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterLinkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let bytes = TarEdgeTests.entry("d/f", Array("abc".utf8)) + TarEdgeTests.entry("d/s", type: "2", link: "../d/./f")
            + TarEdgeTests.entry("d/l", type: "1", link: "d/f") + [UInt8](repeating: 0, count: 1024)
        let archive = try TarEdgeTests.archive(bytes, in: directory)
        defer { archive.close() }
        let filter = RecordingFilter { name, _, _ in selected || name != "d/s" }
        _ = try await Self.extract(archive, into: directory.path("out"), filter: filter)
        #expect(filter.asked == ["d/f", "d/s", "d/l"])
        #expect(filter.kinds == [.file, .symbolicLink, .hardLink])
        #expect(filter.linkTargets == [nil, "../d/./f", nil])
    }

    /// tar link chains (`l1 -> f`, `l2 -> l1`), each way of refusing some of them: what's selected is made.
    @Test(arguments: [["l1"], ["f", "l1"], ["f"]])
    func tarChains(_ refused: [String]) async throws {
        let directory = try TemporaryDirectory(prefix: "StreamFilterLinkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        // `f`'s extended attribute is its own (a pax record), which its links share through the inode.
        let bytes = TarEdgeTests.pax([("SCHILY.xattr.user.note", Array("n".utf8))]) + TarEdgeTests.entry("f", Array("abc".utf8))
            + TarEdgeTests.entry("l1", type: "1", link: "f") + TarEdgeTests.entry("l2", type: "1", link: "l1") + [UInt8](repeating: 0, count: 1024)
        let archive = try TarEdgeTests.archive(bytes, in: directory)
        defer { archive.close() }
        let full = directory.path("full")
        _ = try await Self.extract(archive, into: full, filter: nil)
        let fullTree = try readTree(full, including: Self.parts)
        let filter = RecordingFilter { name, _, _ in !refused.contains(name) }
        let part = directory.path("part")
        let statistics = try await Self.extract(archive, into: part, filter: filter)
        let differences = try subsetDifferences(readTree(part, including: Self.parts), full: fullTree, selected: Set(filter.selected))
        #expect(differences.isEmpty, "\(refused) refused: \(differences)")
        // Only what's extracted is counted: a refused `f` and its attribute aren't.
        #expect(statistics.entries == 3 - refused.count)
        #expect(statistics.withExtendedAttributes == (refused.contains("f") ? 0 : 1))
    }

    /// Peak memory of a refused 1 GiB file (≈1 MB as tar.gz) made through its selected hard link: what an unfiltered
    /// extraction's walk holds, not the file (opt-in: `SUBSET_MEMORY=1`; the process's peak, so run it alone).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SUBSET_MEMORY"] != nil, "SUBSET_MEMORY=1 measures peak memory"))
    func lateFileMemory() async throws {
        let size = 1 << 30
        let directory = try TemporaryDirectory(prefix: "StreamFilterLinkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.tar(directory, flags: "-czf", name: "a.tar.gz") { tree in
            let path = tree.appending(path: "big").path
            _ = FileManager.default.createFile(atPath: path, contents: nil)
            let handle = try FileHandle(forWritingTo: URL(filePath: path))
            let chunk = Data(count: 8 << 20)
            for _ in 0..<(size / chunk.count) { handle.write(chunk) }
            try handle.close()
            #expect(link(path, tree.appending(path: "bigLink").path) == 0)
        }
        defer { archive.close() }
        func peak() -> Int {
            var usage = rusage()
            #if canImport(Glibc)
            getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
            #else
            getrusage(RUSAGE_SELF, &usage)
            #endif
            return Int(usage.ru_maxrss)
        }
        let before = peak()
        let out = directory.path("out")
        _ = try await Self.extract(archive, into: out, filter: RecordingFilter { name, _, _ in !name.hasSuffix("Tree/big") })
        let after = peak()
        print("lateFileMemory: peak \(before >> 20) MiB before, \(after >> 20) MiB after")
        let attributes = try FileManager.default.attributesOfItem(atPath: out.appending(path: "Tree/bigLink").path)
        #expect(attributes[.size] as? Int == size)
        #expect(after - before < 256 << 20)
    }
}

/// XAR extraction of a subset (``XARExtractionOptions/subset``).
@Suite(.diskLifetimes) struct XARSubsetTests {
    /// The forged archive of XARForgeryTests' hard links, plus a file whose attribute's name is invalid (it fails when
    /// selected) and a folder.
    static func archive(in directory: TemporaryDirectory) throws -> XARArchive {
        let badAttribute = "<ea id=\"0\"><name></name><offset>20</offset><size>2</size><length>2</length>"
            + "<encoding style=\"application/octet-stream\"/></ea>"
        // The original's extended attribute and resource fork, which its links share (review 2026-12-18).
        let attributes = "<ea id=\"1\"><name>user.note</name><offset>20</offset><size>2</size><length>2</length>"
            + "<encoding style=\"application/octet-stream\"/></ea>"
            + "<ea id=\"2\"><name>com.apple.ResourceFork</name><offset>22</offset><size>2</size><length>2</length>"
            + "<encoding style=\"application/octet-stream\"/></ea>"
        let files = XARForgeryTests.file("dir", id: 10, type: "directory", inner: XARForgeryTests.file("inner", id: 13, offset: 20, size: 2))
            + XARForgeryTests.file("original", id: 1, offset: 20, size: 4, type: "hardlink", typeAttributes: " link=\"original\"", inner: attributes)
            + XARForgeryTests.file("bad", id: 14, offset: 20, size: 4, inner: badAttribute)
            + XARForgeryTests.file("link", id: 3, type: "hardlink", typeAttributes: " link=\"1\"")
            + XARForgeryTests.file("other", id: 15, offset: 20, size: 3)
        return try XARForgeryTests.open(XARForgeryTests.archive(files, heap: Array("data".utf8)), in: directory)
    }

    /// Each subset against the whole: the selected members, the folders above them; a link whose original isn't
    /// selected made from the original written hidden (a source).
    @Test func subsets() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.archive(in: directory)
        defer { archive.close() }
        let paths = archive.entries.map(\.path)
        #expect(paths == ["dir", "dir/inner", "original", "bad", "link", "other"])
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let full = directory.path("full")
        let whole = try await archive.extract(to: FilePath(full.path), options: options)
        #expect(whole.failures.map(\.path) == ["bad"])
        // (The forged members have no times: each extraction's own.)
        let parts: TreeParts = [.contents, .attributes, .hardLinks]
        let fullTree = try readTree(full, including: parts)
        #expect(fullTree["link"]?.attributes?["user.note"] == TestDisk.current.kept(Array("da".utf8), .extendedAttributes))
        #expect(fullTree["link"]?.attributes?["com.apple.ResourceFork"] == TestDisk.current.kept(Array("ta".utf8), .extendedAttributes))
        // (selected, sources): the inner file alone; the link with its original as a source; everything but "bad"; none.
        let cases: [([Int], [Int])] = [([1], []), ([4], [2]), ([0, 1, 2, 4, 5], []), ([], [])]
        for (run, (selected, sources)) in cases.enumerated() {
            options.subset = EntrySubset(selected: selected, sources: sources)
            let progress = ExtractionProgress()
            options.disk.progress = progress
            let out = directory.path("part-\(run)")
            let summary = try await archive.extract(to: FilePath(out.path), options: options)
            // "bad" is never selected: its invalid attribute fails nothing.
            #expect(summary.failures.isEmpty, "\(selected)")
            // Progress ends at its totals, a source's bytes included.
            #expect(progress.entries == progress.expectedEntries, "\(selected): \(progress.read())")
            #expect(progress.bytes == progress.expectedBytes, "\(selected): \(progress.read())")
            let differences = try subsetDifferences(readTree(out, including: parts), full: fullTree, selected: Set(selected.map { paths[$0] }))
            #expect(differences.isEmpty, "\(selected): \(differences)")
        }
    }
}
