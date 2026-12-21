import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// A catalog walk's feed: its batches are the finished catalog, however the walk ends.
@Suite(.diskLifetimes) struct CatalogFeedTests {
    typealias Member = ArchiveMember

    /// 2,600 files in 26 folders: two full batches and a part.
    static let members: [Member] = (0..<2600).map { .file("d\($0 % 26)/f\($0)", String($0)) }

    /// Each item's index, name, kind, size, and mode.
    static func rows(_ items: some Sequence<ArchiveItem>) -> [String] {
        items.map { "\($0.index) \($0.path) \($0.kind) \($0.size ?? -1) \($0.storedSize ?? -1) \($0.mode ?? 0)" }
    }

    /// The catalog of the archive at `path` with a feed, and the feed.
    static func fed(_ path: FilePath, credentials: ArchiveCredentials = ArchiveCredentials()) async throws -> (ArchiveCatalog, CatalogFeed) {
        let archive = try Archive.open(path, credentials: credentials)
        defer { archive.close() }
        var options = ContentOptions()
        let feed = CatalogFeed()
        options.feed = feed
        return try await (archive.catalog(options: options), feed)
    }

    /// The feed's batches, taken twice (before and after more is published, here all at once), equal the catalog, item
    /// for item (equal items: the same archive id), and build the catalog's tree.
    static func expectFeedEqualsCatalog(_ catalog: ArchiveCatalog, _ feed: CatalogFeed, sourceLocation: SourceLocation = #_sourceLocation) {
        let first = feed.take()
        let batches = first + feed.take()
        #expect(feed.take().isEmpty, sourceLocation: sourceLocation)
        let items = batches.flatMap(\.self)
        #expect(items == Array(catalog), sourceLocation: sourceLocation)
        #expect(Self.rows(items) == Self.rows(catalog), sourceLocation: sourceLocation)
        #expect(feed.entryCount == catalog.count, sourceLocation: sourceLocation)
        #expect(batches.dropLast().allSatisfy { $0.count == 1024 }, sourceLocation: sourceLocation)
        if case .completed? = feed.end {} else { Issue.record("ended \(String(describing: feed.end))", sourceLocation: sourceLocation) }
        var tree = ArchiveTree()
        for batch in batches {
            tree.append(batch)
        }
        #expect(ArchiveTreeTests.dump(tree) == ArchiveTreeTests.dump(ArchiveTree(catalog)), sourceLocation: sourceLocation)
    }

    @Test(arguments: ["a.tar", "a.zip"])
    func feedsEqualTheCatalog(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "CatalogFeed")
        defer { directory.remove() }
        let url = directory.url.appending(path: name)
        try Data(name.hasSuffix(".zip") ? ContentsLinkRegressionTests.zip(Self.members) : TarBuilder.tar(Self.members)).write(to: url)
        let (catalog, feed) = try await Self.fed(FilePath(url.path(percentEncoded: false)))
        #expect(catalog.count == 2600 && feed.expectedSize == nil)
        Self.expectFeedEqualsCatalog(catalog, feed)
    }

    /// A plain `.aar` states its size (the file's), an `.aea` its decoded total.
    @Test(
        .enabled(if: (try? TestData.file(set: "archive-coverage", name: "tree-raw.aar")) != nil, "run `Tools/test-data fetch archive-coverage`"),
        arguments: ["tree-raw.aar", "tree-lzfse-1m.aar", "tree-p0-lzma-1m.aea"]
    )
    func appleArchivesFeedTheirCatalogs(name: String) async throws {
        let url = try TestData.file(set: "archive-coverage", name: name)
        // The signed profile's signer, which it carries no certificate for.
        let signer = try String(contentsOf: TestData.file(set: "archive-coverage", name: "signing.pub.pem"), encoding: .utf8)
        let (catalog, feed) = try await Self.fed(FilePath(url.path(percentEncoded: false)), credentials: ArchiveCredentials(values: [.signingPublicKey: signer]))
        Self.expectFeedEqualsCatalog(catalog, feed)
        let fileSize = try #require(try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int)
        switch name {
        case "tree-raw.aar": #expect(feed.expectedSize == fileSize)
        case "tree-lzfse-1m.aar": #expect(feed.expectedSize == nil)
        default: #expect(try #require(feed.expectedSize) > fileSize)
        }
    }

    /// A walk that fails part way has fed the entries before the failure, and says it failed.
    @Test func failedWalksFeedWhatTheyRead() async throws {
        let directory = try TemporaryDirectory(prefix: "CatalogFeed")
        defer { directory.remove() }
        var damaged = TarBuilder.tar(Self.members)
        let url = directory.url.appending(path: "damaged.tar")
        // Member 1,500's header (each member is a header and one block of data) no longer matches its checksum.
        damaged[1500 * 1024 + 3] ^= 0x55
        try Data(damaged).write(to: url)
        let feed = CatalogFeed()
        do {
            let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
            defer { archive.close() }
            var options = ContentOptions()
            options.feed = feed
            let catalog = try await archive.catalog(options: options)
            Issue.record("a truncated tar catalogued \(catalog.count) entries")
        } catch {
            guard case .failed? = feed.end else {
                Issue.record("ended \(String(describing: feed.end))")
                return
            }
        }
        let items = feed.take().flatMap(\.self)
        #expect(items.count == 1500, "\(items.count)")
        // The same entries a whole walk records first.
        let complete = try await ArchiveTreeTests.catalog(Self.members)
        #expect(Self.rows(items) == Self.rows(complete.prefix(items.count)).map { $0 })
    }
}
