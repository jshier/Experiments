import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// The contents API's shape: names, the catalog, selection, and reads into a sink (ZIP, the first format behind it).
@Suite(.diskLifetimes) struct ContentsTests {
    /// What a sink was given, as lines.
    struct Log: ContentSink {
        var lines: [String] = []
        var skipping: Set<String> = []
        var stopAfter: String?

        mutating func begin(_ item: ArchiveItem) -> ContentFlow {
            lines.append("begin \(item.path)")
            return skipping.contains(item.path.description) ? .skipEntry : .continue
        }

        mutating func piece(_ piece: RawSpan) -> ContentFlow {
            var bytes: [UInt8] = []
            bytes.append(copying: piece)
            lines.append("piece \(String(decoding: bytes, as: UTF8.self))")
            return .continue
        }

        mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
            lines.append("end \(verification)")
            return item.path.description == stopAfter ? .stop : .continue
        }
    }

    /// `d/` with `a.txt`, `b.txt`, and `link` (to `a.txt`), zipped with links kept.
    private static func archive(in directory: TemporaryDirectory, name: String = "T.zip", only: [String] = ["d"]) throws -> FilePath {
        let source = directory.url.appending(path: "source-\(name)")
        try FileManager.default.createDirectory(at: source.appending(path: "d"), withIntermediateDirectories: true)
        try Data("hello world, this is inside\n".utf8).write(to: source.appending(path: "d/a.txt"))
        try Data("second".utf8).write(to: source.appending(path: "d/b.txt"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "d/link").path, withDestinationPath: "a.txt")
        let archive = directory.url.appending(path: name)
        try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-r", "-y", archive.path] + only, in: source)
        return FilePath(archive.path)
    }

    @Test func namesAreNormalized() {
        #expect(ArchivePath("./a/b/") == ArchivePath("a/b"))
        #expect(ArchivePath("//a") == ArchivePath("a"))
        #expect(ArchivePath("././a") == ArchivePath("a"))
        #expect(ArchivePath("a/b/c").parent == ArchivePath("a/b"))
        #expect(ArchivePath("a").parent == nil)
        #expect(ArchivePath("a") < ArchivePath("ab"))
        #expect(ArchivePath("") == ArchivePath("/"))
        #expect(Set([ArchivePath("x/y"), ArchivePath("./x/y")]).count == 1)
    }

    /// Names handed out while the catalog grows stay valid and aren't copied (a shared `[UInt8]` arena was copied
    /// whole by every append: quadratic).
    @Test(.timeLimit(.minutes(1))) func keptNamesSurviveAppends() {
        var catalog = ArchiveCatalog()
        var kept: [ArchivePath] = []
        for index in 0..<50_000 {
            catalog.append(
                name: Array("dir/name-\(index)".utf8), kind: .file, size: index, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: index % 7 == 0 ? Array("target-\(index)".utf8) : nil, isEncrypted: false,
                location: ArchiveItem.Location(primary: index)
            )
            kept.append(catalog[index].path)
        }
        #expect(kept[0].description == "dir/name-0")
        #expect(kept[49_999].description == "dir/name-49999")
        #expect(catalog[49].linkTarget?.description == "target-49")
        #expect(catalog[50].linkTarget == nil)
        #expect(catalog[1234].size == 1234)
    }

    @Test func selectionScopesAndNormalizationForms() {
        let entries = EntrySelection(["d", "./caf\u{E9}"])
        #expect(entries.matches(ArchivePath("d")))
        #expect(!entries.matches(ArchivePath("d/a")))
        #expect(entries.matches(ArchivePath("cafe\u{301}")))
        let subtrees = EntrySelection(["d"], scope: .subtrees)
        #expect(subtrees.matches(ArchivePath("d/a/b")))
        #expect(!subtrees.matches(ArchivePath("dd/a")))
        #expect(EntrySelection.all.matches(ArchivePath("anything")))
    }

    @Test(.systemTools("zip")) func catalogHoldsEntriesAndLinkTargets() async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsTests")
        defer { directory.remove() }
        let archive = try Archive.open(Self.archive(in: directory))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let byName = Dictionary(uniqueKeysWithValues: catalog.map { ($0.path.description, $0) })
        #expect(byName["d"]?.kind == .directory)
        #expect(byName["d/a.txt"]?.size == 28)
        #expect(byName["d/link"]?.kind == .symbolicLink)
        #expect(byName["d/link"]?.linkTarget == ArchivePath("a.txt"))
        #expect(catalog.firstIndex(of: ArchivePath("./d/b.txt")) == byName["d/b.txt"]?.index)
    }

    @Test(.systemTools("zip")) func readsSkipsStopsAndReportsUnmatched() async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsTests")
        defer { directory.remove() }
        let archive = try Archive.open(Self.archive(in: directory))
        defer { archive.close() }
        var log = Log(skipping: ["d/b.txt"])
        let result = try await archive.read(
            ContentRequest(.selection(EntrySelection(["d/a.txt", "d/b.txt", "missing"]))), into: &log
        )
        #expect(result.unmatched.map(\.selector) == [ArchivePath("missing")])
        #expect(result.catalog != nil)
        #expect(!result.stoppedEarly)
        #expect(log.lines.contains("piece hello world, this is inside\n"))
        #expect(log.lines.contains("end unchecked(NativeArchives.Verification.UncheckedReason.skipped)"))
        #expect(!log.lines.contains("piece second"))

        var stopping = Log(stopAfter: log.lines.first.map { String($0.dropFirst("begin ".count)) })
        let stopped = try await archive.read(ContentRequest(.selection(EntrySelection(["d/a.txt", "d/b.txt"]))), into: &stopping)
        #expect(stopped.stoppedEarly)
        #expect(stopping.lines.count(where: { $0.hasPrefix("begin") }) == 1)
    }

    @Test(.systemTools("zip")) func rangesAreClampedAndCheckedOnlyWhenWhole() async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsTests")
        defer { directory.remove() }
        let archive = try Archive.open(Self.archive(in: directory))
        defer { archive.close() }
        let path = ArchivePath("d/a.txt")
        #expect(try await archive.contents(of: path, range: 6..<11) == Array("world".utf8))
        #expect(try await archive.contents(of: path, range: 21..<1000) == Array("inside\n".utf8))
        #expect(try await archive.contents(of: path, range: 1000..<1001) == [])
        var log = Log()
        try await archive.read(ContentRequest(.selection(EntrySelection(["d/a.txt"])), range: 0..<5), into: &log)
        // A small entry comes in one piece: decoded whole, so checked even though only part was given.
        #expect(log.lines == ["begin d/a.txt", "piece hello", "end checked"])
        var whole = Log()
        try await archive.read(ContentRequest(.selection(EntrySelection(["d/a.txt"])), range: 20..<28), into: &whole)
        #expect(whole.lines.last == "end checked")
    }

    @Test(.systemTools("zip")) func foreignItemsAndMissingEntriesAreRefused() async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsTests")
        defer { directory.remove() }
        let archive = try Archive.open(Self.archive(in: directory))
        let other = try Archive.open(Self.archive(in: directory, name: "O.zip", only: ["d/a.txt"]))
        defer {
            archive.close()
            other.close()
        }
        let otherCatalog = try await other.catalog()
        var log = Log()
        await #expect(throws: ArchiveError.self) { _ = try await archive.read(ContentRequest(.items([0], of: otherCatalog)), into: &log) }
        let catalog = try await archive.catalog()
        await #expect(throws: ArchiveError.self) { _ = try await archive.read(ContentRequest(.items([99], of: catalog)), into: &log) }
        #expect(log.lines.isEmpty)
        await #expect(throws: ArchiveError.self) { _ = try await archive.contents(of: ArchivePath("nope")) }
        await #expect(throws: ArchiveError.self) { _ = try await archive.contents(of: ArchivePath("d/a.txt"), limit: 3) }
    }
}

/// Every format behind the contents API: each item read through ``Archive/read(_:options:into:)`` is what expansion
/// writes (a resource fork through `..namedfork/rsrc`).
@Suite(.diskLifetimes) struct ContentsFormatTests {
    /// Each item's bytes and check, by path.
    struct Collect: ContentSink {
        var bytes: [String: [UInt8]] = [:]
        var checks: [String: String] = [:]
        var current = ""

        mutating func begin(_ item: ArchiveItem) -> ContentFlow {
            current = item.path.description
            bytes[current] = []
            return .continue
        }

        mutating func piece(_ piece: RawSpan) -> ContentFlow {
            bytes[current, default: []].append(copying: piece)
            return .continue
        }

        mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
            checks[item.path.description] = switch verification {
            case .checked: "checked"
            case let .unchecked(reason): "\(reason)"
            case let .failed(error): "failed: \(error)"
            }
            return .continue
        }
    }

    static let fixtures: [(set: String, name: String, password: String?)] = [
        ("native7z-formats", "lzma2.7z", nil), ("native7z-formats", "bench-1000-solid-on.7z", nil), ("native7z-formats", "aes.7z", "secret"),
        ("native7z-formats", "copy.7z", nil),
        ("rar-samples", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar", nil),
        ("mac-encodings", "macbinary2.bin", nil), ("mac-encodings", "binhex.hqx", nil), ("mac-encodings", "applesingle2.as", nil),
        ("mac-encodings", "sample.uu", nil),
        ("stuffit-samples", "archive.org-mg-icons/dilbert_icons.sit", nil), ("stuffit-samples", "archive.org-misc/BirdFluWAVE.sitx", nil), ("compactpro-archives", "arcers-suntar2.0b12.cpt", nil),
        ("lha-samples", "test/archives/lha_unix114i/h1_subdir.lzh", nil), ("lha-samples", "test/archives/maclha_224/l1_lh5.lzh", nil),
        ("lha-samples", "test/archives/lha213/sfx.exe", nil), ("lha-samples", "test/archives/morphos_lha_2717/h2_subdir.lzh", nil),
        ("archive-coverage", "tree-raw.aar", nil), ("archive-coverage", "tree-lzfse-1m.aar", nil),
    ]

    @Test(
        .enabled(if: (try? TestData.file(set: "native7z-formats", name: "lzma2.7z")) != nil, "run `Tools/test-data fetch native7z-formats rar-samples mac-encodings`"),
        arguments: Self.fixtures
    )
    func readsAreWhatExpansionWrites(set: String, name: String, password: String?) async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsFormatTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let fileName = String(name.split(separator: "/").last!)
        let path = FilePath(directory.path(fileName).path(percentEncoded: false))
        try FileManager.default.copyItem(at: TestData.file(set: set, name: name), to: URL(filePath: path.string))
        let credentials = password.map { ArchiveCredentials(values: [.password: $0]) } ?? ArchiveCredentials()
        let archive = try Archive.open(path, credentials: credentials)
        defer { archive.close() }
        let catalog = try await archive.catalog()
        #expect(!catalog.isEmpty)
        var collect = Collect()
        let result = try await archive.read(ContentRequest(.selection(.all)), into: &collect)
        #expect(result.unmatched.isEmpty && !result.stoppedEarly)

        let expanded = try await ArchiveExpansion.expand(path, credentials: credentials)
        await ArchiveExpansion.waitForRemovals()
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: expanded.path.string, isDirectory: &isDirectory)
        var compared = 0
        for item in catalog where item.kind == .file {
            let name = item.path.description
            // Resource forks are written where Disk writes extended attributes.
            if name.hasSuffix("/..namedfork/rsrc"), !TestDisk.current.has(.extendedAttributes) { continue }
            // One file expands as itself; a tree beside the archive, or into a folder named for it.
            let candidates = isDirectory.boolValue
                ? [expanded.path.appending(name).string, expanded.path.removingLastComponent().appending(name).string]
                : [name.hasSuffix("/..namedfork/rsrc") ? expanded.path.string + "/..namedfork/rsrc" : expanded.path.string]
            guard let written = candidates.lazy.compactMap({ FileManager.default.contents(atPath: $0) }).first else {
                Issue.record("\(name) wasn't expanded at \(candidates)")
                continue
            }
            #expect(collect.bytes[name] == Array(written), "\(name)")
            #expect(collect.checks[name].map { !$0.hasPrefix("failed") } == true, "\(name): \(collect.checks[name] ?? "not read")")
            compared += 1
        }
        #expect(compared > 0)
    }
}

extension ContentsFormatTests {
    /// A plain XAR archive (bsdtar's) read through the contents API: each member's bytes as stored, checked.
    @Test(.systemTools("bsdtar")) func xarMembersAreTheirFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsFormatTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "P/inner"), withIntermediateDirectories: true)
        let large = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        try Data("small\n".utf8).write(to: source.appending(path: "P/a.txt"))
        try Data(large).write(to: source.appending(path: "P/inner/large.bin"))
        let path = directory.url.appending(path: "T.xar").path(percentEncoded: false)
        try ExternalTool.run(#require(ExternalTool.systemTool("bsdtar")), ["-c", "--format", "xar", "-f", path, "P"], in: source)
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        #expect(archive.format == .xar)
        var collect = Collect()
        try await archive.read(ContentRequest(.selection(EntrySelection(["P/a.txt", "P/inner/large.bin"]))), into: &collect)
        #expect(collect.bytes["P/a.txt"] == Array("small\n".utf8))
        #expect(collect.bytes["P/inner/large.bin"] == large)
        #expect(try await archive.contents(of: ArchivePath("P/inner/large.bin"), range: 1000..<1010) == Array(large[1000..<1010]))
    }
}

extension ContentsFormatTests {
    /// A walk stops once every exact selector has matched: the catalog it returns ends at the entry found, and nothing
    /// after it was read; a selector matching nothing walks to the end.
    @Test(.enabled(if: (try? TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar")) != nil, "run `Tools/test-data fetch archive-coverage`"))
    func walksStopOnceEverySelectorIsFound() async throws {
        let archive = try Archive.open(FilePath(TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar").path(percentEncoded: false)))
        defer { archive.close() }
        let full = try await archive.catalog()
        let early = try #require(full.firstIndex { $0.kind == .file && ($0.size ?? 0) > 0 })
        var collect = Collect()
        let result = try await archive.read(ContentRequest(.selection(EntrySelection(paths: [full[early].path]))), into: &collect)
        #expect(result.unmatched.isEmpty && !result.stoppedEarly)
        #expect(collect.bytes.count == 1)
        let walked = try #require(result.catalog).count
        #expect(walked == early + 1, "walked \(walked) of \(full.count) for entry \(early)")

        var missing = Collect()
        let none = try await archive.read(ContentRequest(.selection(EntrySelection(["no/such/entry"]))), into: &missing)
        #expect(none.unmatched.map(\.selector) == [ArchivePath("no/such/entry")])
        #expect(none.catalog?.count == full.count)

        // Items of the catalog, read back by a walk that stops after the last.
        var items = Collect()
        let last = full.indices.last { full[$0].kind == .file }!
        try await archive.read(ContentRequest(.items([early, last], of: full)), into: &items)
        #expect(items.bytes.keys.sorted() == [full[early].path.description, full[last].path.description].sorted())
        #expect(items.bytes[full[early].path.description] == collect.bytes[full[early].path.description])
    }
}

/// Links resolved inside the archive, as the expanded tree would resolve them.
@Suite(.diskLifetimes) struct ContentsLinkTests {
    /// `real/file.txt`; `d/sub` → `../real`; `d/file` → `sub/file.txt` (through a link to a folder); `d/dangling` →
    /// `nowhere`; `d/absolute` → `/etc/hosts`; `d/loop` → `loop`; and a hard link `real/hard` to `real/file.txt`.
    private static func tree(in directory: TemporaryDirectory) throws -> URL {
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "real"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appending(path: "d"), withIntermediateDirectories: true)
        try Data("through the link\n".utf8).write(to: source.appending(path: "real/file.txt"))
        for (link, target) in [("d/sub", "../real"), ("d/file", "sub/file.txt"), ("d/dangling", "nowhere"), ("d/absolute", "/etc/hosts"), ("d/loop", "loop")] {
            try FileManager.default.createSymbolicLink(atPath: source.appending(path: link).path, withDestinationPath: target)
        }
        try FileManager.default.linkItem(at: source.appending(path: "real/file.txt"), to: source.appending(path: "real/hard"))
        return source
    }

    /// Each selector's bytes (nil: given without contents) and whether it was unmatched.
    private static func read(_ archive: Archive, _ selectors: [String]) async throws -> (bytes: [String: [UInt8]], unmatched: [String]) {
        var collect = ContentsFormatTests.Collect()
        let result = try await archive.read(ContentRequest(.selection(EntrySelection(selectors))), into: &collect)
        return (collect.bytes, result.unmatched.map(\.selector.description))
    }

    @Test(.systemTools("zip", "tar"), arguments: ["zip", "tar", "cpio"]) func linksResolveInsideTheArchive(kind: String) async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsLinkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = try Self.tree(in: directory)
        let path = directory.url.appending(path: "T.\(kind)").path(percentEncoded: false)
        switch kind {
        case "zip": try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-r", "-y", path, "real", "d"], in: source)
        case "tar": try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-cf", path, "real", "d"], in: source, environment: ExternalTool.withoutMacMetadata)
        default: try ExternalTool.run(#require(ExternalTool.systemTool("bsdtar")), ["--format", "newc", "-cf", path, "real", "d"], in: source, environment: ExternalTool.withoutMacMetadata)
        }
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        let expected = Array("through the link\n".utf8)
        // A path through a link to a folder, and a link as the last component (through two links).
        let through = try await Self.read(archive, ["d/sub/file.txt", "d/file"])
        #expect(through.unmatched.isEmpty)
        #expect(through.bytes["real/file.txt"] == expected || through.bytes["d/file"] == expected)
        #expect(try await archive.contents(of: ArchivePath("d/sub/file.txt")) == expected)
        #expect(try await archive.contents(of: ArchivePath("d/file")) == expected)
        // Links that don't resolve inside the archive are given as themselves, without contents.
        let dangling = try await Self.read(archive, ["d/dangling", "d/absolute", "d/loop"])
        #expect(dangling.unmatched.isEmpty)
        #expect(dangling.bytes["d/dangling"] == [] && dangling.bytes["d/absolute"] == [] && dangling.bytes["d/loop"] == [])
        #expect(try await Self.read(archive, ["d/sub/missing"]).unmatched == ["d/sub/missing"])
        // A hard link (ZIP stores two files) has its data entry's contents, under its name.
        #expect(try await archive.contents(of: ArchivePath("real/hard")) == expected)
        #expect(try await Self.read(archive, ["real/hard"]).bytes["real/hard"] == expected)
    }

    @Test func resolutionRules() {
        var catalog = ArchiveCatalog()
        let entries: [(String, ArchiveItem.Kind, String?)] = [
            ("a", .directory, nil), ("a/f", .file, nil), ("l", .symbolicLink, "a"), ("up", .symbolicLink, "../outside"),
            ("self", .symbolicLink, "self"), ("dot", .symbolicLink, "./a/./f"), ("h", .hardLink, "a/f"),
        ]
        for (index, entry) in entries.enumerated() {
            catalog.append(
                name: Array(entry.0.utf8), kind: entry.1, size: 0, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: entry.2.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: index)
            )
        }
        let links = LinkResolver(catalog)
        #expect(links.resolve(ArchivePath("l/f")) == 1)
        #expect(links.resolve(ArchivePath("l")) == 0)
        #expect(links.resolve(ArchivePath("l"), followingLast: false) == 2)
        #expect(links.resolve(ArchivePath("a/../a/f")) == 1)
        #expect(links.resolve(ArchivePath("up")) == nil)
        #expect(links.resolve(ArchivePath("self")) == nil)
        #expect(links.resolve(ArchivePath("dot")) == 1)
        #expect(links.resolve(ArchivePath("h")) == 1)
        #expect(links.resolve(ArchivePath("../a/f")) == nil)
    }
}

extension ContentsLinkTests {
    /// A lone compressed file is one item under its decompressed name: read whole (checked by the format's trailer)
    /// and by range.
    @Test(.systemTools("gzip", "xz"), arguments: ["gzip", "xz"]) func compressedFileIsOneItem(tool: String) async throws {
        let directory = try TemporaryDirectory(prefix: "ContentsCompressed", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        var generator = SplitMix64(seed: 7)
        let data = (0..<300_000).map { _ in UInt8(truncatingIfNeeded: generator.next() % 16) }
        let file = directory.url.appending(path: "notes.txt")
        try Data(data).write(to: file)
        try ExternalTool.run(#require(ExternalTool.systemTool(tool)), ["-k", file.path(percentEncoded: false)], in: directory.url)
        let archive = try Archive.open(FilePath(file.path(percentEncoded: false) + (tool == "gzip" ? ".gz" : ".xz")))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        #expect(catalog.map(\.path.description) == ["notes.txt"])
        #expect(try await archive.contents(of: ArchivePath("notes.txt")) == data)
        #expect(try await archive.contents(of: ArchivePath("notes.txt"), range: 100_000..<100_010) == Array(data[100_000..<100_010]))
        var collect = ContentsFormatTests.Collect()
        let result = try await archive.read(ContentRequest(.selection(EntrySelection(["notes.txt", "other"]))), into: &collect)
        #expect(result.unmatched.map(\.selector.description) == ["other"])
        // An xz stream source reports no check yet (`CompressedFile.readContents`).
        #expect(collect.checks["notes.txt"] == (tool == "gzip" ? "checked" : "noChecksum"))
    }
}

extension ContentsTests {
    /// Globs select every entry they fit, and are also their literal path (escapes removed); `--literal` takes them
    /// only as typed; subtrees take what's under a matching folder; either normalization form matches.
    @Test func globSelection() {
        let selection = EntrySelection(["a/*.json", "Foo [1].txt", "Foo \\[2].txt", "docs/**", "caf\u{E9}/?.txt"])
        for (name, selector) in [
            ("a/x.json", 0), ("a/*.json", 0), ("Foo 1.txt", 1), ("Foo [1].txt", 1), ("Foo [2].txt", 2), ("docs/x/y", 3),
            ("cafe\u{301}/1.txt", 4), ("caf\u{E9}/\u{E9}.txt", 4),
        ] {
            #expect(selection.matchMatchingSelector(ArchivePath(name)) == selector, "\(name)")
        }
        for name in ["a/b/x.json", "Foo 2.txt", "Foo \\[2].txt", "docs", "a/x.jsonx"] {
            #expect(!selection.matches(ArchivePath(name)), "\(name)")
        }
        #expect(!selection.canStopWhenFound)
        let literal = EntrySelection(["a/*.json"], literal: true)
        #expect(literal.matches(ArchivePath("a/*.json")) && !literal.matches(ArchivePath("a/x.json")))
        #expect(literal.canStopWhenFound)
        let subtrees = EntrySelection(["*/Headers"], scope: .subtrees)
        #expect(subtrees.matches(ArchivePath("Kit.framework/Headers/Kit.h")))
        #expect(!subtrees.matches(ArchivePath("Kit.framework/Modules/x")))
    }

    /// A match says whether the selector named the whole name or one of its ancestors (subtrees only): exact paths,
    /// globs, either normalization form, literal selectors, names deeper than the ancestors one pass keeps.
    @Test func selectorMatchKinds() {
        typealias Match = EntrySelection.SelectorMatch
        func whole(_ selector: Int) -> Match { Match(selector: selector, isWholeName: true) }
        func ancestor(_ selector: Int) -> Match { Match(selector: selector, isWholeName: false) }
        let deep = (0..<40).map { "d\($0)" }.joined(separator: "/")

        let subtrees = EntrySelection(["Foo", "*/Headers", "caf\u{E9}", "lit[1]", "a/b/c", "d0"], scope: .subtrees)
        for (name, expected) in [
            ("Foo", whole(0)), ("Foo/bar", ancestor(0)), ("Foo/bar/baz", ancestor(0)),
            ("Kit.framework/Headers", whole(1)), ("Kit.framework/Headers/Kit.h", ancestor(1)),
            ("caf\u{E9}", whole(2)), ("cafe\u{301}", whole(2)), ("cafe\u{301}/x", ancestor(2)), ("caf\u{E9}/x/y", ancestor(2)),
            ("lit[1]", whole(3)), ("lit1", whole(3)), ("lit[1]/x", ancestor(3)), ("lit1/x", ancestor(3)),
            ("a/b/c", whole(4)), ("a/b/c/d", ancestor(4)), ("d0", whole(5)), (deep, ancestor(5)),
        ] as [(String, Match)] {
            #expect(subtrees.match(ArchivePath(name)) == expected, "\(name)")
            #expect(subtrees.matchMatchingSelector(ArchivePath(name)) == expected.selector, "\(name)")
        }
        for name in ["Foobar", "a/b", "a/b/cd", "x/Headers2", "lit2/x", "Kit.framework/Modules/x"] {
            #expect(subtrees.match(ArchivePath(name)) == nil, "\(name)")
        }

        // The whole name before its ancestors: `a/b` and `a` both match `a/b`, the deeper as itself.
        let nested = EntrySelection(["a", "a/b"], scope: .subtrees)
        #expect(nested.match(ArchivePath("a/b")) == whole(1))
        #expect(nested.match(ArchivePath("a/b/c")) == ancestor(1))

        // Literal: a glob's characters are only its path.
        let literal = EntrySelection(["a/*"], scope: .subtrees, literal: true)
        #expect(literal.match(ArchivePath("a/*")) == whole(0))
        #expect(literal.match(ArchivePath("a/*/x")) == ancestor(0))
        #expect(literal.match(ArchivePath("a/b")) == nil)

        // Entries: only whole names.
        let entries = EntrySelection(["Foo", "x/*.json", "caf\u{E9}"])
        for (name, expected) in [("Foo", whole(0)), ("x/y.json", whole(1)), ("cafe\u{301}", whole(2))] as [(String, Match)] {
            #expect(entries.match(ArchivePath(name)) == expected, "\(name)")
        }
        for name in ["Foo/bar", "x/y.json/z", "caf\u{E9}/x"] {
            #expect(entries.match(ArchivePath(name)) == nil, "\(name)")
        }

        // Everything: each name whole.
        #expect(EntrySelection.all.match(ArchivePath("Foo/bar")) == whole(0))
    }

    /// The subtree walk finds every `/` sixteen bytes at a time (the last load overlapping) and continues one CRC across
    /// the prefixes: names of 15–65 bytes with slashes at every lane edge (first and last bytes of a load, the byte past
    /// it), names deeper than 32 components, non-ASCII names in either normalization form; with and without globs (two
    /// walks). Each against a reference: the whole name, then each prefix before a `/` deepest first, matched as an
    /// entry.
    @Test func subtreeWalkAtLaneEdges() {
        typealias Match = EntrySelection.SelectorMatch
        // Slash positions (past the first byte, never adjacent, never last): the edges of the first four loads.
        let edges = [1, 14, 15, 16, 17, 30, 31, 32, 33, 47, 48, 49]
        var names: [[UInt8]] = []
        for count in [2, 3, 15, 16, 17, 18, 31, 32, 33, 34, 47, 48, 49, 50, 64, 65] {
            let fill = (0..<count).map { UInt8(ascii: "a") + UInt8($0 % 26) }
            let fits = edges.filter { $0 < count - 1 }
            for slash in fits {
                var name = fill
                name[slash] = 0x2F
                names.append(name)
            }
            for set in [[14, 16, 30, 32, 48], [15, 17, 31, 33, 47, 49], [1, 16, 32, 48], [count - 2]] {
                var name = fill
                for slash in set where slash > 0 && slash < count - 1 {
                    name[slash] = 0x2F
                }
                names.append(name)
            }
        }
        // Deeper than the 32 ancestors a glob walk keeps; non-ASCII components (NFC and NFD) around the edges.
        names.append(Array((0..<40).map { "c\($0)" }.joined(separator: "/").utf8))
        names.append(Array((0..<40).map { "e\u{301}\($0)" }.joined(separator: "/").utf8))
        names.append(Array("caf\u{E9}0123456/r\u{E9}sum\u{E9}abcdefgh/x".utf8))
        names.append(Array("cafe\u{301}0123456/re\u{301}sume\u{301}abcdefgh/x".utf8))

        // Selectors: some names' prefixes at a slash and some whole names, plus deep and non-ASCII paths.
        var selectors: [String] = []
        for (index, name) in names.enumerated() {
            if index % 3 == 0, let slash = name.firstIndex(of: 0x2F) {
                selectors.append(String(decoding: name[..<slash], as: UTF8.self))
            }
            if index % 4 == 1, let slash = name.lastIndex(of: 0x2F) {
                selectors.append(String(decoding: name[..<slash], as: UTF8.self))
            }
            if index % 5 == 2 { selectors.append(String(decoding: name, as: UTF8.self)) }
        }
        selectors += [
            (0..<36).map { "c\($0)" }.joined(separator: "/"), (0..<34).map { "e\u{301}\($0)" }.joined(separator: "/"),
            "caf\u{E9}0123456", "re\u{301}sume\u{301}abcdefgh",
        ]
        for globs in [[], ["*/zz*", "abcdefghijklmnop*/*"]] {
            let subtrees = EntrySelection(selectors + globs, scope: .subtrees)
            let entries = EntrySelection(selectors + globs)
            var matched = 0
            for bytes in names {
                let name = ArchivePath(bytes: bytes)
                var expected: Match? = entries.match(name).map { Match(selector: $0.selector, isWholeName: true) }
                if expected == nil {
                    for end in stride(from: bytes.count - 1, to: 0, by: -1) where bytes[end] == 0x2F {
                        if let found = entries.match(ArchivePath(bytes: bytes[..<end])) {
                            expected = Match(selector: found.selector, isWholeName: false)
                            break
                        }
                    }
                }
                let label = String(decoding: bytes, as: UTF8.self)
                #expect(subtrees.match(name) == expected, "\(label) globs: \(globs)")
                #expect(subtrees.matchMatchingSelector(name) == expected?.selector, "\(label) globs: \(globs)")
                if expected != nil { matched += 1 }
            }
            // Both kinds of match occur (the reference isn't vacuous).
            #expect(matched > names.count / 4, "globs: \(globs)")
        }
    }
}

extension ContentsFormatTests {
    /// A glob reads every entry it fits, in a walk that can't stop early, the same as the exact names would.
    @Test(.enabled(if: (try? TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar")) != nil, "run `Tools/test-data fetch archive-coverage`"))
    func globsReadWhatTheyFit() async throws {
        let archive = try Archive.open(FilePath(TestData.file(set: "archive-coverage", name: "tree-lzfse-1m.aar").path(percentEncoded: false)))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let files = catalog.filter { $0.kind == .file }
        let fitting = files.filter { $0.path.description.hasSuffix(".txt") || $0.path.description.hasSuffix(".bin") }
        try #require(!fitting.isEmpty)
        var byGlob = Collect()
        let result = try await archive.read(ContentRequest(.selection(EntrySelection(["**/*.txt", "**/*.bin", "*.txt", "*.bin"]))), into: &byGlob)
        var byName = Collect()
        try await archive.read(ContentRequest(.selection(EntrySelection(paths: fitting.map(\.path)))), into: &byName)
        #expect(byGlob.bytes == byName.bytes)
        #expect(byGlob.bytes.count == fitting.count)
        #expect(result.catalog?.count == catalog.count)
    }
}
