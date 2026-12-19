import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// What reads through links give, case by case (each from a review's probe that once failed).
@Suite(.diskLifetimes) struct ContentsLinkRegressionTests {
    struct Event: Equatable, CustomStringConvertible {
        var path: String
        var index: Int
        var bytes: [UInt8] = []
        var check = ""
        var description: String { "\(path)[\(index)]=\(String(decoding: bytes, as: UTF8.self).debugDescription) \(check)" }
    }

    /// Records every call, and any made after it stopped.
    struct Recorder: ContentSink {
        var events: [Event] = []
        var items: [ArchiveItem] = []
        var stopAtBeginOf: String?
        var stopAtEndOf: String?
        var stopped = false
        var callsAfterStop: [String] = []

        mutating func begin(_ item: ArchiveItem) -> ContentFlow {
            if stopped { callsAfterStop.append("begin \(item.path)") }
            items.append(item)
            events.append(Event(path: item.path.description, index: item.index))
            if item.path.description == stopAtBeginOf {
                stopped = true
                return .stop
            }
            return .continue
        }

        mutating func piece(_ piece: RawSpan) -> ContentFlow {
            if stopped { callsAfterStop.append("piece") }
            // Unsafe: the piece's bytes, copied within the call.
            piece.withUnsafeBytes { unsafe events[events.count - 1].bytes.append(contentsOf: $0) }
            return .continue
        }

        mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
            if stopped, item.path.description != stopAtBeginOf { callsAfterStop.append("end \(item.path)") }
            events[events.count - 1].check = switch verification {
            case .checked: "checked"
            case let .unchecked(reason): "\(reason)"
            case let .failed(error): "failed \(error)"
            }
            if item.path.description == stopAtEndOf {
                stopped = true
                return .stop
            }
            return .continue
        }

        func bytes(of path: String) -> [[UInt8]] {
            events.filter { $0.path == path }.map(\.bytes)
        }
    }

    /// `real/file.txt`, `real/inner/x.txt`, `real/hard` (a hard link to `real/file.txt`), `d/a.txt`, `d/z.txt`,
    /// `d/link` → `a.txt`, `d/sub` → `../real`.
    static func tree(_ directory: TemporaryDirectory) throws -> URL {
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "real/inner"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appending(path: "d"), withIntermediateDirectories: true)
        try Data("REAL\n".utf8).write(to: source.appending(path: "real/file.txt"))
        try Data("INNER\n".utf8).write(to: source.appending(path: "real/inner/x.txt"))
        try Data("Z\n".utf8).write(to: source.appending(path: "d/z.txt"))
        try Data("A\n".utf8).write(to: source.appending(path: "d/a.txt"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "d/link").path, withDestinationPath: "a.txt")
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "d/sub").path, withDestinationPath: "../real")
        try FileManager.default.linkItem(at: source.appending(path: "real/file.txt"), to: source.appending(path: "real/hard"))
        return source
    }

    /// An archive of `members` of the tree, made by `tool` (`tar`, `cpio` through bsdtar, `zip`).
    static func archive(_ tool: String, _ members: [String], in directory: TemporaryDirectory, source: URL) throws -> Archive {
        let path = directory.url.appending(path: "T.\(tool)").path(percentEncoded: false)
        switch tool {
        case "zip": try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-r", "-y", path] + members, in: source)
        case "cpio": try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["--format", "newc", "-cf", path] + members, in: source)
        default: try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-cf", path] + members, in: source)
        }
        return try Archive.open(FilePath(path))
    }

    static func read(_ archive: Archive, _ selectors: [String], scope: EntrySelection.Scope = .entries, stopAtBeginOf: String? = nil, stopAtEndOf: String? = nil) async throws -> (Recorder, ContentReadResult) {
        var recorder = Recorder(stopAtBeginOf: stopAtBeginOf, stopAtEndOf: stopAtEndOf)
        let result = try await archive.read(ContentRequest(.selection(EntrySelection(selectors, scope: scope))), into: &recorder)
        return (recorder, result)
    }

    /// A sink's stop ends the read: no deferred link after it, and the result says it stopped.
    @Test(.systemTools("tar")) func aSinkStopEndsTheLinkPasses() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive("tar", ["d/link", "d/a.txt", "d/z.txt"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        for (begin, end) in [(nil, "d/z.txt"), ("d/z.txt", nil)] as [(String?, String?)] {
            let (recorder, result) = try await Self.read(archive, ["d/link", "d/z.txt"], stopAtBeginOf: begin, stopAtEndOf: end)
            #expect(recorder.callsAfterStop.isEmpty, "\(recorder.callsAfterStop)")
            #expect(result.stoppedEarly)
        }
        // A walk that ends because every selector was found isn't stopped, and its catalog says it's partial.
        let (found, result) = try await Self.read(archive, ["d/link"])
        #expect(found.bytes(of: "d/link") == [Array("A\n".utf8)])
        #expect(!result.stoppedEarly)
    }

    /// An entry reached directly and through links, or through two paths, is given once.
    @Test(.systemTools("tar")) func anEntryIsGivenOnce() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive("tar", ["real", "d"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        let (both, _) = try await Self.read(archive, ["d/sub/file.txt", "real/file.txt"])
        #expect(both.events.count { $0.path == "real/file.txt" } == 1, "\(both.events)")
        let (two, _) = try await Self.read(archive, ["d/sub/file.txt", "d/sub/./file.txt"])
        #expect(two.events.count == 1, "\(two.events)")
    }

    /// A link resolves by its own target, not by its name's first entry.
    @Test(.systemTools("tar")) func duplicateLinkNamesResolveByTheirOwnTargets() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("AAA".utf8).write(to: source.appending(path: "a"))
        try Data("BBB".utf8).write(to: source.appending(path: "b"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "x").path, withDestinationPath: "a")
        let path = directory.url.appending(path: "T.tar").path(percentEncoded: false)
        let tar = try #require(ExternalTool.systemTool("tar"))
        try ExternalTool.run(tar, ["-cf", path, "a", "b", "x"], in: source)
        try FileManager.default.removeItem(at: source.appending(path: "x"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "x").path, withDestinationPath: "b")
        try ExternalTool.run(tar, ["-rf", path, "x"], in: source)
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        var all = Recorder()
        try await archive.read(ContentRequest(.selection(EntrySelection(["x"])), occurrence: .all), into: &all)
        #expect(all.events.first { $0.index == 2 }?.bytes == Array("AAA".utf8))
        #expect(all.events.first { $0.index == 3 }?.bytes == Array("BBB".utf8))
        var byItem = Recorder()
        try await archive.read(ContentRequest(.items([3], of: catalog)), into: &byItem)
        #expect(byItem.events.map(\.bytes) == [Array("BBB".utf8)])
    }

    /// Items given during a read are the catalog's: equal to the read's and to a fresh catalog's.
    @Test(.systemTools("tar", "zip"), arguments: ["tar", "zip"]) func itemsAreTheCatalogs(tool: String) async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive(tool, ["real", "d"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        let (recorder, result) = try await Self.read(archive, ["real/file.txt", "d/link"])
        let catalog = try #require(result.catalog)
        let fresh = try await archive.catalog()
        #expect(!recorder.items.isEmpty)
        for item in recorder.items {
            #expect(item == catalog[item.index] && item == fresh[item.index], "\(item.path)")
        }
    }

    /// Empty hard-linked files in cpio (every name size 0, no carrier) are empty files; a hard link has its data.
    @Test(.systemTools("tar"), arguments: ["tar", "cpio"]) func emptyClustersAreEmptyFiles(tool: String) async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = try Self.tree(directory)
        try Data().write(to: source.appending(path: "e1"))
        try FileManager.default.linkItem(at: source.appending(path: "e1"), to: source.appending(path: "e2"))
        let archive = try Self.archive(tool, ["."], in: directory, source: source)
        defer { archive.close() }
        let (recorder, result) = try await Self.read(archive, ["real/hard", "real/file.txt", "e1", "e2"])
        #expect(result.unmatched.isEmpty)
        #expect(recorder.bytes(of: "real/hard") == [Array("REAL\n".utf8)])
        for name in ["e1", "e2"] {
            let events = recorder.events.filter { $0.path == name }
            #expect(events.count == 1 && events[0].bytes.isEmpty && events[0].check != "noContents", "\(tool) \(name): \(events)")
        }
    }

    /// A catalog kept from a walk stopped early is partial; items of it still reach links past the stop.
    @Test(.systemTools("tar")) func partialCatalogsRefetchForLinks() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive("tar", ["d/link", "d/z.txt", "d/a.txt"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        let (_, first) = try await Self.read(archive, ["d/z.txt"])
        let partial = try #require(first.catalog)
        #expect(!partial.isComplete && partial.count == 2)
        var recorder = Recorder()
        let result = try await archive.read(ContentRequest(.items([0], of: partial)), into: &recorder)
        #expect(recorder.bytes(of: "d/link") == [Array("A\n".utf8)])
        #expect(result.catalog?.isComplete == true)
        // A full walk's catalog is complete.
        #expect(try await archive.catalog().isComplete)
    }

    /// Subtree scope follows a link to a folder: the folder's entries, under their own names.
    @Test(.systemTools("tar")) func subtreesFollowLinksToFolders() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive("tar", ["real", "d"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        let (inner, innerResult) = try await Self.read(archive, ["d/sub/inner"], scope: .subtrees)
        #expect(innerResult.unmatched.isEmpty)
        #expect(inner.bytes(of: "real/inner/x.txt") == [Array("INNER\n".utf8)], "\(inner.events)")
        let (sub, _) = try await Self.read(archive, ["d/sub"], scope: .subtrees)
        #expect(sub.bytes(of: "real/file.txt") == [Array("REAL\n".utf8)], "\(sub.events)")
        #expect(sub.bytes(of: "real/inner/x.txt") == [Array("INNER\n".utf8)])
        #expect(sub.events.contains { $0.path == "d/sub" && $0.check == "noContents" })
    }

    /// Progress counts the link passes on top of the main read: done never exceeds expected.
    @Test(.systemTools("zip")) func progressCoversLinkPasses() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive("zip", ["real", "d"], in: directory, source: Self.tree(directory))
        defer { archive.close() }
        var options = ContentOptions()
        let progress = ExtractionProgress()
        options.progress = progress
        var recorder = Recorder()
        try await archive.read(ContentRequest(.selection(.all)), options: options, into: &recorder)
        #expect(progress.entries <= progress.expectedEntries && progress.bytes <= progress.expectedBytes,
                "\(progress.entries)/\(progress.expectedEntries) entries, \(progress.bytes)/\(progress.expectedBytes) bytes")
    }

    /// Many links to one file: each given its contents (one decode of the file for all of them).
    @Test(.systemTools("tar")) func manyLinksToOneFile() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "l"), withIntermediateDirectories: true)
        try Data("small".utf8).write(to: source.appending(path: "f"))
        for n in 0..<60 {
            try FileManager.default.createSymbolicLink(atPath: source.appending(path: "l/\(n)").path, withDestinationPath: "../f")
        }
        let path = directory.url.appending(path: "T.tar.gz").path(percentEncoded: false)
        try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-czf", path, "f", "l"], in: source)
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        var recorder = Recorder()
        try await archive.read(ContentRequest(.selection(.all)), into: &recorder)
        let links = recorder.events.filter { $0.path.hasPrefix("l/") }
        #expect(links.count == 60 && links.allSatisfy { $0.bytes == Array("small".utf8) })
    }

    /// The file system's limits: 32 links, 1,023-byte targets and paths, absolute targets, `..` after a file.
    @Test func resolutionLimits() {
        var catalog = ArchiveCatalog()
        func add(_ name: String, _ kind: ArchiveItem.Kind, _ target: String? = nil) {
            catalog.append(
                name: Array(name.utf8), kind: kind, size: 1, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: target.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: catalog.count)
            )
        }
        add("f", .file)
        for n in 0..<33 {
            add("c\(n)", .symbolicLink, n == 32 ? "f" : "c\(n + 1)")
        }
        add("abs", .symbolicLink, "/f")
        add("long", .symbolicLink, String(repeating: "x/", count: 16_000) + String(repeating: "../", count: 16_000) + "f")
        add("dir", .directory)
        add("dir/g", .file)
        let links = LinkResolver(catalog)
        #expect(links.resolve(ArchivePath("c1")) == 0, "32 links")
        #expect(links.resolve(ArchivePath("c0")) == nil, "33 links")
        #expect(links.resolve(ArchivePath("abs")) == nil)
        #expect(links.resolve(ArchivePath("long")) == nil)
        #expect(links.resolve(ArchivePath("f/../f")) == nil, "`..` after a file")
        #expect(links.resolve(ArchivePath("dir/../dir/g")) != nil)
        #expect(links.resolve(ArchivePath(String(repeating: "a/", count: 600) + "f")) == nil, "over 1,023 bytes")
    }
}

extension ContentsLinkRegressionTests {
    /// A path through a link stops the walk once both are passed: the target behind the link (read again by location)
    /// or ahead of it (matched as it comes); the catalog returned ends early.
    @Test(.systemTools("tar"), arguments: [true, false]) func walksStopThroughLinks(targetFirst: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "LinkRegression", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "d/real"), withIntermediateDirectories: true)
        try Data("TARGET\n".utf8).write(to: source.appending(path: "d/real/f"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "d/link").path, withDestinationPath: "real")
        var members = targetFirst ? ["d/real/f", "d/link"] : ["d/link", "d/real/f"]
        for n in 0..<20 {
            try Data("filler \(n)\n".utf8).write(to: source.appending(path: "z\(n)"))
            members.append("z\(n)")
        }
        let path = directory.url.appending(path: "T.tar").path(percentEncoded: false)
        try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-cf", path] + members, in: source)
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        let (recorder, result) = try await Self.read(archive, ["d/link/f"])
        #expect(result.unmatched.isEmpty && !result.stoppedEarly)
        #expect(recorder.bytes(of: "d/real/f") == [Array("TARGET\n".utf8)], "\(recorder.events)")
        let catalog = try #require(result.catalog)
        #expect(catalog.count == 2 && !catalog.isComplete, "walked \(catalog.count) of \(members.count)")
        // A selector through a link that leads nowhere walks to the end, and stays unmatched.
        let (_, missing) = try await Self.read(archive, ["d/link/nothing"])
        #expect(missing.unmatched.map(\.description) == ["d/link/nothing"])
        #expect(missing.catalog?.isComplete == true)
    }
}

// MARK: The first entry of a path claims it, read three ways

extension ContentsLinkRegressionTests {
    /// An archive member, in order, as hand-made archives hold them (duplicates and entries beneath links included).
    enum Member {
        case file(String, String)
        case folder(String)
        case link(String, String)
        case hardLink(String, String)
    }

    /// A ustar archive of `members`.
    static func tar(_ members: [Member]) -> [UInt8] {
        func octal(_ value: Int, width: Int) -> [UInt8] {
            let digits = String(value, radix: 8)
            return Array((String(repeating: "0", count: width - digits.count) + digits).utf8) + [0]
        }
        var out: [UInt8] = []
        for member in members {
            let (name, flag, data, target): (String, UInt8, [UInt8], String) = switch member {
            case let .file(name, contents): (name, 0x30, Array(contents.utf8), "")
            case let .folder(name): (name + "/", 0x35, [], "")
            case let .link(name, target): (name, 0x32, [], target)
            case let .hardLink(name, target): (name, 0x31, [], target)
            }
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ bytes: [UInt8], at offset: Int) {
                header.replaceSubrange(offset..<offset + bytes.count, with: bytes)
            }
            put(Array(name.utf8), at: 0)
            put(octal(flag == 0x35 ? 0o755 : 0o644, width: 7), at: 100)
            put(octal(0, width: 7), at: 108)
            put(octal(0, width: 7), at: 116)
            put(octal(data.count, width: 11), at: 124)
            put(octal(0, width: 11), at: 136)
            put([UInt8](repeating: 0x20, count: 8), at: 148)
            header[156] = flag
            put(Array(target.utf8), at: 157)
            put(Array("ustar\u{0}00".utf8), at: 257)
            put(octal(header.reduce(0) { $0 + Int($1) }, width: 6) + [0x20], at: 148)
            out += header
            out += data
            out += [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
        }
        return out + [UInt8](repeating: 0, count: 1024)
    }

    /// A ZIP of `members` (stored, Unix modes: links are links); hard links aren't ZIP's.
    static func zip(_ members: [Member]) -> [UInt8] {
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
        func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> ($0 * 8) & 0xFF) } }
        var out: [UInt8] = []
        var central: [UInt8] = []
        for member in members {
            let (name, mode, data): (String, UInt32, [UInt8]) = switch member {
            case let .file(name, contents): (name, 0o100644, Array(contents.utf8))
            case let .folder(name): (name + "/", 0o40755, [])
            case let .link(name, target): (name, 0o120777, Array(target.utf8))
            case .hardLink: preconditionFailure("ZIP has no hard links")
            }
            var crc = CRC32()
            crc.update(data.span)
            let nameBytes = Array(name.utf8)
            // Version 1.0, UTF-8 names, stored, 1980-01-01.
            let common = le16(10) + le16(0x800) + le16(0) + le16(0) + le16(0x21) + le32(crc.value) + le32(UInt32(data.count))
                + le32(UInt32(data.count)) + le16(nameBytes.count) + le16(0)
            central += le32(0x0201_4B50) + le16(0x031E) + common + le16(0) + le16(0) + le16(0)
            central += le32(mode << 16) + le32(UInt32(out.count)) + nameBytes
            out += le32(0x0403_4B50) + common + nameBytes + data
        }
        let offset = out.count
        out += central + le32(0x0605_4B50) + le16(0) + le16(0) + le16(members.count) + le16(members.count)
        out += le32(UInt32(central.count)) + le32(UInt32(offset)) + le16(0)
        return out
    }

    /// What a read gave (each item's path and contents, sorted) and left unmatched.
    struct Answer: Equatable, CustomStringConvertible {
        var given: [String]
        var unmatched: [String]
        var description: String { "given \(given), unmatched \(unmatched)" }
    }

    /// `selectors` read from `members` three ways: a tar walk that stops once every exact selector is found, a tar walk
    /// to the end (a glob matching nothing added), and a ZIP (an index: its catalog complete before the read); each
    /// expected to give `expected`. Returns the stopping walk's catalog.
    @discardableResult
    static func expectThreeWays(_ members: [Member], _ selectors: [String], _ expected: Answer, zip: Bool = true, literal: Bool = false,
                                scope: EntrySelection.Scope = .entries,
                                sourceLocation: SourceLocation = #_sourceLocation) async throws -> ArchiveCatalog? {
        let directory = try TemporaryDirectory(prefix: "LinkClaims", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        func answer(_ bytes: [UInt8], _ name: String, _ selectors: [String]) async throws -> (Answer, ContentReadResult) {
            let url = directory.url.appending(path: name)
            try Data(bytes).write(to: url)
            let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
            defer { archive.close() }
            var recorder = Recorder()
            let result = try await archive.read(ContentRequest(.selection(EntrySelection(selectors, scope: scope, literal: literal))), into: &recorder)
            let given = recorder.events.map { "\($0.path)=\(String(decoding: $0.bytes, as: UTF8.self))" }.sorted()
            let unmatched = result.unmatched.map(\.description).filter { $0 != "no-such-entry-*" }
            return (Answer(given: given, unmatched: unmatched), result)
        }
        let (early, result) = try await answer(tar(members), "early.tar", selectors)
        #expect(early == expected, "stopping walk", sourceLocation: sourceLocation)
        let (full, _) = try await answer(tar(members), "full.tar", selectors + ["no-such-entry-*"])
        #expect(full == expected, "whole walk", sourceLocation: sourceLocation)
        if zip {
            let (indexed, _) = try await answer(Self.zip(members), "T.zip", selectors)
            #expect(indexed == expected, "ZIP", sourceLocation: sourceLocation)
        }
        return result.catalog
    }

    /// Fillers after the cases' entries, so a walk that stops early shows it.
    static let fillers: [Member] = (0..<8).map { .file("z\($0)", "filler") }

    /// `..` after a link resolves from the link's target, not lexically; `..` after a file fails.
    @Test(arguments: [true, false]) func dotDotAfterALinkFollowsItFirst(linksFirst: Bool) async throws {
        let links: [Member] = [.link("s", "deep/er"), .link("a", "s/../g"), .file("file1", "FILE"), .link("b", "file1/../g")]
        let targets: [Member] = [.folder("deep"), .folder("deep/er"), .folder("deep/g"), .file("deep/g/f", "RIGHT"), .folder("g"), .file("g/f", "WRONG")]
        let members = (linksFirst ? links + targets : targets + links) + Self.fillers
        try await Self.expectThreeWays(members, ["a/f"], Answer(given: ["deep/g/f=RIGHT"], unmatched: []))
        try await Self.expectThreeWays(members, ["b/f"], Answer(given: [], unmatched: ["b/f"]))
        try await Self.expectThreeWays(members, ["a/f", "b/f"], Answer(given: ["deep/g/f=RIGHT"], unmatched: ["b/f"]))
    }

    /// A folder claims its path: a later link of that name is a duplicate, never followed.
    @Test func aFolderBeforeALinkKeepsItsEntries() async throws {
        let members: [Member] = [.folder("a"), .link("a", "x"), .file("x/f", "X"), .file("a/f", "LITERAL")] + Self.fillers
        try await Self.expectThreeWays(members, ["a/f"], Answer(given: ["a/f=LITERAL"], unmatched: []))
    }

    /// A link claims its path: an entry beneath it is shadowed (not given, by an exact selector or a glob), and a
    /// selector naming it resolves through the link.
    @Test func aLinkBeforeEntriesBeneathItShadowsThem() async throws {
        let members: [Member] = [.link("a", "x"), .file("x/f", "X"), .file("a/f", "LITERAL"), .file("a/g", "SHADOWED")] + Self.fillers
        try await Self.expectThreeWays(members, ["a/f"], Answer(given: ["x/f=X"], unmatched: []))
        try await Self.expectThreeWays(members, ["a/g"], Answer(given: [], unmatched: ["a/g"]))
        // A glob doesn't give shadowed entries either.
        let directory = try TemporaryDirectory(prefix: "LinkClaims", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        for (name, bytes) in [("T.tar", Self.tar(members)), ("T.zip", Self.zip(members))] {
            let url = directory.url.appending(path: name)
            try Data(bytes).write(to: url)
            let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
            defer { archive.close() }
            let (recorder, _) = try await Self.read(archive, ["a/*"])
            #expect(recorder.events.allSatisfy { $0.path != "a/f" && $0.path != "a/g" }, "\(name): \(recorder.events)")
        }
    }

    /// An entry beneath a file is shadowed too, and a path through the file fails.
    @Test func aFileBeforeEntriesBeneathItShadowsThem() async throws {
        let members: [Member] = [.file("f", "FILE"), .file("f/g", "BENEATH")] + Self.fillers
        try await Self.expectThreeWays(members, ["f/g"], Answer(given: [], unmatched: ["f/g"]))
    }

    /// Escaped selectors and other normalization forms resolve through links as they match directly.
    @Test func literalFormsResolveThroughLinks() async throws {
        let nfd = "cafe\u{301}"
        let members: [Member] = [
            .folder("real"), .file("real/Foo [1].txt", "FOO"), .link("l", "real"), .folder("real2"), .file("real2/x", "CAFE"),
            .link(nfd, "real2"),
        ] + Self.fillers
        try await Self.expectThreeWays(members, ["l/Foo \\[1].txt"], Answer(given: ["real/Foo [1].txt=FOO"], unmatched: []))
        try await Self.expectThreeWays(members, ["caf\u{E9}/x"], Answer(given: ["real2/x=CAFE"], unmatched: []))
    }

    /// Two selectors through links to one entry, and a chain whose second link comes first: found as the walk goes,
    /// which stops early.
    @Test func aliasesShareAndChainOutOfOrder() async throws {
        let shared: [Member] = [.link("l1", "d"), .link("l2", "d"), .folder("d"), .file("d/f", "F")] + Self.fillers
        let both = try await Self.expectThreeWays(shared, ["l1/f", "l2/f"], Answer(given: ["d/f=F"], unmatched: []))
        #expect(both?.isComplete == false, "the walk stops once both are found")
        let chain: [Member] = [.link("m", "d"), .link("k", "m"), .folder("d"), .file("d/f", "F")] + Self.fillers
        let chained = try await Self.expectThreeWays(chain, ["k/f"], Answer(given: ["d/f=F"], unmatched: []))
        #expect(chained?.isComplete == false, "the walk stops once the chain's target is found")
    }

    /// A path through a link to a hard link gives the data entry's item, whether the hard link is ahead or behind.
    @Test(arguments: [true, false]) func aliasesToHardLinksGiveTheirData(linkFirst: Bool) async throws {
        let entries: [Member] = [.folder("d"), .file("d/f", "F"), .hardLink("d/h", "d/f")]
        let members = (linkFirst ? [.link("l", "d")] + entries : entries + [.link("l", "d")]) + Self.fillers
        try await Self.expectThreeWays(members, ["l/h"], Answer(given: ["d/f=F"], unmatched: []), zip: false)
    }

    /// A read a sink stopped leaves nothing unmatched: what it didn't reach is unknown.
    @Test func aStoppedReadLeavesNothingUnmatched() async throws {
        let directory = try TemporaryDirectory(prefix: "LinkClaims", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let members: [Member] = [.file("big", String(repeating: "b", count: 4096)), .file("small", "s")]
        for (name, bytes) in [("T.tar", Self.tar(members)), ("T.zip", Self.zip(members))] {
            let url = directory.url.appending(path: name)
            try Data(bytes).write(to: url)
            let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
            defer { archive.close() }
            let (_, result) = try await Self.read(archive, ["big", "small"], stopAtEndOf: "big")
            #expect(result.stoppedEarly && result.unmatched.isEmpty, "\(name): \(result.unmatched)")
        }
    }
}

// MARK: A review's cases (each once disagreed between the three reads, or with the file system)

extension ContentsLinkRegressionTests {
    /// With `.first`, an entry is given only if it claims its path: not one after a folder its earlier names implied.
    @Test func onlyAPathsClaimantIsGiven() async throws {
        try await Self.expectThreeWays([.file("a/x", "X"), .file("a", "FILE")], ["a"], Answer(given: [], unmatched: ["a"]))
        try await Self.expectThreeWays([.file("a/x", "X"), .file("y", "Y"), .link("a", "y")], ["a"], Answer(given: [], unmatched: ["a"]))
    }

    /// An empty name (`./`) is the root: never given, not to a glob either.
    @Test func theRootIsNeverGiven() async throws {
        try await Self.expectThreeWays([.folder("."), .file("a", "A")], ["*"], Answer(given: ["a=A"], unmatched: []))
    }

    /// A path's NFC and NFD forms are one claim, as on a Mac volume: the first entry of either claims it.
    @Test func normalizationFormsAreOneClaim() async throws {
        let nfc = "caf\u{E9}"
        let nfd = "cafe\u{301}"
        for selector in [nfc, nfd] {
            try await Self.expectThreeWays([.file(nfc, "NFC"), .file(nfd, "NFD")], [selector], Answer(given: ["\(nfc)=NFC"], unmatched: []))
        }
        let shadowing: [Member] = [.link(nfc, "x"), .folder("x"), .file("x/f", "X"), .file("\(nfd)/f", "NFD-BENEATH")]
        try await Self.expectThreeWays(shadowing + Self.fillers, ["\(nfc)/f"], Answer(given: ["x/f=X"], unmatched: []))
        let folderFirst: [Member] = [.folder(nfc), .file("\(nfc)/f", "NFC"), .link(nfd, "x"), .folder("x"), .file("x/f", "X")]
        try await Self.expectThreeWays(folderFirst + Self.fillers, ["\(nfd)/f"], Answer(given: ["\(nfc)/f=NFC"], unmatched: []))
    }

    /// Literal selectors keep their backslashes when resolved through a link, even when the unescaped path is another
    /// selector.
    @Test func literalSelectorsKeepEscapesThroughLinks() async throws {
        let members: [Member] = [.folder("d"), .file("d/a\\b", "BACKSLASH"), .file("d/ab", "PLAIN"), .link("l", "d")] + Self.fillers
        try await Self.expectThreeWays(
            members, ["l/a\\b", "l/ab"], Answer(given: ["d/a\\b=BACKSLASH", "d/ab=PLAIN"], unmatched: []), literal: true
        )
    }

    /// A link whose target ends in `/` names a folder: to a file it doesn't resolve (`ENOTDIR`).
    @Test func aTrailingSlashNeedsAFolder() async throws {
        try await Self.expectThreeWays([.file("f", "F"), .link("l", "f/")], ["l"], Answer(given: ["l="], unmatched: []))
        try await Self.expectThreeWays([.folder("d"), .file("d/g", "G"), .link("l", "d/")], ["l/g"], Answer(given: ["d/g=G"], unmatched: []))
    }

    /// A link to a folder only implied by names under it leads to that folder: its subtree is given.
    @Test func linksToImpliedFoldersGiveTheirSubtrees() async throws {
        try await Self.expectThreeWays(
            [.file("d/f", "F"), .link("l", "d")], ["l"], Answer(given: ["d/f=F", "l="], unmatched: []), scope: .subtrees
        )
    }

    /// A link to a folder in its other normalization form gives the folder's subtree: names under it are compared
    /// folded, as claims are, whichever form the archive stores.
    @Test func linksGiveSubtreesAcrossNormalizationForms() async throws {
        let nfc = "caf\u{E9}"
        let nfd = "cafe\u{301}"
        for (stored, target) in [(nfc, nfd), (nfd, nfc)] {
            let implied: [Member] = [.file("\(stored)/f", "F"), .file("\(stored)/g/h", "H"), .link("l", target)] + Self.fillers
            try await Self.expectThreeWays(
                implied, ["l"], Answer(given: ["\(stored)/f=F", "\(stored)/g/h=H", "l="], unmatched: []), scope: .subtrees
            )
            let folder: [Member] = [.folder(stored), .file("\(stored)/f", "F"), .link("l", target)] + Self.fillers
            try await Self.expectThreeWays(folder, ["l"], Answer(given: ["\(stored)/f=F", "l="], unmatched: []), scope: .subtrees)
        }
    }

    /// Names forged to one CRC-32 (four bytes appended choose it) switch the claims to keyed hashing, which still
    /// resolves every name; ordinary names don't.
    @Test func forgedCRCsSwitchToKeyedHashing() {
        var catalog = ArchiveCatalog()
        var control = ArchiveCatalog()
        func add(_ name: [UInt8], _ kind: ArchiveItem.Kind, to catalog: inout ArchiveCatalog) {
            catalog.append(
                name: name, kind: kind, size: 1, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: [UInt8]?.none, isEncrypted: false, location: ArchiveItem.Location(primary: catalog.count)
            )
        }
        add(Array("d".utf8), .directory, to: &catalog)
        add(Array("d".utf8), .directory, to: &control)
        var names: [[UInt8]] = []
        var n = 0
        while names.count < 2000 {
            let prefix = Array("d/n\(n)".utf8)
            n += 1
            let tail = Self.forge(prefix, crc: 0x1234_5678)
            guard !tail.contains(0), !tail.contains(0x2F), !tail.contains(0x5C) else { continue }
            names.append(prefix + tail)
            add(prefix + tail, .file, to: &catalog)
            add(prefix + Array("abcd".utf8), .file, to: &control)
        }
        let links = LinkResolver(catalog)
        #expect(links.usesKeyedHashing)
        #expect(names.indices.allSatisfy { links.resolve(ArchivePath(bytes: names[$0])) == $0 + 1 })
        #expect(!LinkResolver(control).usesKeyedHashing)
    }

    /// Four bytes appended to `prefix` that make its CRC-32 (IEEE, reflected) `crc`.
    static func forge(_ prefix: [UInt8], crc target: UInt32) -> [UInt8] {
        var table = [UInt32](repeating: 0, count: 256)
        var inverse = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = c & 1 != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1
            }
            table[i] = c
            inverse[Int(c >> 24)] = UInt8(i)
        }
        var state: UInt32 = 0xFFFF_FFFF
        for byte in prefix {
            state = (state >> 8) ^ table[Int((state ^ UInt32(byte)) & 0xFF)]
        }
        // Backwards from the final register: each step's table index.
        var register = target ^ 0xFFFF_FFFF
        var indices = [UInt8](repeating: 0, count: 4)
        for k in (0..<4).reversed() {
            let i = inverse[Int(register >> 24)]
            indices[k] = i
            register = (register ^ table[Int(i)]) << 8
        }
        var bytes: [UInt8] = []
        for k in 0..<4 {
            let byte = UInt8((state ^ UInt32(indices[k])) & 0xFF)
            bytes.append(byte)
            state = (state >> 8) ^ table[Int((state ^ UInt32(byte)) & 0xFF)]
        }
        return bytes
    }
}
