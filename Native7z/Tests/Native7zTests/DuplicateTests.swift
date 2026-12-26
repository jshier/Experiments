import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Native7z
import Testing

/// An archive's own duplicates: entries that are one item on the destination's volume (one name twice, names that
/// clean to one path, a case pair, an NFC/NFD pair, a directory twice, a file against a directory, links against
/// files), under each of Disk's policies, with the writers' order forced (`SevenZipExtractionOptions.beforeWrite`
/// delays the earlier file, the later, or a file ahead of both with one writer), not left to repetition. Each archive
/// is written two ways: a Copy folder per item (written from the mapping; links read at planning), and one solid
/// LZMA2 folder (decoded by the folder workers; links' targets captured later, their paths reserved in order).
enum Duplicates {
    enum Item {
        case file(String, String)
        case directory(String)
        case link(String, String)

        var entry: Crafted.Entry {
            switch self {
            case let .file(name, _): .file(name)
            case let .directory(name): .directory(name)
            case let .link(name, _): .link(name)
            }
        }

        var data: [UInt8]? {
            switch self {
            case let .file(_, contents), let .link(_, contents): Array(contents.utf8)
            case .directory: nil
            }
        }
    }

    enum Layout: CaseIterable, CustomTestStringConvertible {
        case stored, solid

        var testDescription: String { "\(self)" }
    }

    /// Which writer is held back.
    enum Ordering: CaseIterable, CustomTestStringConvertible {
        /// The earlier of the two colliding files is under way when the later is written (four writers).
        case earlierDelayed
        /// The later is under way while the earlier is written.
        case laterDelayed
        /// Both are queued behind a file ahead of them (one writer).
        case bothQueued

        var testDescription: String { "\(self)" }
    }

    /// The entry every archive starts with, held back for ``Ordering/bothQueued``.
    /// `variant`, another spelling of `name` in case or normalization, where the tests' disk takes the two for one item;
    /// `name` itself where it doesn't: entries that collide do so on every disk.
    static func same(_ variant: String, as name: String) -> String { TestDisk.current.spelling(variant, of: name) }

    static let blocker = Item.file("blocker.txt", "blocker")

    /// Decomposing names is Foundation's `fileSystemRepresentation`, a Mac's: elsewhere two spellings are two names.
    static var foundationDecomposes: Bool {
        #if canImport(Darwin)
        true
        #else
        false
        #endif
    }

    /// The archive of `items` after ``blocker``, laid out as `layout`, in `directory`.
    static func archive(_ items: [Item], layout: Layout, in directory: TemporaryDirectory) throws -> SevenZipArchive {
        let all = [blocker] + items
        let streams = all.compactMap(\.data)
        let folders: [Crafted.Folder] = switch layout {
        case .stored:
            streams.map { Crafted.Folder(packed: $0) }
        case .solid:
            [Crafted.Folder(
                method: [0x21], properties: [16], packed: Crafted.lzma2([streams.flatMap(\.self)]), size: UInt64(streams.reduce(0) { $0 + $1.count }),
                substreams: streams.map { UInt64($0.count) }, crcs: .some(streams.map { CRC32.checksum($0.span.bytes) })
            )]
        }
        return try Crafted.open(Crafted.archive(folders, all.map(\.entry)), named: "\(UUID().uuidString).7z", in: directory)
    }

    /// Options holding back the writer of the entry `ordering` names: `colliding` are the indices (in the items, after
    /// the blocker) of the earlier and later colliding files.
    static func options(_ policy: DuplicatePolicy, _ ordering: Ordering, colliding: (Int, Int) = (0, 1)) -> SevenZipExtractionOptions {
        var options = SevenZipExtractionOptions()
        options.disk.duplicates = policy
        options.disk.stopsOnFirstFailure = false
        let held = switch ordering {
        case .earlierDelayed: colliding.0 + 1
        case .laterDelayed: colliding.1 + 1
        case .bothQueued: 0
        }
        options.disk.writers = ordering == .bothQueued ? 1 : 4
        options.beforeWrite = { entry in
            if entry == held { try? await Task.sleep(for: .milliseconds(60)) }
        }
        return options
    }

    /// The items under `root` (`readdir` order; NFC and NFD names kept apart), less the blocker.
    static func listing(_ root: URL) throws -> [(path: String, item: TreeItem)] {
        try treePaths(under: root).filter { $0 != "blocker.txt" }.map { path in
            try (path, readItem(at: root.appending(path: path)))
        }
    }

    /// The listed item whose path is `path` as the volume compares names (case and normalization folded).
    static func item(_ path: String, in listing: [(path: String, item: TreeItem)]) -> TreeItem? {
        listing.first { $0.path.lowercased() == path.lowercased() }?.item
    }

    static func text(_ item: TreeItem?) -> String? {
        item?.contents.map { String(decoding: $0, as: UTF8.self) }
    }
}

@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(5))) struct DuplicateTests {
    static let policies: [DuplicatePolicy] = [.keepFirst, .keepLast, .fail]

    /// Two colliding files (one name twice, names that clean to one path, a case pair, an NFC/NFD pair, a pair in a
    /// subdirectory): the first stays (`.keepFirst`, `.fail`) or the last replaces it (`.keepLast`), whichever writer
    /// gets there first. (Names that cleaned to one path raced before, and case and normalization pairs still did.)
    @Test(arguments: policies, Duplicates.Ordering.allCases)
    func collidingFiles(_ policy: DuplicatePolicy, _ ordering: Duplicates.Ordering) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let pairs: [(String, String, String)] = [
            ("same", "x.txt", "x.txt"), ("dot", "a.txt", "./a.txt"), ("slashes", "d/a.txt", "d//a.txt"), ("case", "Readme.txt", Duplicates.same("README.txt", as: "Readme.txt")),
            ("normalization", "caf\u{E9}.txt", Duplicates.same("cafe\u{301}.txt", as: "caf\u{E9}.txt")), ("nested", "d/Name", Duplicates.same("d/NAME", as: "d/Name")),
        ]
        for layout in Duplicates.Layout.allCases {
            for (label, first, second) in pairs {
                let archive = try Duplicates.archive([.file(first, "first, the longer one"), .file(second, "second")], layout: layout, in: directory)
                let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "\(label)-\(layout)", options: Duplicates.options(policy, ordering))
                let listing = try Duplicates.listing(root).filter { $0.item.kind == .file }
                #expect(listing.count == 1, "\(label), \(layout): \(listing.map(\.path))")
                let expected = policy == .keepLast ? "second" : "first, the longer one"
                #expect(Duplicates.text(listing.first?.item) == expected, "\(label), \(layout)")
                #expect(summary.report.duplicatesDropped == (policy == .fail ? 0 : 1), "\(label), \(layout)")
                if policy == .fail {
                    #expect(summary.failures.count == 1 && summary.failures.first?.entry.index == 2, "\(label), \(layout): \(summary.failures)")
                    if case .disk(.exists) = summary.failures.first?.error {} else { Issue.record("\(label), \(layout): \(summary.failures)") }
                } else {
                    #expect(summary.failures.isEmpty, "\(label), \(layout): \(summary.failures)")
                }
            }
        }
    }

    /// A directory listed twice (two spellings) merges, whatever the policy; a file and a directory of one folded name,
    /// in either order: the first stays, the later is dropped (`.keepFirst`) or fails without stopping (`7zz x -y`
    /// replaced an empty directory with the file: Disk never does).
    @Test(arguments: policies)
    func directoriesMergeAndNeverReplaceFiles(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let options = Duplicates.options(policy, .earlierDelayed)
        for layout in Duplicates.Layout.allCases {
            let docs = Duplicates.same("docs", as: "Docs")
            let merged = try Duplicates.archive([.directory("Docs"), .file("Docs/a.txt", "a"), .directory(docs), .file("\(docs)/b.txt", "b")], layout: layout, in: directory)
            let (mergedSummary, mergedRoot) = try await Fixtures.extract(merged, into: directory, name: "merged-\(layout)", options: options)
            let merging = try Duplicates.listing(mergedRoot)
            #expect(merging.count(where: { $0.item.kind == .directory }) == 1, "\(layout): \(merging.map(\.path))")
            #expect(Duplicates.text(Duplicates.item("docs/a.txt", in: merging)) == "a" && Duplicates.text(Duplicates.item("docs/b.txt", in: merging)) == "b")
            #expect(mergedSummary.failures.isEmpty && mergedSummary.report.duplicatesDropped == 0, "\(layout): \(mergedSummary.failures)")

            let upper = Duplicates.same("DATA", as: "data")
            let fileFirst = try Duplicates.archive([.file("data", "file"), .file("\(upper)/x.txt", "beneath")], layout: layout, in: directory)
            let (fileSummary, fileRoot) = try await Fixtures.extract(fileFirst, into: directory, name: "file-first-\(layout)", options: options)
            let fileListing = try Duplicates.listing(fileRoot)
            #expect(fileListing.count == 1 && Duplicates.text(Duplicates.item("data", in: fileListing)) == "file", "\(layout): \(fileListing.map(\.path))")
            #expect(fileSummary.report.duplicatesDropped == (policy == .keepFirst ? 1 : 0))
            #expect(fileSummary.failures.map(\.entry.path) == (policy == .keepFirst ? [] : ["\(upper)/x.txt"]), "\(layout): \(fileSummary.failures)")

            // `e.7z`'s order (7-Zip lists a directory before the files): the directory, its file, then the colliding file.
            let lower = Duplicates.same("data", as: "DATA")
            let directoryFirst = try Duplicates.archive([.directory("DATA"), .file("DATA/x.txt", "beneath"), .file(lower, "file")], layout: layout, in: directory)
            let (directorySummary, directoryRoot) = try await Fixtures.extract(directoryFirst, into: directory, name: "directory-first-\(layout)", options: options)
            let directoryListing = try Duplicates.listing(directoryRoot)
            #expect(Duplicates.item("data", in: directoryListing)?.kind == .directory, "\(layout): \(directoryListing.map(\.path))")
            #expect(Duplicates.text(Duplicates.item("data/x.txt", in: directoryListing)) == "beneath")
            #expect(directorySummary.report.duplicatesDropped == (policy == .keepFirst ? 1 : 0))
            #expect(directorySummary.failures.map(\.entry.path) == (policy == .keepFirst ? [] : [lower]), "\(layout): \(directorySummary.failures)")
        }
    }

    /// Links are planned in archive order (they were planned after every file, and a solid folder's after its
    /// decoding): a link then a file, a file then a link, and a link with an entry beneath it, as any two entries. A
    /// solid folder's link reserves its path in order and gets its target once the folder is decoded.
    @Test(arguments: policies, Duplicates.Ordering.allCases)
    func linksTakeTheirPlaceInOrder(_ policy: DuplicatePolicy, _ ordering: Duplicates.Ordering) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let options = Duplicates.options(policy, ordering)
        for layout in Duplicates.Layout.allCases {
            let linkFirst = try Duplicates.archive([.link("l", "somewhere"), .file(Duplicates.same("L", as: "l"), "file")], layout: layout, in: directory)
            let (linkSummary, linkRoot) = try await Fixtures.extract(linkFirst, into: directory, name: "link-first-\(layout)", options: options)
            let linkListing = try Duplicates.listing(linkRoot)
            #expect(linkListing.count == 1, "\(layout): \(linkListing.map(\.path))")
            if policy == .keepLast {
                #expect(Duplicates.text(linkListing.first?.item) == "file", "\(layout): \(linkListing.map(\.item))")
            } else {
                #expect(linkListing.first?.item.linkTarget == "somewhere", "\(layout): \(linkListing.map(\.item))")
            }
            #expect(linkSummary.failures.count == (policy == .fail ? 1 : 0), "\(layout): \(linkSummary.failures)")

            let fileFirst = try Duplicates.archive([.file("f", "file"), .link(Duplicates.same("F", as: "f"), "somewhere")], layout: layout, in: directory)
            let (fileSummary, fileRoot) = try await Fixtures.extract(fileFirst, into: directory, name: "file-first-\(layout)", options: options)
            let fileListing = try Duplicates.listing(fileRoot)
            #expect(fileListing.count == 1, "\(layout): \(fileListing.map(\.path))")
            if policy == .keepLast {
                #expect(fileListing.first?.item.linkTarget == "somewhere", "\(layout): \(fileListing.map(\.item))")
            } else {
                #expect(Duplicates.text(fileListing.first?.item) == "file", "\(layout): \(fileListing.map(\.item))")
            }
            #expect(fileSummary.failures.count == (policy == .fail ? 1 : 0), "\(layout): \(fileSummary.failures)")

            // Nothing is written through the link, whichever stays.
            let beneath = try Duplicates.archive([.link("d", outside.path(percentEncoded: false)), .file("d/x", "beneath")], layout: layout, in: directory)
            let (beneathSummary, beneathRoot) = try await Fixtures.extract(beneath, into: directory, name: "beneath-\(layout)", options: options)
            let beneathListing = try Duplicates.listing(beneathRoot)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path(percentEncoded: false)).isEmpty, "\(layout): written through a link")
            if policy == .keepLast {
                #expect(Duplicates.item("d", in: beneathListing)?.kind == .directory && Duplicates.text(Duplicates.item("d/x", in: beneathListing)) == "beneath")
            } else {
                #expect(beneathListing.count == 1 && Duplicates.item("d", in: beneathListing)?.kind == .symbolicLink, "\(layout): \(beneathListing.map(\.path))")
            }
            #expect(beneathSummary.failures.count == (policy == .fail ? 1 : 0), "\(layout): \(beneathSummary.failures)")
        }
    }

    /// A solid folder's link whose target fails its CRC: one failure (its own, not also Disk's for a reservation left
    /// without a target), and nothing at its path.
    @Test func aReservedLinkThatFailsIsOneFailure() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let blocker = Array("blocker".utf8)
        let blockerCRC = CRC32.checksum(blocker.span.bytes)
        let folder = Crafted.Folder(
            method: [0x21], properties: [16], packed: Crafted.lzma2([blocker + Array("target".utf8)]), size: 13, substreams: [7, 6],
            crcs: [blockerCRC, 0x1234_5678]
        )
        let archive = try Crafted.open(Crafted.archive([folder], [.file("blocker.txt"), .link("l")]), named: "bad-link.7z", in: directory)
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let (summary, root) = try await Fixtures.extract(archive, into: directory, options: options)
        #expect(summary.failures.count == 1, "\(summary.failures)")
        if case .crcMismatch = summary.failures.first?.error {} else { Issue.record("\(summary.failures)") }
        #expect(try Duplicates.listing(root).isEmpty)
    }

    /// Dropped and replaced entries count as done: the progress reaches its totals.
    @Test(arguments: policies, Duplicates.Layout.allCases)
    func progressReachesItsTotals(_ policy: DuplicatePolicy, _ layout: Duplicates.Layout) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let archive = try Duplicates.archive(
            [.file("a", "1"), .file("A", "22"), .directory("d"), .directory("D"), .file("d/x", "333"), .link("l", "a"), .file("L", "4444")],
            layout: layout, in: directory
        )
        var options = Duplicates.options(policy, .earlierDelayed)
        let progress = ExtractionProgress()
        options.disk.progress = progress
        _ = try await Fixtures.extract(archive, into: directory, options: options)
        #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(progress.read())")
        #expect(progress.expectedEntries == 8)
    }

    /// `.fail` with `stopsOnFirstFailure`: everything else is extracted, then the duplicate is thrown.
    @Test func failingDuplicatesThrowAfterEverythingElse() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let second = Duplicates.same("X", as: "x")
        let archive = try Duplicates.archive([.file("x", "first"), .file(second, "second"), .file("y", "after")], layout: .stored, in: directory)
        var options = SevenZipExtractionOptions()
        options.disk.duplicates = .fail
        await #expect(throws: SevenZipError.disk(.exists(second))) { _ = try await Fixtures.extract(archive, into: directory, options: options) }
        let listing = try Duplicates.listing(directory.path("out"))
        #expect(Duplicates.text(Duplicates.item("x", in: listing)) == "first" && Duplicates.text(Duplicates.item("y", in: listing)) == "after")
    }

    /// The default is `7zz x -y`'s: the later entry wins.
    @Test func theLaterWinsByDefault() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        let archive = try Duplicates.archive([.file("x", "first"), .file("x", "second")], layout: .stored, in: directory)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(try String(contentsOf: root.appending(path: "x"), encoding: .utf8) == "second" && summary.report.duplicatesDropped == 1)
    }

    /// The top-level names as Archive Utility counts a 7z's: decomposed, so an NFC and an NFD spelling of one folder
    /// are one name (Disk counted them as stored: two); a case pair stays two.
    @Test func topLevelNamesAreCountedDecomposed() async throws {
        let onePath = Duplicates.foundationDecomposes
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        func names(_ items: [(Crafted.Entry, String)]) async throws -> TopLevelNames {
            let archive = try Crafted.open(Crafted.stored(items), named: "\(UUID().uuidString).7z", in: directory)
            return try await Fixtures.extract(archive, into: directory, name: UUID().uuidString).0.report.topLevelNames
        }
        let normalization = try await names([(.file("caf\u{E9}/a"), "a"), (.file("cafe\u{301}/b"), "b")])
        #expect(normalization.isSingle == onePath)
        if onePath { #expect(normalization.first == Array("cafe\u{301}".utf8)) }
        let ascii = try await names([(.file("folder/a"), "a"), (.file("folder/b"), "b")])
        #expect(ascii.isSingle && ascii.first == Array("folder".utf8))
        #expect(try await !names([(.file("Folder/a"), "a"), (.file("folder/b"), "b")]).isSingle)
        #expect(try await !names([(.file("one"), "a"), (.file("two"), "b")]).isSingle)
    }

    /// With components stripped (`options.disk.strippedComponents`), the names are counted after stripping; an entry
    /// with none left is neither counted nor made.
    @Test func topLevelNamesAreCountedAfterStripping() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zDuplicates")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.disk.strippedComponents = 2
        let items: [(Crafted.Entry, String)] = [(.file("a/short"), "s"), (.file("a/b/c/x"), "x"), (.file("a/b/c/y"), "y")]
        let archive = try Crafted.open(Crafted.stored(items), named: "strip.7z", in: directory)
        let (summary, root) = try await Fixtures.extract(archive, into: directory, options: options)
        #expect(summary.report.topLevelNames.isSingle && summary.report.topLevelNames.first == Array("c".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) == ["c"])
        #expect(summary.report.files == 2 && summary.failures.isEmpty)
    }
}
