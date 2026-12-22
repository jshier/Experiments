import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Testing

private extension TemporaryDirectory {
    /// `name` in the directory, as a `FilePath`.
    func filePath(_ name: String) -> FilePath { FilePath(path(name).path(percentEncoded: false)) }
}

/// Archives cut into volumes: read in pieces, whatever the cuts go through.
@Suite(.diskLifetimes, .fixtures)
struct SplitTests {
    /// `file` as parts of `size` bytes (the last the rest).
    static func parts(_ file: MappedFile, size: Int) -> MappedParts {
        MappedParts(stride(from: 0, to: file.count, by: size).map { .init(file: file, range: $0..<min($0 + size, file.count)) })
    }

    /// `parts` opens as `whole` did, decodes to the same CRCs, and gives the same contents.
    static func check(_ parts: MappedParts, like whole: SevenZipArchive, password: String?, contents: Bool, _ comment: String) async throws {
        let archive = try SevenZipArchive(parts: parts, path: whole.path, password: password)
        #expect(archive.entries == whole.entries, "\(comment)")
        #expect(archive.independentRunCounts() == whole.independentRunCounts(), "\(comment)")
        let failures = try await archive.verify()
        #expect(failures.isEmpty, "\(comment): \(failures.first.map { "\($0)" } ?? "")")
        if contents {
            for (entry, other) in zip(archive.entries, whole.entries) where entry.kind == .file {
                #expect(try archive.contents(of: entry) == whole.contents(of: other), "\(comment): \(entry.path)")
            }
        }
    }

    /// Places a small archive can be cut in two: its signature, header, pack streams, and the streams' own headers. Every
    /// one of them in the bulk tests.
    @Test(arguments: [("small", 9), ("small-ppmd", 41), ("small-bcj2", 11), ("small-copy", 5)])
    func cuts(name: String, step: Int) async throws {
        try await Self.checkCuts(name, step: step)
    }

    static func checkCuts(_ name: String, step: Int) async throws {
        let file = try MappedFile(path: Fixtures.path("\(name).7z"))
        let whole = try Fixtures.archive(name)
        for cut in stride(from: 1, to: file.count, by: step) {
            let parts = MappedParts([.init(file: file, range: 0..<cut), .init(file: file, range: cut..<file.count)])
            try await Self.check(parts, like: whole, password: nil, contents: false, "\(name) cut at \(cut)")
        }
    }

    /// Parts smaller than anything read whole.
    @Test(arguments: ["small", "small-ppmd", "small-bcj2", "small-copy"])
    func tinyParts(name: String) async throws {
        let file = try MappedFile(path: Fixtures.path("\(name).7z"))
        let whole = try Fixtures.archive(name)
        for size in [1, 7, 15, 16, 100] {
            try await Self.check(Self.parts(file, size: size), like: whole, password: nil, contents: true, "\(name) in parts of \(size)")
        }
    }

    /// An encrypted header and data, in parts that cut every cipher block.
    @Test func encryptedHeader() async throws {
        let file = try MappedFile(path: Fixtures.path("small-aes-header.7z"))
        let whole = try Fixtures.archive("small-aes-header", password: Fixtures.password)
        for size in [5, 16, 33] {
            try await Self.check(Self.parts(file, size: size), like: whole, password: Fixtures.password, contents: true, "parts of \(size)")
        }
    }

    /// LZMA2 blocks (split among workers, their chunks' headers cut), BCJ2's four streams, AES, and stored files, in parts
    /// smaller and larger than what's gathered around a cut.
    @Test(arguments: ["lzma2-blocks", "filter-bcj2", "aes-copy", "copy"], [997, 70_001, 131_072, 400_000])
    func largerArchives(name: String, size: Int) async throws {
        let password = name.hasPrefix("aes") ? Fixtures.password : nil
        let file = try MappedFile(path: Fixtures.path("\(name).7z"))
        try await Self.check(Self.parts(file, size: size), like: Fixtures.archive(name, password: password), password: password, contents: false, "\(name), \(size)")
    }

    @Test func splitsLZMA2Blocks() throws {
        #expect(try Fixtures.archive("lzma2-blocks").independentRunCounts().contains { $0 > 1 })
    }

    // MARK: Files

    /// 7-Zip's own set, from any of its volumes: the tree it was made from.
    @Test(arguments: 1...3) func fromAnyVolume(number: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try SevenZipArchive(path: Fixtures.path("multi.7z.00\(number)"))
        #expect(archive.volumes.map { $0.lastComponent!.string } == ["multi.7z.001", "multi.7z.002", "multi.7z.003"])
        #expect(archive.entries.contains { $0.kind == .file && $0.size > 0 })
        #expect(try await archive.verify().isEmpty)
        let (summary, _) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty && summary.report.files == archive.entries.count { $0.kind == .file })
    }

    /// Copies of the set's volumes: `names` for the volumes at the same positions (`nil`: left out).
    private func copies(_ names: [Int: String], in directory: TemporaryDirectory) throws {
        for (number, name) in names {
            try FileManager.default.copyItem(at: Fixtures.url("multi.7z.00\(number)"), to: directory.path(name))
        }
    }

    @Test func missingVolumes() throws {
        for (missing, opened, reported) in [(1, "2", 1), (2, "1", 2), (2, "3", 2), (3, "1", 3), (3, "2", 3)] {
            let directory = try TemporaryDirectory(prefix: "Native7zTests")
            defer { directory.remove() }
            try copies([1: "m.7z.001", 2: "m.7z.002", 3: "m.7z.003"].filter { $0.key != missing }, in: directory)
            #expect(throws: SevenZipError.missingVolume(directory.filePath("m.7z.00\(reported)").string), "\(missing), \(opened)") {
                _ = try SevenZipArchive(path: directory.filePath("m.7z.00\(opened)"))
            }
        }
    }

    /// Swapped volumes, and one cut short: damage, the odd one named.
    @Test func damagedSets() throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        try copies([1: "s.7z.002", 2: "s.7z.001", 3: "s.7z.003"], in: directory)
        #expect(throws: SevenZipError.notA7zArchive) { _ = try SevenZipArchive(path: directory.filePath("s.7z.001")) }
        try copies([1: "c.7z.001", 2: "c.7z.002", 3: "c.7z.003"], in: directory)
        let short = try Data(contentsOf: directory.path("c.7z.002")).dropLast(1)
        try (short).write(to: directory.path("c.7z.002"))
        // A byte short, the header lies past the end: the short volume's named, not one after the last.
        #expect(throws: SevenZipError.shortVolume(directory.filePath("c.7z.002").string)) {
            _ = try SevenZipArchive(path: directory.filePath("c.7z.001"))
        }
        // With as many bytes back at the end, the header isn't where it was.
        try (Data(contentsOf: directory.path("c.7z.003")) + [0]).write(to: directory.path("c.7z.003"))
        do throws(SevenZipError) {
            _ = try SevenZipArchive(path: directory.filePath("c.7z.001"))
            Issue.record("a damaged set opened")
        } catch {
            #expect("\(error)".contains("c.7z.002") && "\(error)".contains("damaged"), "\(error)")
        }
    }

    /// Volumes of any sizes (`7zz -v300 -v500`), and files numbered after the archive's end: right, without them.
    @Test func unevenAndExtraVolumes() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try Data(contentsOf: Fixtures.url("small.7z")), whole = try Fixtures.archive("small")
        let cuts = [0, 300, 400, bytes.count]
        for (index, (start, end)) in zip(cuts, cuts.dropFirst()).enumerated() {
            try bytes[start..<end].write(to: directory.path("u.7z.00\(index + 1)"))
        }
        try bytes.write(to: directory.path("u.7z.004"))
        try bytes.prefix(100).write(to: directory.path("u.7z.005"))
        let archive = try SevenZipArchive(path: directory.filePath("u.7z.001"))
        #expect(archive.entries == whole.entries)
        #expect(archive.volumes.map(\.lastComponent?.string) == ["u.7z.001", "u.7z.002", "u.7z.003"])
        #expect(try await archive.verify().isEmpty)
    }

    /// Whole archives named as volumes are what they are: numbered backups.
    @Test func independentArchives() throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        try FileManager.default.copyItem(at: Fixtures.url("small.7z"), to: directory.path("b.7z.001"))
        try FileManager.default.copyItem(at: Fixtures.url("anti.7z"), to: directory.path("b.7z.002"))
        #expect(try SevenZipArchive(path: directory.filePath("b.7z.001")).entries == Fixtures.archive("small").entries)
        #expect(try SevenZipArchive(path: directory.filePath("b.7z.002")).entries == Fixtures.archive("anti").entries)
        #expect(try SevenZipArchive(path: directory.filePath("b.7z.002")).volumes == [directory.filePath("b.7z.002")])
    }

    /// More volumes than a process may have open, their numbers past 999.
    @Test func thousandsOfVolumes() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try Data(contentsOf: Fixtures.url("small-copy.7z"))
        for (index, byte) in bytes.enumerated() {
            try Data([byte]).write(to: directory.path("t.7z.\(String(repeating: "0", count: max(0, 3 - String(index + 1).count)))\(index + 1)"))
        }
        let archive = try SevenZipArchive(path: directory.filePath("t.7z.1100"))
        #expect(archive.volumes.count == bytes.count)
        #expect(try await archive.verify().isEmpty)
    }
}

/// Every archive in parts, every coder and cipher.
@Suite(.bulk, .diskLifetimes, .fixtures)
struct SplitBulkTests {
    @Test(arguments: ["small", "small-ppmd", "small-bcj2", "small-copy"]) func everyCut(name: String) async throws {
        try await SplitTests.checkCuts(name, step: 1)
    }

    @Test(arguments: Fixtures.extracted, [4_096, 70_001, 200_000])
    func everyFixture(fixture: (name: String, password: String?), size: Int) async throws {
        let file = try MappedFile(path: Fixtures.path("\(fixture.name).7z"))
        let whole = try Fixtures.archive(fixture.name, password: fixture.password)
        try await SplitTests.check(SplitTests.parts(file, size: size), like: whole, password: fixture.password, contents: false, "\(fixture.name), \(size)")
    }
}
