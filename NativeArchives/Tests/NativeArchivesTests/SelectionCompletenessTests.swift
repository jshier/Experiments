import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import NativeArchives
import Testing

/// When a stream walk's ``SelectionFilter`` is complete (nothing later can be selected, so `.aar`, `.aea`, and `.xip`
/// walks stop), and that a later duplicate is never selected.
@Suite(.diskLifetimes) struct SelectionCompletenessTests {
    /// Asks `filter` about each entry in turn: whether it selected each, and whether it was complete after each.
    static func walk(_ filter: SelectionFilter, _ entries: [(String, FilteredEntryKind)]) -> (selected: [Bool], complete: [Bool]) {
        var selected: [Bool] = []
        var complete: [Bool] = []
        for (path, kind) in entries {
            let bytes = Array(path.utf8)
            selected.append(filter.selects(bytes.span.bytes, kind: kind, linkTarget: nil, ordinal: selected.count))
            complete.append(filter.isComplete)
        }
        return (selected, complete)
    }

    static func filter(_ selectors: [String]) -> SelectionFilter {
        SelectionFilter(EntrySelection(selectors, scope: .subtrees))
    }

    /// A symbolic link stored without a target (a hostile Apple Archive can hold one): a selector through it says it's a
    /// link that doesn't resolve, from a stream walk as from the catalog.
    @Test func linksWithoutTargetsReportAsLinksInWalks() {
        let entries: [(String, ArchiveItem.Kind, String?)] = [("l", .symbolicLink, nil), ("d", .directory, nil), ("d/x", .file, nil)]
        let selection = EntrySelection(["l/x"], scope: .subtrees)
        let filter = SelectionFilter(selection)
        var catalog = ArchiveCatalog()
        for (index, (path, kind, target)) in entries.enumerated() {
            let filtered: FilteredEntryKind = kind == .symbolicLink ? .symbolicLink : kind == .directory ? .directory : .file
            _ = filter.selects(Array(path.utf8).span.bytes, kind: filtered, linkTarget: nil, ordinal: index)
            catalog.append(
                name: Array(path.utf8), kind: kind, size: 0, storedSize: 0, modificationTime: nil, mode: nil,
                linkTarget: target.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: index, secondary: 0)
            )
        }
        let walk = filter.unmatched.map(\.description)
        #expect(walk == ["no entry “l/x”: “l” is a link; it doesn’t resolve inside the archive"])
        #expect(walk == catalog.extractionChoice(selection).unmatched.map(\.description))
    }

    @Test func exactFilesCompleteOnceEachIsFound() {
        let (selected, complete) = Self.walk(Self.filter(["a/b.txt", "c", "c"]), [
            ("a", .directory), ("a/b.txt", .file), ("c", .hardLink), ("c", .file), ("d", .file),
        ])
        // The repeated selector is met by its first copy; the duplicate `c` isn't selected.
        #expect(selected == [false, true, true, false, false])
        #expect(complete == [false, false, true, true, true])
    }

    @Test func foldersGlobsAndAncestorsNeverComplete() {
        // A folder's subtree can continue anywhere.
        #expect(Self.walk(Self.filter(["a"]), [("a", .directory), ("a/x", .file)]).complete == [false, false])
        // A glob can match later names.
        #expect(Self.walk(Self.filter(["a/*.txt"]), [("a/b.txt", .file)]).complete == [false])
        // `Foo` matched through `Foo/bar` (its folder only implied): `Foo/baz` may come later.
        let ancestor = Self.walk(Self.filter(["Foo"]), [("Foo/bar", .file), ("Foo/baz", .file), ("Foo", .directory)])
        #expect(ancestor.selected == [true, true, true])
        #expect(ancestor.complete == [false, false, false])
        // Everything.
        let all = SelectionFilter(.all)
        #expect(Self.walk(all, [("a", .file)]).complete == [false])
        // Unmet: never complete.
        #expect(Self.walk(Self.filter(["a", "missing"]), [("a", .file), ("b", .file)]).complete == [false, false])
    }

    @Test func escapedAndNonASCIISelectorsComplete() {
        // `\[` names `[`, and each normalization form matches (é precomposed in the selector, decomposed in the name).
        let (selected, complete) = Self.walk(Self.filter(["x\\[1].txt", "caf\u{E9}"]), [("x[1].txt", .file), ("cafe\u{301}", .file)])
        #expect(selected == [true, true])
        #expect(complete == [false, true])
    }

    /// The same bytes `a\*` as a selector (naming `a*`) and as a literal path (naming `a\*`): two paths awaited, so the
    /// walk isn't complete after the first and selects both, in either order; each one's unmatched report names its own
    /// path.
    @Test func literalAndEscapedSelectorsWithTheSameBytesAreAwaitedApart() {
        let selection = EntrySelection(paths: [ArchivePath("a\\*")], literalPaths: [ArchivePath("a\\*")], scope: .subtrees)
        for entries in [[("a*", FilteredEntryKind.file), ("a\\*", .file)], [("a\\*", .file), ("a*", .file)]] {
            let filter = SelectionFilter(selection)
            let (selected, complete) = Self.walk(filter, entries)
            #expect(selected == [true, true], "\(entries)")
            #expect(complete == [false, true], "\(entries)")
            #expect(filter.unmatched.isEmpty)
        }
        let unmatched = SelectionFilter(selection)
        _ = Self.walk(unmatched, [("b", .file)])
        #expect(unmatched.unmatched.map(\.selector) == [ArchivePath("a\\*"), ArchivePath("a\\*")])
    }

    /// Selectors whose every match an earlier selector took first, and what the archive's members are for them: each
    /// set's selectors that match no entry at all.
    static let overlaps: [(selectors: [String], caseInsensitive: Bool, unmatched: [String])] = [
        // Exact overlap in subtrees: `a/b`'s entries are `a`'s too; `d` has no entry of its own, only `d/sub/…`.
        (["a", "a/b"], false, []), (["a/b", "a"], false, []), (["d/sub", "d"], false, []),
        // Globs: `c*` takes only what `caf*` took.
        (["caf\u{E9}*", "c*", "*\u{E9}"], false, []),
        // Still unmatched when nothing matches.
        (["a", "zz", "a/zz*"], false, ["zz", "a/zz*"]),
        // Under `-i` the same.
        (["A", "a/B", "D/SUB", "d", "CAF?"], true, []),
    ]
    static let overlapMembers: [ArchiveMember] = [
        .folder("a"), .folder("a/b"), .file("a/b/x", "x"), .file("d/sub/y", "y"), .file("caf\u{E9}", "c"),
    ]

    /// A stream walk's filter reports as unmatched only selectors matching no entry, though each entry is credited to
    /// the first selector matching it as the walk goes.
    @Test(arguments: overlaps.indices) func overlappedSelectorsMatchInAWalk(_ index: Int) {
        let (selectors, caseInsensitive, expected) = Self.overlaps[index]
        let filter = SelectionFilter(EntrySelection(selectors, scope: .subtrees, caseInsensitive: caseInsensitive))
        _ = Self.walk(filter, [("a", .directory), ("a/b", .directory), ("a/b/x", .file), ("d/sub/y", .file), ("caf\u{E9}", .file)])
        #expect(filter.unmatched.map(\.selector.description) == expected, "\(selectors)")
    }

    /// The catalog's choice (indexed formats' extraction) and `list`'s reads (a tar's walk, a ZIP's catalog) agree with
    /// the walk's filter.
    @Test(arguments: overlaps.indices) func overlappedSelectorsMatchInCatalogsAndReads(_ index: Int) async throws {
        let (selectors, caseInsensitive, expected) = Self.overlaps[index]
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for zip in [false, true] {
            let path = directory.url.appending(path: zip ? "o.zip" : "o.tar")
            try Data(zip ? ContentsLinkRegressionTests.zip(Self.overlapMembers) : TarBuilder.tar(Self.overlapMembers)).write(to: path)
            let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
            defer { archive.close() }
            let selection = EntrySelection(selectors, scope: .subtrees, caseInsensitive: caseInsensitive)
            let choice = try await archive.catalog().extractionChoice(selection)
            #expect(choice.unmatched.map(\.selector.description) == expected, "\(selectors) zip \(zip)")
            var sink = ContentsLinkRegressionTests.Recorder()
            let result = try await archive.read(ContentRequest(.selection(selection)), into: &sink)
            #expect(result.unmatched.map(\.selector.description) == expected, "\(selectors) zip \(zip)")
        }
    }

    /// The catalog's choice refuses later duplicates as the walk's filter does.
    @Test func catalogChoicesTakeAPathsFirstEntry() async throws {
        let (choice, names) = try await ExtractionSelectionTests.choice([.file("x", "1"), .file("x", "2"), .file("y", "y")], ["x"])
        #expect(choice.selected.map { names[$0]! } == ["x"])
        #expect(choice.selected == [0])
    }

    /// Coverage `.aar`s: the first, a middle, and the last file by exact path (each alone) stop the walk right after it
    /// and extract what the full extraction has for it; a folder and a glob read everything.
    @Test(
        .enabled(if: (try? TestData.file(set: "archive-coverage", name: "tree-raw.aar")) != nil, "run `Tools/test-data fetch archive-coverage`"),
        arguments: ["tree-raw.aar", "tree-lzfse-1m.aar"]
    )
    func coverageArchivesStopAfterTheSelection(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "SelectionCompletenessTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try FilePath(TestData.file(set: "archive-coverage", name: name).path(percentEncoded: false))
        let archive = try Archive.open(path)
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let full = directory.url.appending(path: "full")
        _ = try await archive.extract(to: FilePath(full.path(percentEncoded: false)))
        let parts: TreeParts = [.contents, .attributes]
        let fullTree = try readTree(full, including: parts)
        let files = catalog.indices.filter { catalog[$0].kind == .file && catalog[$0].path.count > 0 }
        try #require(files.count >= 3)
        let folder = try #require(catalog.indices.first { catalog[$0].kind == .directory && catalog[$0].path.count > 0 })
        let cases: [(selector: String, stops: Bool)] = [files[0], files[files.count / 2], files[files.count - 1]].map {
            (catalog[$0].path.description, true)
        } + [(catalog[folder].path.description, false), ("*", false)]
        for (selector, stops) in cases {
            let out = directory.url.appending(path: "out-\(selector.utf8.count)-\(stops)")
            var options = ArchiveOptions()
            options.selection = EntrySelection([selector], scope: .subtrees)
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.unmatched.isEmpty)
            let selected = Set(fullTree.keys.filter { selector == "*" || $0 == selector || $0.hasPrefix(selector + "/") })
            let differences = try subsetDifferences(readTree(out, including: parts), full: fullTree, selected: selected)
            #expect(differences.isEmpty, "\(name) \(selector): \(differences.prefix(10))")

            // The same selection as NativeAEA's filter: asked about entries up to the selected one only.
            let filter = CountingFilter(SelectionFilter(EntrySelection([selector], scope: .subtrees)))
            var aea = AEAExtractionOptions()
            aea.filter = filter
            let file = try AppleArchiveFile(path: path)
            defer { file.close() }
            let statistics = try await file.extract(to: FilePath(directory.url.appending(path: "aea-\(selector.utf8.count)-\(stops)").path), options: aea)
            #expect(statistics.unreleasedBuffers == 0)
            if stops {
                #expect(filter.lastSelected == filter.asked - 1, "\(name) \(selector)")
            } else {
                #expect(filter.asked == catalog.count, "\(name) \(selector)")
            }
        }
    }
}

/// A filter passed through, counting what it was asked. Called from the walk's task, read after it: no lock.
final class CountingFilter: EntryFilter, @unchecked Sendable {
    let base: SelectionFilter
    private(set) var asked = 0
    /// The ordinal of the last entry selected.
    private(set) var lastSelected = -1

    init(_ base: SelectionFilter) {
        self.base = base
    }

    var isComplete: Bool { base.isComplete }

    func selects(_ path: RawSpan, kind: FilteredEntryKind, linkTarget: RawSpan?, ordinal: Int) -> Bool {
        asked += 1
        let selected = base.selects(path, kind: kind, linkTarget: linkTarget, ordinal: ordinal)
        if selected { lastSelected = ordinal }
        return selected
    }
}
