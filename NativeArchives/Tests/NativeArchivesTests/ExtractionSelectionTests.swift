import BytesTestSupport
import Disk
import Foundation
import NativeArchives
import Testing

/// Which entries `extract -- SELECTORS` takes, decided on the catalog.
@Suite(.diskLifetimes) struct ExtractionSelectionTests {
    typealias Member = ContentsLinkRegressionTests.Member

    static func choice(_ members: [Member], _ selectors: [String]) async throws -> (choice: ExtractionChoice, names: [Int: String]) {
        let directory = try TemporaryDirectory()
        let path = directory.url.appending(path: "a.tar")
        try Data(ContentsLinkRegressionTests.tar(members)).write(to: path)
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
        #expect(choice.unmatched.map(\.description) == ["nope"])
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
        #expect(choice.selected.isEmpty && choice.sources.isEmpty && choice.unmatched.map(\.description) == ["b"])
    }

    /// A stream walk's filter extracts what the catalog's choice would: a hard link whose data entry isn't selected
    /// gets its data, and an entry beneath an earlier (unselected) link isn't made through it.
    @Test func streamWalksExtractTheChoice() async throws {
        let directory = try TemporaryDirectory()
        let path = directory.url.appending(path: "a.tar")
        try Data(ContentsLinkRegressionTests.tar([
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
        // choice says too.
        #expect(summary.unmatched.map(\.description) == ["l/f", "nope"])
        let (choice, _) = try await Self.choice([
            .file("data", "d"), .hardLink("again", "data"), .link("l", "real"), .file("l/f", "shadowed"), .file("real/f", "r"),
        ], ["again", "l/f", "real/f", "nope"])
        #expect(choice.unmatched.map(\.description) == summary.unmatched.map(\.description))
    }
}
