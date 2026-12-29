import BytesTestSupport
import Disk
import Foundation
import NativeArchives
import Testing

/// Which entries `extract -- SELECTORS` takes, decided on the catalog.
@Suite(.diskLifetimes) struct ExtractionSelectionTests {
    typealias Member = ArchiveMember

    static func choice(_ members: [Member], _ selectors: [String]) async throws -> (choice: ExtractionChoice, names: [Int: String]) {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.appending(path: "a.tar")
        try Data(TarBuilder.tar(members)).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let names = Dictionary(uniqueKeysWithValues: catalog.indices.map { ($0, catalog[$0].path.description) })
        return (catalog.extractionChoice(EntrySelection(selectors, scope: .subtrees)), names)
    }

    @Test func foldersBringTheirSubtreesAndLinksTheirData() async throws {
        let (choice, names) = try await Self.choice([
            .folder("a"), .file("a/x", "x"), .folder("a/b"), .file("a/b/y", "y"),
            .file("data", "d"), .hardLink("c/again", "data"), .file("other", "o"),
        ], ["a/b", "c/again", "nope", "a/*"])
        #expect(choice.selected.map { names[$0]! } == ["a/x", "a/b", "a/b/y", "c/again"])
        // The hard link's data, unselected, comes along to be written hidden.
        #expect(choice.sources.map { names[$0]! } == ["data"])
        #expect(choice.unmatched.map(\.selector.description) == ["nope"])
    }

    /// Entries beneath an earlier link or file aren't extracted, so they aren't chosen.
    @Test func shadowedEntriesAreNotChosen() async throws {
        let (choice, names) = try await Self.choice([
            .link("l", "real"), .file("l/f", "shadowed"), .file("real/f", "r"), .file("plain", "p"), .file("plain/g", "shadowed"),
        ], ["l", "plain", "real"])
        #expect(choice.selected.map { names[$0]! } == ["l", "real/f", "plain"])
        #expect(choice.unmatched.isEmpty)
    }

    @Test func noSelectorMatchesNothing() async throws {
        let (choice, _) = try await Self.choice([.file("a", "a")], ["b"])
        #expect(choice.selected.isEmpty && choice.sources.isEmpty && choice.unmatched == [UnmatchedSelector(selector: ArchivePath("b"))])
    }

    /// A stream walk's filter extracts what the catalog's choice would: a hard link whose data entry isn't selected
    /// gets its data, and an entry beneath an earlier (unselected) link isn't made through it.
    @Test func streamWalksExtractTheChoice() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.appending(path: "a.tar")
        try Data(TarBuilder.tar([
            .file("data", "d"), .hardLink("again", "data"), .link("l", "real"), .file("l/f", "shadowed"), .file("real/f", "r"),
        ])).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.selection = EntrySelection(["again", "l/f", "real/f", "nope"], scope: .subtrees)
        let out = directory.url.appending(path: "out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        let made = try FileManager.default.subpathsOfDirectory(atPath: out.path(percentEncoded: false)).sorted()
        #expect(made == ["again", "real", "real/f"], "\(made)")
        #expect(try String(contentsOf: out.appending(path: "again"), encoding: .utf8) == "d")
        // `l/f` is shadowed by the link `l` (never made, never followed): no entry by that name, as the catalog's
        // choice says too; the report says where the link leads.
        #expect(summary.unmatched.map(\.description) == ["no entry “l/f”: “l” is a link; the entry is stored as “real/f”", "no entry “nope”"])
        let (choice, _) = try await Self.choice([
            .file("data", "d"), .hardLink("again", "data"), .link("l", "real"), .file("l/f", "shadowed"), .file("real/f", "r"),
        ], ["again", "l/f", "real/f", "nope"])
        #expect(choice.unmatched == summary.unmatched)
    }

    /// The members ``unmatchedSelectorsSayWhereTheEntryIs()`` reads, with a link to a file, links to folders (one stored,
    /// one only implied), a chain, a link leading where nothing is stored, a loop, and a target leaving the archive.
    static let linkedMembers: [Member] = [
        .folder("real"), .file("real/f", "r"), .folder("real/sub"), .file("real/sub/g", "g"), .file("implied/h", "h"),
        .link("l", "real"), .link("m", "l"), .link("i", "implied"), .link("file", "real/f"), .link("loop", "loop"),
        .link("out", "../x"),
    ]

    /// What each unmatched selector reports, where it passes a link; one table for the catalog's choice (an indexed
    /// format) and a stream walk's filter (tar), which must agree.
    static let linkedReports: [(selector: String, report: String)] = [
        ("l/f", "no entry “l/f”: “l” is a link; the entry is stored as “real/f”"),
        ("l/sub", "no entry “l/sub”: “l” is a link; the entries are stored beneath “real/sub”"),
        ("m/sub/g", "no entry “m/sub/g”: “m” is a link; the entry is stored as “real/sub/g”"),
        ("i/h", "no entry “i/h”: “i” is a link; the entry is stored as “implied/h”"),
        ("l/./sub/../f", "no entry “l/./sub/../f”: “l” is a link; the entry is stored as “real/f”"),
        ("l/missing", "no entry “l/missing”: “l” is a link; nothing is stored as “real/missing”"),
        ("file/x", "no entry “file/x”: “file” is a link; it doesn’t resolve inside the archive"),
        ("loop/x", "no entry “loop/x”: “loop” is a link; it doesn’t resolve inside the archive"),
        ("out/x", "no entry “out/x”: “out” is a link; it doesn’t resolve inside the archive"),
        ("real/missing", "no entry “real/missing”"),
    ]

    /// `extract -- PATH-THROUGH-A-LINK` names nothing (extraction matches stored names) and says where the entry is: an
    /// indexed format resolves on its catalog, a stream walk over the claims it kept (no second walk).
    @Test func unmatchedSelectorsSayWhereTheEntryIs() async throws {
        let selectors = Self.linkedReports.map(\.selector)
        let (choice, _) = try await Self.choice(Self.linkedMembers, selectors)
        #expect(choice.unmatched.map(\.description) == Self.linkedReports.map(\.report))
        let implied = try #require(choice.unmatched.first { $0.selector == ArchivePath("i/h") })
        #expect(implied.storedPath == ArchivePath("implied/h") && implied.link == ArchivePath("i") && !implied.isFolder)

        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.appending(path: "linked.tar")
        try Data(TarBuilder.tar(Self.linkedMembers)).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.selection = EntrySelection(selectors, scope: .subtrees)
        let summary = try await archive.extract(to: FilePath(directory.url.appending(path: "out").path(percentEncoded: false)), options: options)
        #expect(summary.unmatched == choice.unmatched)
    }
}
