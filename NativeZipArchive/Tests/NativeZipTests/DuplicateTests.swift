import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeZip
import Testing

/// An archive's own duplicates: entries that are one item on the destination's volume (one name twice, a case pair,
/// an NFC/NFD pair, a directory twice, a file against a directory, links against files), under each of Disk's
/// policies, with the writers' order forced (`ZipExtractionOptions.beforeWrite` delays the earlier file, the later, or
/// a file ahead of both with one writer), not left to repetition. Archives are written byte by byte
/// (`HostileSizeTests.archive`): `zip` can't store two names this volume folds together.
enum Duplicates {
    enum Item {
        case file(String, String)
        case directory(String)
        case link(String, String)

        var entry: HostileSizeTests.Entry {
            switch self {
            case let .file(name, contents): HostileSizeTests.Entry(name: name, data: Array(contents.utf8))
            case let .directory(name): HostileSizeTests.Entry(name: name.hasSuffix("/") ? name : name + "/", data: [], mode: 0o040755)
            case let .link(name, target): HostileSizeTests.Entry(name: name, data: Array(target.utf8), mode: 0o120755)
            }
        }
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

    /// The archive of `items` after ``blocker``, in `directory`.
    static func archive(_ items: [Item], in directory: TemporaryDirectory) throws -> ZipArchive {
        try ZipArchive(url: HostileSizeTests.archive(([blocker] + items).map(\.entry), in: directory.url))
    }

    /// Options holding back the writer of the entry `ordering` names: `colliding` are the indices (in `items`, after
    /// the blocker) of the earlier and later colliding files.
    static func options(_ ordering: Ordering, colliding: (Int, Int)) -> ZipExtractionOptions {
        var options = ZipExtractionOptions()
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

    /// Extracts `archive` into `root` with one extractor (failures collected), under `policy`.
    @concurrent
    static func extract(
        _ archive: ZipArchive, to root: URL, policy: DuplicatePolicy, options: ZipExtractionOptions, observer: ZipExtractionObserver = .init()
    ) async throws -> ZipExtractionSummary {
        var disk = options.disk
        disk.stopsOnFirstFailure = false
        disk.duplicates = policy
        return try await ZipExtractor.extract(into: FilePath(root.path(percentEncoded: false)), disk: disk) { extractor async throws(ZipError) in
            try await extractor.add(archive, options: options, observer: observer)
        }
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

@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct DuplicateTests {
    static let policies: [DuplicatePolicy] = [.keepFirst, .keepLast, .fail]

    /// The five measured cases as two colliding files: the first stays (`.keepFirst`, `.fail`) or the last replaces it
    /// (`.keepLast`), whichever writer gets there first.
    @Test(arguments: policies, Duplicates.Ordering.allCases)
    func collidingFiles(_ policy: DuplicatePolicy, _ ordering: Duplicates.Ordering) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let pairs: [(String, String, String)] = [
            ("same", "x.txt", "x.txt"), ("case", "Readme.txt", Duplicates.same("README.txt", as: "Readme.txt")), ("normalization", "caf\u{E9}.txt", Duplicates.same("cafe\u{301}.txt", as: "caf\u{E9}.txt")),
            ("nested", "d/Name", Duplicates.same("d/NAME", as: "d/Name")),
        ]
        for (label, first, second) in pairs {
            let archive = try Duplicates.archive([.file(first, "first, the longer one"), .file(second, "second")], in: directory)
            let root = directory.path("\(label)-out")
            let summary = try await Duplicates.extract(archive, to: root, policy: policy, options: Duplicates.options(ordering, colliding: (0, 1)))
            let listing = try Duplicates.listing(root).filter { $0.item.kind == .file }
            #expect(listing.count == 1, "\(label): \(listing.map(\.path))")
            let expected = policy == .keepLast ? "second" : "first, the longer one"
            #expect(Duplicates.text(listing.first?.item) == expected, "\(label)")
            #expect(summary.report.duplicatesDropped == (policy == .fail ? 0 : 1), "\(label)")
            if policy == .fail {
                #expect(summary.failures.count == 1 && summary.failures.first?.entry.path == second, "\(label): \(summary.failures)")
                if case .disk(.exists) = summary.failures.first?.error {} else { Issue.record("\(label): \(summary.failures)") }
            } else {
                #expect(summary.failures.isEmpty, "\(label): \(summary.failures)")
            }
        }
    }

    /// A directory listed twice (two spellings) merges, whatever the policy; a file and a directory of one folded name,
    /// in either order: the first stays, the later is dropped (`.keepFirst`) or fails without stopping.
    @Test(arguments: policies)
    func directoriesMergeAndNeverReplaceFiles(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let options = Duplicates.options(.earlierDelayed, colliding: (0, 1))

        let docs = Duplicates.same("docs", as: "Docs")
        let merged = try Duplicates.archive([.directory("Docs"), .file("Docs/a.txt", "a"), .directory(docs), .file("\(docs)/b.txt", "b")], in: directory)
        let mergedSummary = try await Duplicates.extract(merged, to: directory.path("merged"), policy: policy, options: options)
        let merging = try Duplicates.listing(directory.path("merged"))
        #expect(merging.count(where: { $0.item.kind == .directory }) == 1, "\(merging.map(\.path))")
        #expect(Duplicates.text(Duplicates.item("docs/a.txt", in: merging)) == "a" && Duplicates.text(Duplicates.item("docs/b.txt", in: merging)) == "b")
        #expect(mergedSummary.failures.isEmpty && mergedSummary.report.duplicatesDropped == 0, "\(mergedSummary.failures)")

        let upper = Duplicates.same("DATA", as: "data")
        let fileFirst = try Duplicates.archive([.file("data", "file"), .file("\(upper)/x.txt", "beneath")], in: directory)
        let fileSummary = try await Duplicates.extract(fileFirst, to: directory.path("file-first"), policy: policy, options: options)
        let fileListing = try Duplicates.listing(directory.path("file-first"))
        #expect(fileListing.count == 1 && Duplicates.text(Duplicates.item("data", in: fileListing)) == "file", "\(fileListing.map(\.path))")
        #expect(fileSummary.report.duplicatesDropped == (policy == .keepFirst ? 1 : 0))
        #expect(fileSummary.failures.map(\.entry.path) == (policy == .keepFirst ? [] : ["\(upper)/x.txt"]), "\(fileSummary.failures)")

        let lower = Duplicates.same("data", as: "DATA")
        let directoryFirst = try Duplicates.archive([.directory("DATA"), .file("DATA/x.txt", "beneath"), .file(lower, "file")], in: directory)
        let directorySummary = try await Duplicates.extract(directoryFirst, to: directory.path("directory-first"), policy: policy, options: options)
        let directoryListing = try Duplicates.listing(directory.path("directory-first"))
        #expect(Duplicates.item("data", in: directoryListing)?.kind == .directory, "\(directoryListing.map(\.path))")
        #expect(Duplicates.text(Duplicates.item("data/x.txt", in: directoryListing)) == "beneath")
        #expect(directorySummary.report.duplicatesDropped == (policy == .keepFirst ? 1 : 0))
        #expect(directorySummary.failures.map(\.entry.path) == (policy == .keepFirst ? [] : [lower]), "\(directorySummary.failures)")
    }

    /// Links are planned in archive order (they were planned after every file): a link then a file, a file then a
    /// link, and a link with an entry beneath it, as any two entries.
    @Test(arguments: policies, Duplicates.Ordering.allCases)
    func linksTakeTheirPlaceInOrder(_ policy: DuplicatePolicy, _ ordering: Duplicates.Ordering) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let options = Duplicates.options(ordering, colliding: (0, 1))

        let linkFirst = try Duplicates.archive([.link("l", "somewhere"), .file(Duplicates.same("L", as: "l"), "file")], in: directory)
        let linkSummary = try await Duplicates.extract(linkFirst, to: directory.path("link-first"), policy: policy, options: options)
        let linkListing = try Duplicates.listing(directory.path("link-first"))
        #expect(linkListing.count == 1, "\(linkListing.map(\.path))")
        if policy == .keepLast {
            #expect(Duplicates.text(linkListing.first?.item) == "file", "\(linkListing.map(\.item))")
        } else {
            #expect(linkListing.first?.item.linkTarget == "somewhere", "\(linkListing.map(\.item))")
        }
        #expect(linkSummary.failures.count == (policy == .fail ? 1 : 0), "\(linkSummary.failures)")

        let fileFirst = try Duplicates.archive([.file("f", "file"), .link(Duplicates.same("F", as: "f"), "somewhere")], in: directory)
        let fileSummary = try await Duplicates.extract(fileFirst, to: directory.path("file-first"), policy: policy, options: options)
        let fileListing = try Duplicates.listing(directory.path("file-first"))
        #expect(fileListing.count == 1, "\(fileListing.map(\.path))")
        if policy == .keepLast {
            #expect(fileListing.first?.item.linkTarget == "somewhere", "\(fileListing.map(\.item))")
        } else {
            #expect(Duplicates.text(fileListing.first?.item) == "file", "\(fileListing.map(\.item))")
        }
        #expect(fileSummary.failures.count == (policy == .fail ? 1 : 0), "\(fileSummary.failures)")

        // Nothing is written through the link, whichever stays.
        let beneath = try Duplicates.archive([.link("d", outside.path(percentEncoded: false)), .file("d/x", "beneath")], in: directory)
        let beneathSummary = try await Duplicates.extract(beneath, to: directory.path("beneath"), policy: policy, options: options)
        let beneathListing = try Duplicates.listing(directory.path("beneath"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path(percentEncoded: false)).isEmpty, "written through a link")
        if policy == .keepLast {
            #expect(Duplicates.item("d", in: beneathListing)?.kind == .directory && Duplicates.text(Duplicates.item("d/x", in: beneathListing)) == "beneath")
        } else {
            #expect(beneathListing.count == 1 && Duplicates.item("d", in: beneathListing)?.kind == .symbolicLink, "\(beneathListing.map(\.path))")
        }
        #expect(beneathSummary.failures.count == (policy == .fail ? 1 : 0), "\(beneathSummary.failures)")
    }

    /// NFC and NFD spellings of one name, many times over: NativeZip's own claims compared such names equal but hashed
    /// them apart, and a dictionary of them trapped ("Duplicate keys of type 'ClaimKey'", 9 runs in 60). Under every
    /// policy and every overwrite policy that looked at them.
    @Test(arguments: policies)
    func normalizationPairsDontTrap(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        var items: [Duplicates.Item] = []
        for index in 0..<200 {
            items.append(.file("caf\u{E9}-\(index).txt", "composed"))
            items.append(.file(Duplicates.same("cafe\u{301}-\(index).txt", as: "caf\u{E9}-\(index).txt"), "decomposed"))
        }
        let archive = try Duplicates.archive(items, in: directory)
        for overwrite in [OverwritePolicy.always, .never, .ask] {
            var options = ZipExtractionOptions()
            options.overwrite = overwrite
            let observer = ZipExtractionObserver(shouldOverwrite: { _, _ in true })
            let root = directory.path("out-\(overwrite)")
            let summary = try await Duplicates.extract(archive, to: root, policy: policy, options: options, observer: observer)
            let listing = try Duplicates.listing(root)
            #expect(listing.count == 200, "\(overwrite)")
            let replaced = policy == .keepLast && overwrite != .never
            #expect(listing.allSatisfy { Duplicates.text($0.item) == (replaced ? "decomposed" : "composed") }, "\(overwrite)")
            #expect(summary.failures.count == (policy == .fail ? 200 : 0), "\(overwrite)")
        }
    }

    /// `-n`, the prompt, `-f`, and `-u` decide an archive's own duplicates from the plan (`Planner.claim(at:)`), not
    /// from whichever writer got there first: with the earlier file held back, the disk has nothing yet.
    @Test(arguments: Duplicates.Ordering.allCases)
    func overwriteAndUpdateDecideFromThePlan(_ ordering: Duplicates.Ordering) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        // 2020-01-01 00:00 and 2021-01-01 00:00 (MS-DOS dates).
        var older = Duplicates.Item.file("x.txt", "older").entry
        older.dosDate = (40 << 9) | (1 << 5) | 1
        let later = Duplicates.same("X.txt", as: "x.txt")
        var newer = Duplicates.Item.file(later, "newer").entry
        newer.dosDate = (41 << 9) | (1 << 5) | 1
        let archive = try ZipArchive(url: HostileSizeTests.archive([Duplicates.blocker.entry, older, newer], in: directory.url))
        let reversed = try ZipArchive(url: HostileSizeTests.archive([Duplicates.blocker.entry, newer, older], in: directory.url))

        func run(_ archive: ZipArchive, _ name: String, overwrite: OverwritePolicy = .always, update: UpdateMode = .all, answer: Bool = false) async throws -> (String?, [String], ZipExtractionSummary) {
            var options = Duplicates.options(ordering, colliding: (0, 1))
            options.overwrite = overwrite
            options.update = update
            var skipped: [String] = []
            var asked: [String] = []
            let observer = ZipExtractionObserver(
                onEvent: { if case let .skipped(entry, _) = $0 { skipped.append(entry.path) } },
                shouldOverwrite: { entry, _ in
                    asked.append(entry.path)
                    return answer
                }
            )
            let root = directory.path(name)
            let summary = try await Duplicates.extract(archive, to: root, policy: .keepLast, options: options, observer: observer)
            let listing = try Duplicates.listing(root)
            #expect(listing.count == 1, "\(name): \(listing.map(\.path))")
            #expect(asked == (overwrite == .ask ? [later] : []), "\(name): \(asked)")
            return (Duplicates.text(listing.first?.item), skipped, summary)
        }

        // `-n`: the first stays, the later is skipped (an event, not a dropped duplicate).
        let never = try await run(archive, "never", overwrite: .never)
        #expect(never.0 == "older" && never.1 == [later] && never.2.report.duplicatesDropped == 0)
        // The prompt, answered each way.
        let yes = try await run(archive, "ask-yes", overwrite: .ask, answer: true)
        #expect(yes.0 == "newer" && yes.1.isEmpty && yes.2.report.duplicatesDropped == 1)
        let no = try await run(archive, "ask-no", overwrite: .ask, answer: false)
        #expect(no.0 == "older" && no.1 == [later])
        // `-u` and `-f`: the later replaces the earlier only when it's newer.
        let update = try await run(archive, "update", update: .update)
        #expect(update.0 == "newer" && update.1.isEmpty)
        let updateOlder = try await run(reversed, "update-older", update: .update)
        #expect(updateOlder.0 == "newer" && updateOlder.1 == ["x.txt"])
        // `-f` extracts nothing that isn't there: the first isn't, so neither is the second (as `unzip -f`).
        var options = ZipExtractionOptions()
        options.update = .freshen
        let freshened = directory.path("freshen")
        _ = try await Duplicates.extract(archive, to: freshened, policy: .keepLast, options: options)
        #expect(try Duplicates.listing(freshened).isEmpty)
    }

    /// Dropped and replaced entries count as done: the progress reaches its totals.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func progressReachesItsTotals(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let archive = try Duplicates.archive(
            [.file("a", "1"), .file("A", "22"), .directory("d"), .directory("D"), .file("d/x", "333"), .link("l", "a"), .file("L", "4444")],
            in: directory
        )
        var options = Duplicates.options(.earlierDelayed, colliding: (0, 1))
        let progress = ExtractionProgress()
        options.disk.progress = progress
        _ = try await Duplicates.extract(archive, to: directory.path("out"), policy: policy, options: options)
        #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(progress.read())")
        #expect(progress.expectedEntries == 8)
    }

    /// `.fail` with `stopsOnFirstFailure` (``ZipArchive/extract(_:to:options:observer:)``): everything else is
    /// extracted, then the duplicate is thrown.
    @Test func failingDuplicatesThrowAfterEverythingElse() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let second = Duplicates.same("X", as: "x")
        let archive = try Duplicates.archive([.file("x", "first"), .file(second, "second"), .file("y", "after")], in: directory)
        var options = ZipExtractionOptions()
        options.disk.duplicates = .fail
        let root = directory.path("out")
        await #expect(throws: ZipError.disk(.exists(second))) { _ = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options) }
        let listing = try Duplicates.listing(root)
        #expect(Duplicates.text(Duplicates.item("x", in: listing)) == "first" && Duplicates.text(Duplicates.item("y", in: listing)) == "after")
    }

    /// The top-level names as Archive Utility counts a zip's: decomposed (`decomposesNames`), so an NFC and an NFD
    /// spelling of one folder are one name; without it, as stored.
    @Test func topLevelNamesAreCountedDecomposed() async throws {
        let onePath = Duplicates.foundationDecomposes
        let directory = try TemporaryDirectory(prefix: "NativeZipDuplicates")
        defer { directory.remove() }
        let archive = try ZipArchive(url: HostileSizeTests.archive(
            [Duplicates.Item.file("caf\u{E9}/a", "a").entry, Duplicates.Item.file("cafe\u{301}/b", "b").entry], in: directory.url
        ))
        for decomposes in [true, false] {
            var options = ZipExtractionOptions()
            options.decomposesNames = decomposes
            let root = directory.path("out-\(decomposes)")
            let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
            #expect(summary.report.topLevelNames.isSingle == (decomposes && onePath), "\(decomposes)")
            if decomposes && onePath { #expect(summary.report.topLevelNames.first == Array("cafe\u{301}".utf8)) }
        }
    }
}
