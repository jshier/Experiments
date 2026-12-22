import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

private extension TemporaryDirectory {
    /// `name` in the directory, as a `FilePath`.
    func filePath(_ name: String) -> FilePath { FilePath(path(name).path(percentEncoded: false)) }
}

/// Split archives and sets of volumes through the archive layer: found from any of their files, opened as one, and named,
/// grouped, and quarantined as one.
@Suite(.diskLifetimes) struct SplitArchiveTests {
    /// The file at `name` cut into parts of `size` bytes, `name.001`, …; the file removed.
    @discardableResult
    static func split(_ name: String, size: Int, in directory: TemporaryDirectory) throws -> [String] {
        let bytes = try Data(contentsOf: directory.path(name))
        try FileManager.default.removeItem(at: directory.path(name))
        return try stride(from: 0, to: bytes.count, by: size).enumerated().map { index, start in
            let digits = String(index + 1)
            let part = "\(name).\(String(repeating: "0", count: max(0, 3 - digits.count)))\(digits)"
            try bytes[start..<min(start + size, bytes.count)].write(to: directory.path(part))
            return part
        }
    }

    /// Every format this machine writes, split at sizes no page or block has: the whole tree, from the first part and
    /// another, listed, read, verified, and expanded.
    @Test(arguments: VolumeFixtures.Format.available, [700, 4_099]) func everyFormat(format: VolumeFixtures.Format, size: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let contents = VolumeFixtures.Contents(files: 6, size: 30_000)
        let archive = try VolumeFixtures.make(format, contents, source: directory.path("source"), in: directory.path("work"))
        let name = archive.lastComponent!.string
        try FileManager.default.moveItem(at: directory.path("work/\(name)"), to: directory.path(name))
        let parts = try Self.split(name, size: size, in: directory)
        try #require(parts.count > 1)
        var credentials = ArchiveCredentials()
        if format == .aea { credentials[.key] = VolumeFixtures.key }

        let opened = try Archive.open(directory.filePath(parts[parts.count - 1]), credentials: credentials)
        #expect(opened.volumePaths == parts.map { directory.filePath($0) })
        #expect(try await opened.verify().isEmpty)
        let catalog = try await opened.catalog()
        #expect(catalog.count >= 1)
        opened.close()

        let result = try await ArchiveExpansion.expand(directory.filePath(parts[0]), credentials: credentials)
        #expect(result.path.lastComponent?.string == format.published)
        if format.isSingleFile {
            #expect(try Data(contentsOf: directory.path(format.published)) == Data(contents.single))
        } else {
            for (path, bytes) in contents.files { #expect(try Data(contentsOf: directory.path(path)) == Data(bytes), "\(path)") }
        }
    }

    /// A file no format claims is joined, and a gap in its parts is an error, not a shorter file.
    @Test func joins() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = SampleBytes.random(100_000, seed: 5)
        try Data(bytes).write(to: directory.path("film.mkv"))
        try Self.split("film.mkv", size: 30_001, in: directory)
        let archive = try Archive.open(directory.filePath("film.mkv.003"))
        #expect(archive.format == .splitFile)
        #expect(try await archive.catalog().first?.size == bytes.count)
        archive.close()
        let result = try await ArchiveExpansion.expand(directory.filePath("film.mkv.002"))
        #expect(result.path == directory.filePath("film.mkv"))
        #expect(try Data(contentsOf: directory.path("film.mkv")) == Data(bytes))
        #expect(result.summary.files == 1)

        try FileManager.default.removeItem(at: directory.path("film.mkv.002"))
        for part in ["film.mkv.001", "film.mkv.003"] {
            #expect(throws: ArchiveError.self) { _ = try Archive.open(directory.filePath(part)) }
            do throws(ArchiveError) { _ = try Archive.open(directory.filePath("film.mkv.001")) } catch {
                guard case .missingVolume(directory.filePath("film.mkv.002")) = error else { Issue.record("\(error)"); return }
            }
        }
        // One part, of nothing known, isn't an archive; nor is a file whose name ends in a number for another reason. One
        // whose name says what it is misses its first part.
        for name in ["notes.txt.001", "report.2024", "a.7z.002"] { try Data(bytes).write(to: directory.path(name)) }
        var messages: [String] = []
        for name in ["notes.txt.001", "report.2024", "a.7z.002"] {
            do throws(ArchiveError) { _ = try Archive.open(directory.filePath(name)) } catch { messages.append("\(error)") }
        }
        #expect(messages.count == 3 && messages[0].contains("isn’t an archive") && messages[1].contains("isn’t an archive")
            && messages[2].contains("a.7z.001") && messages[2].contains("missing"), "\(messages)")
    }

    /// The formats read from one mapping, joined for it: the same entries, contents, and checks as whole.
    static let joinedSamples = [
        "rar-samples/libarchive-test/test_read_format_rar_filter.rar", "rar-samples/tika/test-documents.rar",
        "stuffit-samples/archive.org-Macintosh_Garden_Apps_J_2017/jokeridge_1.0.sit",
    ] + (ExternalTool.systemTool("xar") == nil ? [] : ["xar"]) // macOS's; the others' samples cover joining elsewhere.

    @Test(arguments: joinedSamples) func joinedFormats(sample: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let name: String
        if sample == "xar" {
            name = "a.xar"
            try Data(SampleBytes.text(20_000, seed: 1)).write(to: directory.path("a.txt"))
            let xar = try #require(ExternalTool.systemTool("xar"), "no xar here")
            try ExternalTool.run(xar, ["-cf", name, "a.txt"], in: directory.url)
        } else {
            let slash = sample.firstIndex(of: "/")!
            let source = try TestData.file(set: String(sample[..<slash]), name: String(sample[sample.index(after: slash)...]))
            name = source.lastPathComponent
            try FileManager.default.copyItem(at: source, to: directory.path(name))
        }
        let whole = try Archive.open(directory.filePath(name))
        let expected = try await whole.catalog().map { "\($0.path) \($0.size ?? -1)" }
        whole.close()
        #expect(!expected.isEmpty)
        let parts = try Self.split(name, size: 1_999, in: directory)
        let archive = try Archive.open(directory.filePath(parts[1]))
        defer { archive.close() }
        #expect(try await archive.catalog().map { "\($0.path) \($0.size ?? -1)" } == expected)
        #expect(try await archive.verify().isEmpty)
        #expect(archive.volumePaths.count == parts.count)
    }

    /// `unwrap` given every file of a set expands it once, whatever the kind of set; two archives still are two.
    @Test func commandLine() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for name in ["f0", "f1"] { try Data(SampleBytes.random(150_000, seed: 3)).write(to: directory.path(name)) }
        let zip = try #require(ExternalTool.systemTool("zip"))
        try ExternalTool.run(zip, ["-q", "-s", "64k", "s.zip", "f0"], in: directory.url)
        try ExternalTool.run(zip, ["-q", "r.zip", "f1"], in: directory.url)
        try Self.split("r.zip", size: 50_000, in: directory)
        for name in ["f0", "f1"] { try FileManager.default.removeItem(at: directory.path(name)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).sorted().map { directory.path($0).path(percentEncoded: false) }
        #expect(files.count > 5)
        let result = try UnwrapExecutable.run(["expand"] + files, closedOutput: false)
        #expect(result.status == 0, "\(result)")
        let made = try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).filter { !$0.contains(".z") }
        #expect(made.sorted() == ["f0", "f1"])
    }

    /// A set that isn't whole fails every use of it, naming the file; one nothing could show isn't whole is tested, and said
    /// to be that.
    @Test func commandLineDamage() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func use(_ name: String) throws -> [(command: String, status: Int32, errors: String)] {
            try ["list", "test", "info", "extract", "expand"].map { command in
                let options = command == "extract" ? ["-d", directory.path("out-\(name)").path(percentEncoded: false)] : []
                let result = try UnwrapExecutable.run([command] + options + [directory.path(name).path(percentEncoded: false)], closedOutput: false)
                return (command, result.status, result.errors)
            }
        }
        try Data(SampleBytes.random(50_000, seed: 1)).write(to: directory.path("film.mkv"))
        try Self.split("film.mkv", size: 14_000, in: directory)
        for (command, status, errors) in try use("film.mkv.001") {
            #expect(status == 0 && errors.contains("no checksum") == (command == "test"), "\(command): \(errors)")
        }
        try Data(SampleBytes.random(9_000, seed: 2)).write(to: directory.path("film.mkv.002"))
        for (command, status, errors) in try use("film.mkv.003") {
            #expect(status == 1 && errors.contains("film.mkv.002"), "\(command): \(errors)")
        }
        let tar = try #require(ExternalTool.systemTool("bsdtar"), "no bsdtar here")
        for index in 0..<40 { try Data(SampleBytes.random(500, seed: UInt64(index))).write(to: directory.path("f\(index)")) }
        try ExternalTool.run(tar, ["-cf", "f.tar"] + (0..<40).map { "f\($0)" }, in: directory.url)
        let parts = try Self.split("f.tar", size: 10_240, in: directory)
        for part in parts.dropFirst(3) { try FileManager.default.removeItem(at: directory.path(part)) }
        // Cut between two files: nothing's damaged but the end that isn't there.
        for (command, status, errors) in try use("f.tar.001") {
            #expect(status == 1 && errors.contains("f.tar.004"), "\(command): \(errors)")
        }
    }

    /// Every format on a Mac; elsewhere those whose writer is installed.
    static let backupFormats: [VolumeFixtures.Format] = {
        let formats: [VolumeFixtures.Format] = [.tar, .tarGz, .cpio, .zip, .sevenZip]
        #if canImport(Darwin)
        return formats
        #else
        return formats.filter { $0.writer != nil }
        #endif
    }()

    /// Numbered backups: each a whole archive, opened as itself, a later one missing or not.
    @Test(arguments: backupFormats) func numberedBackups(format: VolumeFixtures.Format) async throws {
        try #require(format.writer != nil, "no writer of \(format.rawValue) here")
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for (number, count) in [(1, 2), (2, 3), (4, 5)] {
            let made = try VolumeFixtures.make(
                format, .init(files: count, size: 5_000), source: directory.path("source\(number)"), in: directory.path("work\(number)")
            )
            try FileManager.default.moveItem(at: URL(filePath: made.string), to: directory.path("b.\(format.rawValue).00\(number)"))
        }
        for (number, count) in [(1, 2), (2, 3), (4, 5)] {
            let path = directory.filePath("b.\(format.rawValue).00\(number)")
            let archive = try Archive.open(path)
            #expect(try await archive.catalog().filter { $0.kind == .file }.count == count, "\(number)")
            #expect(archive.volumePaths == [path])
            archive.close()
            #expect(number == 1 || ArchiveVolumeSet(of: path) == nil)
        }
    }

    /// A tar's part that starts with an entry's header is still a part.
    @Test func tarPartsStartingAtHeaders() async throws {
        try #require(VolumeFixtures.Format.tar.writer != nil, "no bsdtar here")
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let made = try VolumeFixtures.make(.tar, .init(files: 8, size: 512), source: directory.path("source"), in: directory.path("work"))
        try FileManager.default.moveItem(at: URL(filePath: made.string), to: directory.path("t.tar"))
        // The folder's header, then a header and a block for each file.
        try Self.split("t.tar", size: 512 * 3, in: directory)
        for part in ["t.tar.001", "t.tar.002", "t.tar.003"] {
            let archive = try Archive.open(directory.filePath(part))
            #expect(try await archive.catalog().filter { $0.kind == .file }.count == 8, "\(part)")
            archive.close()
        }
    }

    // MARK: Names

    @Test func volumeSets() {
        func key(_ path: String) -> String? { ArchiveVolumeSet(of: FilePath(path))?.key }
        #expect(key("/none/a.7z.001") != nil && key("/none/a.7z.001") == key("/none/a.7z.012") && key("/none/a.7z.001") == key("/none/a.7z.1000"))
        #expect(key("/none/a.7z.001") != key("/none/b.7z.001") && key("/none/a.7z.001") != key("/other/a.7z.001"))
        #expect(key("/none/a.z01") == key("/none/a.z100") && key("/none/a.zx01") != key("/none/a.z01"))
        #expect(key("/none/a.zip") == nil && key("/none/a.7z") == nil && key("/none/a.tar.gz") == nil)
        #expect(ArchiveVolumeSet.isSame("/none/a.zip", "/none/a.z03") && ArchiveVolumeSet.isSame("/none/a.z03", "/none/a.zip"))
        #expect(!ArchiveVolumeSet.isSame("/none/a.zip", "/none/b.z03") && !ArchiveVolumeSet.isSame("/none/a.zip", "/none/a.7z.001"))
        #expect(ArchiveVolumeSet.isSame("/none/a.zip", "/none/a.zip") && ArchiveVolumeSet.isSame("/none/a.zip", "/none/./x/../a.z01"))
        #expect(ArchiveVolumeSet.unique(["/none/a.z02", "/none/x.zip", "/none/a.zip", "/none/b.7z.002", "/none/b.7z.001", "/none/x.zip"])
            == ["/none/a.z02", "/none/x.zip", "/none/b.7z.002", "/none/x.zip"])
        #expect(ArchiveVolumeSet.unique(["/none/a.zip", "/none/a.z01"]) == ["/none/a.zip"])
        #expect(ArchiveExpansion.folderName(for: "/a/site.tar.gz.001") == "site" && ArchiveExpansion.folderName(for: "/a/b.7z.012") == "b")
        #expect(ArchiveExpansion.folderName(for: "/a/b.z03") == "b" && ArchiveExpansion.folderName(for: "/a/b.zx100") == "b")
        #expect(Archive.decompressedName(for: "/a/notes.txt.gz.001") == "notes.txt" && Archive.decompressedName(for: "/a/data.001") == "data.001.out")
    }

    /// Numbered LHA archives are archives: LHA's entries start as the archives do, so by how the first one ends. A cabinet in
    /// parts finds the others of its set by the name the parts make.
    @Test func numberedLhaAndCabinetSets() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for (number, name) in [(1, "h2_lh5"), (2, "h0_lh0")] {
            try FileManager.default.copyItem(at: TestData.file(set: "lha-samples", name: "test/archives/lha_unix114i/\(name).lzh"), to: directory.path("b.lzh.00\(number)"))
        }
        for number in 1...2 {
            let archive = try Archive.open(directory.filePath("b.lzh.00\(number)"))
            #expect(archive.format == .lha && archive.volumePaths == [directory.filePath("b.lzh.00\(number)")])
            #expect(try await archive.verify().isEmpty)
        }
        let cabinet = try Data(contentsOf: TestData.file(set: "cabinet-samples", name: "Feb2010_X3DAudio_x86.cab"))
        try cabinet.write(to: directory.path("a.cab"))
        let names = try await Archive.open(directory.filePath("a.cab")).catalog().map(\.path.description)
        try Self.split("a.cab", size: 9_000, in: directory)
        let archive = try Archive.open(directory.filePath("a.cab.002"))
        #expect(archive.format == .cabinet && archive.volumePaths.count == 3 && archive.problems.isEmpty)
        #expect(try await archive.catalog().map(\.path.description) == names)
    }

    /// `NAME.z05` is RAR's when `NAME.rar` is there and `NAME.zip` isn't.
    @Test func ambiguousNames() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let part = directory.filePath("a.z05"), rar = directory.filePath("a.rar"), zip = directory.filePath("a.zip")
        #expect(ArchiveVolumeSet.isSame(part, zip) && !ArchiveVolumeSet.isSame(part, rar))
        try Data([1]).write(to: directory.path("a.rar"))
        #expect(ArchiveVolumeSet.isSame(part, rar) && !ArchiveVolumeSet.isSame(part, zip))
        try Data([1]).write(to: directory.path("a.zip"))
        #expect(ArchiveVolumeSet.isSame(part, zip) && !ArchiveVolumeSet.isSame(part, rar))
    }

    /// A whole `NAME.zip` is its own archive, whatever `NAME.z01` was left beside it; and a set is one set, however the
    /// paths of its files are written.
    @Test func strayDisksAndSpellings() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try Data([1]).write(to: directory.path("f"))
        try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "a.zip", "f"], in: directory.url)
        try Data([0x50, 0x4B, 7, 8, 0]).write(to: directory.path("a.z01"))
        let stray = directory.filePath("a.z01"), whole = directory.filePath("a.zip")
        #expect(!ArchiveVolumeSet.isSame(stray, whole))
        #expect(ArchiveVolumeSet.unique([stray, whole]) == [stray, whole] && ArchiveVolumeSet.unique([whole, stray]) == [whole, stray])
        for name in ["b.7z.001", "b.7z.002"] { try Data([1]).write(to: directory.path(name)) }
        let parts = [directory.filePath("b.7z.001"), directory.filePath("./b.7z.002"), directory.filePath("../\(directory.url.lastPathComponent)/b.7z.001")]
        #expect(ArchiveVolumeSet.unique(parts) == [parts[0]] && ArchiveVolumeSet.isSame(parts[1], parts[2]))
        try FileManager.default.createSymbolicLink(at: directory.path("link"), withDestinationURL: directory.url)
        #expect(ArchiveVolumeSet.isSame(parts[0], directory.filePath("link/b.7z.002")))
    }

    /// A RAR5 archive ends with a header that says so: a set that ends before it is missing its last part, though every
    /// file in what's there is whole.
    @Test func rarWithoutItsEnd() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = try Data(contentsOf: TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_multiple_files.rar"))
        let half = bytes.count - 8
        try bytes[..<half].write(to: directory.path("r.rar.001"))
        try bytes[half...].write(to: directory.path("r.rar.002"))
        let whole = try Archive.open(directory.filePath("r.rar.001"))
        #expect(whole.problems.isEmpty)
        #expect(try await whole.verify().isEmpty)
        whole.close()
        try FileManager.default.removeItem(at: directory.path("r.rar.002"))
        let cut = try Archive.open(directory.filePath("r.rar.001"))
        defer { cut.close() }
        #expect(cut.problems.map(\.error.message) == [ArchiveError.missingVolume(directory.filePath("r.rar.002")).message])
        #expect(try await cut.verify().count == 1)
        // RAR's own last volume, cut there.
        let volumes = (1...4).map { "test_read_format_rar5_multiarchive_solid.part0\($0).rar" }
        for name in volumes {
            let bytes = try Data(contentsOf: TestData.file(set: "rar-samples", name: "libarchive-test/" + name))
            try (name == volumes[3] ? bytes.dropLast(8) : bytes).write(to: directory.path(name))
        }
        let set = try Archive.open(directory.filePath(volumes[0]))
        defer { set.close() }
        #expect(set.problems.map(\.error.message) == [ArchiveError.shortVolume(directory.filePath(volumes[3])).message])
    }

    // MARK: Quarantine

    /// StuffIt's own split files, which their headers name: any one's quarantine is the file's.
    @Test(.enabled(if: ExtendedAttributes.isSupported, "no extended attributes here")) func quarantineOfStuffItParts() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for number: UInt8 in [1, 2] {
            // 200 bytes of data fork, 100 in each part.
            var part = Data([0xB0, 0x56, 0, number, 4] + Array("note".utf8)) + Data(count: 59) + Data("TEXTttxt".utf8) + Data(count: 14)
            part += [0, 0, 0, 200] + Data(count: 6) + Data(repeating: number, count: 100)
            try part.write(to: directory.path("n.\(number)"))
        }
        try ExtendedAttributes.set("com.apple.quarantine", to: Array("0083;66000000;Safari;".utf8), onItemAt: directory.filePath("n.2").string)
        let archive = try Archive.open(directory.filePath("n.1"))
        #expect(archive.volumePaths == [directory.filePath("n.1"), directory.filePath("n.2")])
        archive.close()
        let result = try await ArchiveExpansion.expand(directory.filePath("n.1"))
        #expect(try Data(contentsOf: URL(filePath: result.path.string)).count == 200)
        #expect(Quarantine(copyingFrom: result.path) != nil)
    }

    /// Any part's quarantine is the whole's, whichever part was opened.
    @Test(.enabled(if: ExtendedAttributes.isSupported, "no extended attributes here"), arguments: [VolumeFixtures.Format.tarGz, .sevenZip, .zip])
    func quarantineOfAnyPart(format: VolumeFixtures.Format) async throws {
        try #require(format.writer != nil, "no writer of \(format.rawValue) here")
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let made = try VolumeFixtures.make(format, .init(files: 3, size: 20_000), source: directory.path("source"), in: directory.path("work"))
        let name = made.lastComponent!.string
        try FileManager.default.moveItem(at: URL(filePath: made.string), to: directory.path(name))
        let parts = try Self.split(name, size: 200, in: directory)
        try #require(parts.count > 2)
        let value = Array("0083;66000000;Safari;".utf8)
        try ExtendedAttributes.set("com.apple.quarantine", to: value, onItemAt: directory.filePath(parts[1]).string)
        let result = try await ArchiveExpansion.expand(directory.filePath(parts[0]))
        #expect(Quarantine(copyingFrom: result.path.appending("f0")) != nil)
    }
}
