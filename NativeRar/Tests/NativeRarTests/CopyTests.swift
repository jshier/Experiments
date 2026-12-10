import Bytes
import BytesTestSupport
import Darwin
import Disk
import Foundation
import NativeRar
import System
import Testing

/// File copies, hard links, and redirection records, against what unrar 7.30 (`x -mt1`, `-o+` or `-o-`) made of the same
/// archives: a copy is a file of its own with its own metadata; a hard link to a copy's path links the copy; targets are
/// resolved as unrar's `SlashToNative` and `ConvertPath` resolve them; duplicates and existing items are decided at a
/// copy's own path. Each case failed before its fix (the second review's probes).
@Suite(.diskLifetimes)
struct CopyTests {
    typealias Build = RarBuilder

    /// What a test checks of an extracted item.
    struct Item: Equatable, CustomStringConvertible {
        var inode: UInt64
        var links: Int
        var mode: UInt16
        var modification: Int
        var data: [UInt8]

        var description: String { "inode \(inode) links \(links) mode \(String(mode, radix: 8)) mtime \(modification) data \(data)" }
    }

    static func item(_ root: FilePath, _ name: String) -> Item? {
        let path = root.appending(name).string
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let data = FileManager.default.contents(atPath: path).map { [UInt8]($0) } ?? []
        return Item(
            inode: info.st_ino, links: Int(info.st_nlink), mode: info.st_mode & 0o7777, modification: info.st_mtimespec.tv_sec, data: data
        )
    }

    static func crc(_ bytes: [UInt8]) -> UInt32 { CRC32.checksum(bytes.span.bytes) }

    /// A stored file of one byte.
    static func file(_ name: String, _ byte: UInt8, mtime: UInt32 = 1_000_000, attributes: UInt64 = 0o100644) -> [UInt8] {
        Build.fileHeader(name, size: 1, crc: crc([byte]), attributes: attributes, data: [byte], mtime: mtime)
    }

    /// A file copy (redirection type 5) or a hard link (4) of `target`.
    static func reference(_ name: String, kind: UInt64, to target: String, mtime: UInt32 = 2_000_000, attributes: UInt64 = 0o100644) -> [UInt8] {
        Build.fileHeader(name, size: 1, attributes: attributes, extra: Build.redirection(kind: kind, target: target), data: nil, mtime: mtime)
    }

    static func extract(
        _ files: [[UInt8]], in directory: TemporaryDirectory, _ configure: (inout RarExtractionOptions) -> Void = { _ in },
        prepare: (FilePath) throws -> Void = { _ in }
    ) async throws -> (out: FilePath, failures: [RarExtractionFailure], archive: RarArchive) {
        let url = directory.path("made.rar")
        try Data(Build.archive(files)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        let out = FilePath(directory.path("out").path(percentEncoded: false))
        try prepare(out)
        var options = RarExtractionOptions()
        options.stopsOnFirstFailure = false
        configure(&options)
        let summary = try await archive.extract(to: out, options: options)
        return (out, summary.failures, archive)
    }

    /// `a`, a copy `c` of it, then a later `a` (keepLast): `c` keeps the first `a`'s data with its own time; with the
    /// later `a` failing its CRC, the same. (The copy was left as the first `a`'s inode, with `a`'s time.)
    @Test(arguments: [false, true])
    func copyOfReplacedFile(laterFails: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let later = Build.fileHeader("a", size: 1, crc: Self.crc([laterFails ? 0x33 : 0x32]), data: [0x32], mtime: 3_000_000)
        let made = try await Self.extract([Self.file("a", 0x31), Self.reference("c", kind: 5, to: "a"), later], in: directory)
        defer { made.archive.close() }
        let a = Self.item(made.out, "a"), c = Self.item(made.out, "c")
        #expect(c?.data == [0x31] && c?.links == 1 && c?.modification == 2_000_000, "\(String(describing: c))")
        if laterFails {
            #expect(a == nil && made.failures.map(\.entry.path) == ["a"], "\(made.failures)")
        } else {
            #expect(a?.data == [0x32] && a?.modification == 3_000_000 && a?.links == 1)
            #expect(made.failures.isEmpty, "\(made.failures)")
        }
    }

    /// A copy and a hard link at one path: the policy keeps one entry, as unrar `-o+` and `-o-` do; the link links `a`.
    /// (The post-pass separated the link.)
    @Test(arguments: [DuplicatePolicy.keepLast, .keepFirst])
    func copyAndLinkAtOnePath(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let copy = Self.reference("c", kind: 5, to: "a"), link = Self.reference("c", kind: 4, to: "a", mtime: 3_000_000)
        // keepLast: the copy, then the link (the link wins); keepFirst: the link, then the copy (the link stays).
        let files = [Self.file("a", 0x31)] + (policy == .keepLast ? [copy, link] : [link, copy])
        let made = try await Self.extract(files, in: directory) { $0.duplicates = policy }
        defer { made.archive.close() }
        let a = Self.item(made.out, "a"), c = Self.item(made.out, "c")
        #expect(a?.inode == c?.inode && a?.links == 2 && c?.modification == 1_000_000, "\(String(describing: a)) \(String(describing: c))")
        #expect(made.failures.isEmpty, "\(made.failures)")
    }

    /// Two copies at one path (keepLast): the last one's mode and time. (The first's were kept.)
    @Test func copyTwice() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let files = [
            Self.file("a", 0x31), Self.reference("c", kind: 5, to: "a"),
            Self.reference("c", kind: 5, to: "a", mtime: 3_000_000, attributes: 0o100600),
        ]
        let made = try await Self.extract(files, in: directory) { $0.appliesUnixModes = true }
        defer { made.archive.close() }
        let c = Self.item(made.out, "c")
        #expect(c?.mode == 0o600 && c?.modification == 3_000_000 && c?.links == 1, "\(String(describing: c))")
    }

    /// A hard link to a copy's path links the copy (unrar's); a copy of a hard link's path copies its file; a copy of a
    /// link to a copy copies the copy's data. (The link linked the copy's source; the copy failed as
    /// `missingLinkSource`; the copy of the link to a copy read the copy while it was being made, failing with ENOENT.)
    @Test func linksAndCopiesOfEachOther() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let files = [
            Self.file("a", 0x31), Self.reference("c", kind: 5, to: "a", attributes: 0o100600),
            Self.reference("h", kind: 4, to: "c", mtime: 3_000_000),
            Self.reference("l", kind: 4, to: "a"), Self.reference("k", kind: 5, to: "l", mtime: 4_000_000),
            Self.reference("d", kind: 5, to: "h", mtime: 5_000_000),
        ]
        let made = try await Self.extract(files, in: directory) { $0.appliesUnixModes = true }
        defer { made.archive.close() }
        let a = Self.item(made.out, "a"), c = Self.item(made.out, "c"), h = Self.item(made.out, "h")
        let l = Self.item(made.out, "l"), k = Self.item(made.out, "k")
        #expect(c?.inode == h?.inode && c?.links == 2 && c?.mode == 0o600 && c?.modification == 2_000_000, "\(String(describing: c))")
        #expect(a?.inode == l?.inode && a?.links == 2, "\(String(describing: a))")
        #expect(k?.data == [0x31] && k?.links == 1 && k?.modification == 4_000_000, "\(String(describing: k))")
        #expect(made.failures.isEmpty, "\(made.failures)")
        let entry = try #require(made.archive.entries.first { $0.path == "k" })
        #expect(try made.archive.contents(of: entry) == [0x31])
        let d = Self.item(made.out, "d")
        #expect(d?.data == [0x31] && d?.links == 1 && d?.modification == 5_000_000, "\(String(describing: d))")
        let copy = try #require(made.archive.entries.first { $0.path == "d" })
        #expect(try made.archive.contents(of: copy) == [0x31])
    }

    /// A copy of a later entry fails as `missingLinkSource` (unrar: "You need to unpack the entire archive to create
    /// file reference entries"), as `contents(of:)` does; a copy of a path no entry has copies what's in the
    /// destination (unrar's). (It copied the later entry.)
    @Test func copyOfLaterEntry() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let files = [Self.reference("c", kind: 5, to: "a"), Self.reference("v", kind: 5, to: "u", mtime: 3_000_000), Self.file("a", 0x32)]
        let made = try await Self.extract(files, in: directory, prepare: { out in
            try FileManager.default.createDirectory(atPath: out.string, withIntermediateDirectories: true)
            try Data("user".utf8).write(to: URL(filePath: out.appending("u").string))
        })
        defer { made.archive.close() }
        #expect(Self.item(made.out, "c") == nil && Self.item(made.out, "a")?.data == [0x32])
        let v = Self.item(made.out, "v")
        #expect(v?.data == Array("user".utf8) && v?.links == 1 && v?.modification == 3_000_000, "\(String(describing: v))")
        let failure = try #require(made.failures.first)
        #expect(made.failures.map(\.entry.path) == ["c"], "\(made.failures)")
        if case .missingLinkSource = failure.error {} else { Issue.record("\(failure.error)") }
        let entry = try #require(made.archive.entries.first { $0.path == "c" })
        #expect {
            _ = try made.archive.contents(of: entry)
        } throws: { error in
            if case RarError.missingLinkSource = error { true } else { false }
        }
    }

    /// Targets as unrar resolves them: `./a`, `/a`, `d/../a` name `a`; a Windows archive's `d\f` names `d/f`. (Each
    /// failed, but for the hard links to `./a` and `/a`.)
    @Test func targetsResolvedAsUnrar() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        var files = [Self.file("a", 0x31)]
        for (index, target) in ["./a", "/a", "d/../a"].enumerated() {
            files.append(Self.reference("c\(index)", kind: 5, to: target))
            files.append(Self.reference("h\(index)", kind: 4, to: target))
        }
        files += [
            Build.fileHeader("w", size: 0, host: 0, attributes: 0x10, directory: true, data: nil),
            Build.fileHeader("w/f", size: 1, crc: Self.crc([0x32]), host: 0, attributes: 0x20, data: [0x32]),
            Build.fileHeader("wc", size: 1, host: 0, attributes: 0x20, extra: Build.redirection(kind: 5, target: "w\\f"), data: nil),
            Build.fileHeader("wh", size: 1, host: 0, attributes: 0x20, extra: Build.redirection(kind: 4, target: "w\\f"), data: nil),
        ]
        let made = try await Self.extract(files, in: directory)
        defer { made.archive.close() }
        #expect(made.failures.isEmpty, "\(made.failures)")
        let a = try #require(Self.item(made.out, "a"))
        #expect(a.links == 4)
        for index in 0..<3 {
            let copy = Self.item(made.out, "c\(index)"), link = Self.item(made.out, "h\(index)")
            #expect(copy?.data == [0x31] && copy?.links == 1 && copy?.modification == 2_000_000, "c\(index): \(String(describing: copy))")
            #expect(link?.inode == a.inode, "h\(index)")
        }
        let f = Self.item(made.out, "w/f"), wc = Self.item(made.out, "wc"), wh = Self.item(made.out, "wh")
        #expect(wc?.data == [0x32] && wc?.links == 1, "\(String(describing: wc))")
        #expect(wh?.inode == f?.inode && f?.links == 2, "\(String(describing: f))")
        for name in ["c2", "wc"] {
            let entry = try #require(made.archive.entries.first { $0.path == name })
            #expect(try made.archive.contents(of: entry) == (name == "wc" ? [0x32] : [0x31]), "\(name)")
        }
    }

    /// `existingItems = .skip` leaves the user's `c`, hard-linked to their `a`, alone; a copy of `a` copies what's
    /// there. (The user's `c` was replaced.)
    @Test func skipLeavesLinkedItems() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let files = [
            Self.file("a", 0x31), Self.reference("c2", kind: 5, to: "a"),
            Self.reference("c", kind: 5, to: "a", mtime: 3_000_000, attributes: 0o100600),
        ]
        let made = try await Self.extract(files, in: directory) {
            $0.existingItems = .skip
            $0.appliesUnixModes = true
        } prepare: { out in
            try FileManager.default.createDirectory(atPath: out.string, withIntermediateDirectories: true)
            try Data("user".utf8).write(to: URL(filePath: out.appending("a").string))
            #expect(link(out.appending("a").string, out.appending("c").string) == 0)
        }
        defer { made.archive.close() }
        let a = Self.item(made.out, "a"), c = Self.item(made.out, "c"), c2 = Self.item(made.out, "c2")
        #expect(a?.inode == c?.inode && a?.links == 2 && c?.data == Array("user".utf8), "\(String(describing: c))")
        #expect(c2?.data == Array("user".utf8) && c2?.links == 1, "\(String(describing: c2))")
        #expect(made.failures.isEmpty, "\(made.failures)")
    }

    /// A copy in a read-only directory (a Go module cache's): a copy with its own time. (It stayed a hard link; unrar
    /// can't create either file there.)
    @Test func copyInReadOnlyDirectory() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let files = [
            Build.fileHeader("d", size: 0, attributes: 0o40555, directory: true, data: nil),
            Self.file("d/a", 0x31, mtime: 400_000_000, attributes: 0o100444),
            Self.reference("d/c", kind: 5, to: "d/a", mtime: 500_000_000, attributes: 0o100444),
        ]
        let made = try await Self.extract(files, in: directory) { $0.appliesUnixModes = true }
        defer { made.archive.close() }
        defer { chmod(made.out.appending("d").string, 0o755) }
        let a = Self.item(made.out, "d/a"), c = Self.item(made.out, "d/c")
        #expect(Self.item(made.out, "d")?.mode == 0o555)
        #expect(c?.data == [0x31] && c?.links == 1 && a?.links == 1 && c?.modification == 500_000_000 && c?.mode == 0o444, "\(String(describing: c))")
        #expect(made.failures.isEmpty, "\(made.failures)")
    }

    /// A redirection record of type 0 (`FSREDIR_NONE`) is no redirection: the file stays in its solid stream. One of
    /// type 6 (unknown to unrar) fails on its own, its data left out of the stream, and the files around it extract.
    /// (Type 0 took the file out of its stream: `invalidValue`.)
    @Test(arguments: [UInt64(0), 6])
    func redirectionTypes(_ type: UInt64) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarCopy")
        defer { directory.remove() }
        let (first, size) = Build.zeros(repeats: 0)
        let files = [
            Build.fileHeader("f0", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: first),
            Build.fileHeader(
                "f1", size: 4097, method: 3, solid: true, crc: Build.zeroCRC(4097), extra: Build.redirection(kind: type, target: "x"),
                data: Build.repeatsContinuing(1)
            ),
            Build.fileHeader("f2", size: 4097, method: 3, solid: true, crc: Build.zeroCRC(4097), data: Build.repeatsContinuing(1)),
        ]
        let url = directory.path("made.rar")
        try Data(Build.archive(files, solid: true)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let f1 = try #require(archive.entries.first { $0.path == "f1" })
        #expect(f1.kind == .file)
        #expect((f1.linkTarget == nil) == (type == 0))
        let verified = try await archive.verify()
        let out = FilePath(directory.path("out").path(percentEncoded: false))
        var options = RarExtractionOptions()
        options.stopsOnFirstFailure = false
        let summary = try await archive.extract(to: out, options: options)
        #expect(Self.item(out, "f0")?.data.count == size && Self.item(out, "f2")?.data.count == 4097)
        if type == 0 {
            #expect(verified.isEmpty && summary.failures.isEmpty, "\(summary.failures)")
            #expect(Self.item(out, "f1")?.data.count == 4097)
        } else {
            #expect(verified.map(\.entry.path) == ["f1"] && summary.failures.map(\.entry.path) == ["f1"], "\(summary.failures)")
            #expect(Self.item(out, "f1") == nil)
        }
    }
}
