import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeZip
import Testing

private extension TemporaryDirectory {
    /// `name` in the directory, as a `FilePath`.
    func filePath(_ name: String) -> FilePath { FilePath(path(name).path(percentEncoded: false)) }
}

/// Split archives: sets Info-ZIP and 7-Zip made (TestData/nativezip-split, Fixtures/split/make-fixtures.sh), and every
/// kind of archive cut anywhere.
@Suite(.diskLifetimes) struct SplitTests {
    static let set = "nativezip-split"
    static func path(_ name: String) throws -> FilePath { try FilePath(TestData.file(set: set, name: name).path(percentEncoded: false)) }

    /// The sets, with a middle and a first volume to open each from.
    static let sets: [(last: String, others: [String])] = [
        ("deflated.zip", ["deflated.z01", "deflated.z05"]), ("stored.zip", ["stored.z02"]), ("encrypted.zip", ["encrypted.z03"]),
        ("zip64.zip", ["zip64.z01", "zip64.z09"]), ("one.zip", []),
        ("raw.zip.001", ["raw.zip.002", "raw.zip.009"]), ("raw-aes.zip.001", ["raw-aes.zip.004"]), ("raw-stored.zip.001", ["raw-stored.zip.003"]),
    ]

    /// Each set, from any of its volumes: every file as the tree has it, read, verified, and extracted.
    @Test(arguments: sets) func reads(set: (last: String, others: [String])) async throws {
        let manifest = try Dictionary(uniqueKeysWithValues: TabSeparated.rows(contentsOf: TestData.file(set: Self.set, name: "manifest.tsv")).map { ($0[0], $0[2]) })
        for name in [set.last] + set.others {
            let archive = try ZipArchive(path: Self.path(name))
            #expect(archive.volumePaths.count > 1 || name == "one.zip")
            #expect(try archive.volumePaths.contains(Self.path(name)))
            let failures = try await archive.verify(password: "secret")
            #expect(failures.isEmpty, "\(name): \(failures.first.map { "\($0)" } ?? "")")
            let files = archive.entries.filter { $0.kind == .file }
            #expect(files.count == (name == "one.zip" ? 120 : manifest.count))
            for entry in files {
                #expect(try sha256(archive.contents(of: entry, password: "secret")) == manifest[entry.path], "\(name): \(entry.path)")
            }
        }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = ZipExtractionOptions()
        options.password = "secret"
        let archive = try ZipArchive(path: Self.path(set.last))
        let summary = try await archive.extract(to: directory.filePath("out"), options: options)
        #expect(summary.failures.isEmpty)
        for entry in archive.entries where entry.kind == .file {
            #expect(try sha256(Data(contentsOf: directory.path("out/\(entry.path)"))) == manifest[entry.path], "\(entry.path)")
        }
    }

    private func sha256(_ data: Data) -> String {
        var hash = SHA256()
        data.withUnsafeBytes { hash.update(RawSpan(_unsafeBytes: $0)) }
        let digest = hash.finalize()
        return (0..<32).map { String(format: "%02x", digest[$0]) }.joined()
    }

    /// More disks than two digits number, and a password refused in a set.
    @Test func hundredDisksAndPasswords() async throws {
        for name in ["hundred.zip", "hundred.z100", "hundred.z07"] {
            let archive = try ZipArchive(path: Self.path(name))
            #expect(archive.volumePaths.count == 104)
            #expect(try await archive.verify().isEmpty)
        }
        for name in ["encrypted.zip", "raw-aes.zip.001"] {
            let archive = try ZipArchive(path: Self.path(name))
            let failures = try await archive.verify(password: "wrong")
            #expect(failures.count == archive.entries.count { $0.isEncrypted && $0.kind != .directory }, "\(name)")
            #expect(try await archive.verify().allSatisfy { if case .passwordRequired = $0.error { true } else { false } })
        }
    }

    // MARK: Cuts

    /// An archive's bytes in parts of `size`, read as the whole is.
    static func check(_ name: String, sizes: [Int]) async throws {
        let url = try TestData.file(set: "nativezip-formats", name: name)
        let whole = try ZipArchive(url: url)
        let file = try MappedFile(path: whole.path)
        for size in sizes {
            let parts = MappedParts(stride(from: 0, to: file.count, by: size).map { .init(file: file, range: $0..<min($0 + size, file.count)) })
            let archive = try ZipArchive(parts: parts, path: whole.path)
            #expect(archive.entries.map(\.path) == whole.entries.map(\.path) && archive.entries.map(\.localHeaderOffset) == whole.entries.map(\.localHeaderOffset))
            let failures = try await archive.verify(password: "secret")
            #expect(failures.isEmpty, "\(name) in parts of \(size): \(failures.first.map { "\($0)" } ?? "")")
        }
    }

    /// Every method and cipher, cut everywhere: parts smaller than a header, a cipher's block, or a decoder's unit.
    @Test(arguments: [
        "bzip2.zip", "lzma.zip", "xz.zip", "deflate64.zip", "zstd.zip", "zipcrypto.zip", "bsdtar-traditional.zip", "bsdtar-aes128.zip",
        "bsdtar-aes256.zip", "prefixed.zip", "prefixed-adjusted.zip",
    ]) func methods(name: String) async throws {
        try await Self.check(name, sizes: [1, 7, 16, 1_000])
    }

    /// Entries of several output chunks, and of several fills of the staged input.
    @Test(arguments: ["large-zipcrypto-stored.zip", "large-aes256-store.zip", "deflate64-large.zip", "zstd-large.zip", "lzma-large.zip"])
    func largeEntries(name: String) async throws {
        try await Self.check(name, sizes: [70_001, 1_000_000])
    }

    /// A small archive cut in two at every place: headers, names, the directory, the end record.
    @Test func everyCut() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for (name, text) in [("a.txt", SampleBytes.text(900, seed: 1)), ("b.bin", SampleBytes.random(40, seed: 2)), ("c", [])] {
            try Data(text).write(to: directory.path(name))
        }
        try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "a.zip", "a.txt", "b.bin", "c"], in: directory.url)
        let file = try MappedFile(path: directory.filePath("a.zip"))
        var decoder = ZipDecoder()
        for cut in 1..<file.count {
            let archive = try ZipArchive(parts: MappedParts([.init(file: file, range: 0..<cut), .init(file: file, range: cut..<file.count)]), path: directory.filePath("a.zip"))
            #expect(archive.entries.count == 3)
            for entry in archive.entries {
                var count = 0
                try archive.contents(of: entry, using: &decoder) { count += $0.byteCount }
                #expect(count == entry.uncompressedSize, "cut at \(cut): \(entry.path)")
            }
        }
    }

    // MARK: Sets with something wrong

    /// Links to a set's volumes in a directory, without those in `missing`.
    private func copies(_ prefix: String, without missing: Set<String> = [], in directory: TemporaryDirectory) throws {
        let source = TestData.directory(set: Self.set)
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path(percentEncoded: false)) where name.hasPrefix(prefix + ".") && !missing.contains(name) {
            try FileManager.default.copyItem(at: source.appending(path: name), to: directory.path(name))
        }
    }

    @Test(arguments: [
        ("deflated", "deflated.z03", "deflated.zip", "deflated.z03"), ("deflated", "deflated.z01", "deflated.z02", "deflated.z01"),
        ("deflated", "deflated.zip", "deflated.z02", "deflated.zip"), ("zip64", "zip64.z01", "zip64.zip", "zip64.z01"),
        ("raw", "raw.zip.001", "raw.zip.002", "raw.zip.001"), ("raw", "raw.zip.004", "raw.zip.001", "raw.zip.004"),
        ("raw", "raw.zip.009", "raw.zip.003", "raw.zip.009"),
    ]) func missingVolumes(prefix: String, missing: String, opened: String, reported: String) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try copies(prefix, without: [missing], in: directory)
        #expect(throws: ZipError.missingVolume(directory.filePath(reported).string)) { _ = try ZipArchive(path: directory.filePath(opened)) }
    }

    /// Whole archives are what they are, whatever they're named and beside: numbered backups, a `.zip` beside another's
    /// `.z01`. Ones whose end record isn't their end look for the set.
    @Test func independentArchives() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let formats = "nativezip-formats"
        for (source, name) in [("bzip2.zip", "b.zip.001"), ("xz.zip", "b.zip.002"), ("lzma.zip", "c.zip")] {
            try FileManager.default.copyItem(at: TestData.file(set: formats, name: source), to: directory.path(name))
        }
        try Data([1, 2, 3]).write(to: directory.path("c.z01"))
        for name in ["b.zip.001", "b.zip.002", "c.zip"] {
            let archive = try ZipArchive(path: directory.filePath(name))
            #expect(archive.volumePaths == [directory.filePath(name)], "\(name)")
        }
        #expect(throws: ZipError.notAZipArchive) { _ = try ZipArchive(path: directory.filePath("c.z01")) }
    }

    /// A set whose first part holds a whole stored archive near its end: the set's own directory is read.
    @Test func partsHoldingAnArchive() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let zip = try #require(ExternalTool.systemTool("zip"))
        try Data(SampleBytes.random(5_000, seed: 3)).write(to: directory.path("inner.bin"))
        try ExternalTool.run(zip, ["-q", "-0", "inner.zip", "inner.bin"], in: directory.url)
        try Data(SampleBytes.random(9_000, seed: 4)).write(to: directory.path("other.bin"))
        try ExternalTool.run(zip, ["-q", "-0", "outer.zip", "inner.zip", "other.bin"], in: directory.url)
        let bytes = try Data(contentsOf: directory.path("outer.zip"))
        try bytes[..<6_000].write(to: directory.path("set.zip.001"))
        try bytes[6_000...].write(to: directory.path("set.zip.002"))
        for name in ["set.zip.001", "set.zip.002"] {
            let archive = try ZipArchive(path: directory.filePath(name))
            #expect(archive.entries.map(\.path) == ["inner.zip", "other.bin"], "\(name)")
            #expect(try await archive.verify().isEmpty)
        }
    }

    /// `outer.zip` in the directory: stored archives one after another, as a folder of documents is. The places each ends.
    private func storedArchives(count: Int, size: Int, in directory: TemporaryDirectory) throws -> [Int] {
        let zip = try #require(ExternalTool.systemTool("zip"))
        var names: [String] = []
        for index in 0..<count {
            let name = "d\(index).docx"
            try Data(SampleBytes.random(size, seed: UInt64(index))).write(to: directory.path("body.bin"))
            try ExternalTool.run(zip, ["-q", "-0", "-X", name + ".zip", "body.bin"], in: directory.url)
            try FileManager.default.moveItem(at: directory.path(name + ".zip"), to: directory.path(name))
            names.append(name)
        }
        try ExternalTool.run(zip, ["-q", "-0", "-X", "outer.zip"] + names, in: directory.url)
        let entries = try ZipArchive(path: directory.filePath("outer.zip")).entries
        return entries.map { Int($0.localHeaderOffset) + 30 + $0.path.utf8.count + Int($0.compressedSize) }
    }

    /// Opened from any of `files`, the set is reported or right: `count` entries, every one checked. Whether it was right.
    @discardableResult
    private func isReportedOrRight(_ files: [String], count: Int, in directory: TemporaryDirectory, _ comment: String) async throws -> Bool {
        var opened = 0
        for name in files {
            guard let archive = try? ZipArchive(path: directory.filePath(name)) else { continue }
            opened += 1
            let failures = try await archive.verify()
            #expect(archive.entries.count == count && failures.isEmpty, "\(comment), from \(name): \(archive.entries.count) entries")
        }
        #expect(opened == 0 || opened == files.count, "\(comment)")
        return opened > 0
    }

    /// Archives stored in a set never stand for the set, whichever of its files is missing, cut short, or of another set.
    @Test func damagedSetsOfArchives() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try storedArchives(count: 12, size: 5_000, in: directory)
        let bytes = try Data(contentsOf: directory.path("outer.zip"))
        let files = stride(from: 0, to: bytes.count, by: 15_000).enumerated().map { (name: "s.zip.00\($0.offset + 1)", bytes: bytes[$0.element..<min($0.element + 15_000, bytes.count)]) }
        func write(_ files: [(name: String, bytes: Data)]) throws -> TemporaryDirectory {
            let made = try TemporaryDirectory()
            for file in files { try file.bytes.write(to: made.path(file.name)) }
            return made
        }
        for (index, file) in files.enumerated() {
            let without = try write(files.filter { $0.name != file.name })
            defer { without.remove() }
            #expect(try await !isReportedOrRight(files.map(\.name).filter { $0 != file.name }, count: 12, in: without, "without \(file.name)"))
            for size in [0, 5_190, file.bytes.count - 1] where size < file.bytes.count {
                var cut = files
                cut[index].bytes = file.bytes.prefix(size)
                let made = try write(cut)
                defer { made.remove() }
                #expect(try await !isReportedOrRight(files.map(\.name), count: 12, in: made, "\(file.name) cut to \(size)"))
            }
        }
        // Another set's last part, left behind: the archive's still whole, and reads so.
        for extra in [files[1].bytes, files[4].bytes] {
            let made = try write(files + [("s.zip.00\(files.count + 1)", extra)])
            defer { made.remove() }
            #expect(try await isReportedOrRight(files.map(\.name), count: 12, in: made, "an extra part"))
            #expect(try ZipArchive(path: made.filePath("s.zip.001")).volumePaths.count == files.count)
        }
    }

    /// The same, of a set the format describes, whose last file says how many there are.
    @Test func damagedDisksOfArchives() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try storedArchives(count: 30, size: 8_000, in: directory)
        try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-s", "64k", "outer.zip", "--out", "s.zip"], in: directory.url)
        let names = ["s.z01", "s.z02", "s.z03", "s.zip"]
        for name in names {
            let bytes = try Data(contentsOf: directory.path(name))
            try FileManager.default.removeItem(at: directory.path(name))
            #expect(try await !isReportedOrRight(names.filter { $0 != name }, count: 30, in: directory, "without \(name)"))
            for size in [100, 40_000, bytes.count - 1] where size < bytes.count {
                try bytes.prefix(size).write(to: directory.path(name))
                #expect(try await !isReportedOrRight(names, count: 30, in: directory, "\(name) cut to \(size)"))
            }
            try bytes.write(to: directory.path(name))
        }
        #expect(try await isReportedOrRight(names, count: 30, in: directory, "whole"))
    }

    /// A first part that ends exactly where a stored archive does isn't that archive.
    @Test func partsEndingWithAnArchive() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let ends = try storedArchives(count: 5, size: 3_000, in: directory)
        let bytes = try Data(contentsOf: directory.path("outer.zip"))
        for end in ends {
            try bytes[..<end].write(to: directory.path("s.zip.001"))
            try bytes[end...].write(to: directory.path("s.zip.002"))
            for name in ["s.zip.001", "s.zip.002"] {
                let archive = try ZipArchive(path: directory.filePath(name))
                #expect(archive.entries.count == 5 && archive.volumePaths.count == 2, "\(name), cut at \(end)")
            }
            let set = try #require(NumberedParts(fileName: "s.zip.001")).parts(beside: directory.filePath("s.zip.001"))
            #expect(try ZipArchive(path: directory.filePath("s.zip.001"), volumes: set).entries.count == 5, "cut at \(end)")
        }
    }

    /// ZIP64's own disk fields: an entry's (after its sizes and offset, those that are there), the locator's, and the
    /// record's, each with an offset on the disk it names. Built here: Info-ZIP writes no entry whose disk needs 32 bits.
    @Test(arguments: [false, true]) func zip64Disks(hasSizes: Bool) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let contents = Array("contents on disk 1".utf8)
        // Disk 0: nothing but filler. Disk 1: filler, then the entry. Disk 2: the directory. Disk 3: the ends.
        var one = [UInt8](repeating: 0xEE, count: 11)
        let localOffset = UInt64(one.count)
        one.append(0x0403_4B50, as: Byte4.self, .littleEndian)
        for value in [45, 0, 0, 0, 0] as [UInt16] { one.append(value, as: Byte2.self, .littleEndian) }
        let crc = CRC32.checksum(contents.span.bytes)
        for value in [crc, UInt32(contents.count), UInt32(contents.count)] { one.append(value, as: Byte4.self, .littleEndian) }
        for value in [1, 0] as [UInt16] { one.append(value, as: Byte2.self, .littleEndian) }
        one += Array("a".utf8) + contents
        var two = [UInt8](repeating: 0xEE, count: 5)
        let directoryStart = two.count
        two.append(0x0201_4B50, as: Byte4.self, .littleEndian)
        for value in [0x031E, 45, 0, 0, 0, 0] as [UInt16] { two.append(value, as: Byte2.self, .littleEndian) }
        let size: UInt32 = hasSizes ? .max : UInt32(contents.count)
        for value in [crc, size, size] { two.append(value, as: Byte4.self, .littleEndian) }
        for value in [1, hasSizes ? 32 : 16, 0, 0xFFFF, 0] as [UInt16] { two.append(value, as: Byte2.self, .littleEndian) }
        for value in [0, .max] as [UInt32] { two.append(value, as: Byte4.self, .littleEndian) }
        two += Array("a".utf8)
        for value in [1, hasSizes ? 28 : 12] as [UInt16] { two.append(value, as: Byte2.self, .littleEndian) }
        if hasSizes { for _ in 0..<2 { two.append(UInt64(contents.count), as: Byte8.self, .littleEndian) } }
        two.append(localOffset, as: Byte8.self, .littleEndian)
        two.append(1, as: Byte4.self, .littleEndian)
        let directorySize = UInt64(two.count - directoryStart)
        var three: [UInt8] = [0xEE]
        three.append(0x0606_4B50, as: Byte4.self, .littleEndian)
        three.append(44, as: Byte8.self, .littleEndian)
        for value in [45, 45] as [UInt16] { three.append(value, as: Byte2.self, .littleEndian) }
        for value in [3, 2] as [UInt32] { three.append(value, as: Byte4.self, .littleEndian) }
        for value in [1, 1, directorySize, UInt64(directoryStart)] { three.append(value, as: Byte8.self, .littleEndian) }
        three.append(0x0706_4B50, as: Byte4.self, .littleEndian)
        three.append(3, as: Byte4.self, .littleEndian)
        three.append(1, as: Byte8.self, .littleEndian)
        three.append(4, as: Byte4.self, .littleEndian)
        three.append(0x0605_4B50, as: Byte4.self, .littleEndian)
        for value in [0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF] as [UInt16] { three.append(value, as: Byte2.self, .littleEndian) }
        for value in [UInt32.max, .max] { three.append(value, as: Byte4.self, .littleEndian) }
        three.append(0, as: Byte2.self, .littleEndian)
        for (name, bytes) in [("s.z01", [UInt8](repeating: 0xEE, count: 40)), ("s.z02", one), ("s.z03", two), ("s.zip", three)] {
            try Data(bytes).write(to: directory.path(name))
        }
        for name in ["s.zip", "s.z02"] {
            let archive = try ZipArchive(path: directory.filePath(name))
            #expect(archive.entries.map(\.path) == ["a"] && archive.volumePaths.count == 4)
            let entry = try #require(archive.entries.first)
            #expect(entry.localHeaderOffset == 40 + localOffset)
            #expect(try archive.contents(of: entry) == Data(contents))
        }
    }

    /// Records that name disks there aren't, or offsets past the parts: errors, never a trap.
    @Test func hostileDisks() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try copies("deflated", in: directory)
        let original = try Data(contentsOf: directory.path("deflated.zip"))
        let end = original.count - 22
        func open(_ change: (inout Data) -> Void) throws {
            var bytes = original
            change(&bytes)
            try bytes.write(to: directory.path("deflated.zip"))
            _ = try ZipArchive(path: directory.filePath("deflated.zip"))
        }
        try open { _ in }
        // One disk more than there are; the directory on one that isn't there, or past its disk's end.
        #expect(throws: ZipError.missingVolume(directory.filePath("deflated.z10").string)) { try open { $0[end + 4] = 12 } }
        #expect(throws: ZipError.self) { try open { $0[end + 6] = 11 } }
        #expect(throws: ZipError.self) { try open { $0[end + 19] = 0xFE } }
        // An entry on a disk that isn't there (the directory's first entry: its disk is at 34).
        let directoryStart = original.firstRange(of: Data([0x50, 0x4B, 1, 2]))!.lowerBound
        #expect(throws: ZipError.self) { try open { $0[directoryStart + 34] = 200 } }
        #expect(throws: ZipError.self) { try open { $0[directoryStart + 45] = 0xFE } }
    }
}
