import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Testing

@Suite(.diskLifetimes)
struct ExtractionTests {
    /// Folders, data forks, resource forks (small, gathered; large, appended in pieces), Finder info, dates: the tree
    /// read back attribute by attribute.
    @Test func tree() async throws {
        let big = (0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
        var withFork = ClassicWriter.file("both", data: Array("data".utf8), resource: Array(repeating: 0xAB, count: 300))
        withFork.type = 0x4150_504C // APPL
        withFork.flags = 0x2000
        let items = [
            withFork, ClassicWriter.folder("Folder"), ClassicWriter.file("big fork", data: [], resource: big),
            ClassicWriter.file("big data", data: big), ClassicWriter.end, ClassicWriter.file("empty", data: []),
        ]
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(ClassicWriter.archive(items)) { archive in
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
            #expect(summary.failures.isEmpty)
            #expect(summary.report.resourceForkBytes == 300 + big.count)
        }
        let tree = try readTree(out, including: [.contents, .attributes, .modification])
        #expect(Set(tree.keys) == ["both", "Folder", "Folder/big fork", "Folder/big data", "empty"])
        #expect(tree["both"]?.contents == Array("data".utf8))
        #expect(tree["both"]?.attributes?["com.apple.ResourceFork"] == TestDisk.current.kept(Array(repeating: 0xAB, count: 300), .extendedAttributes))
        let finderInfo = tree["both"]?.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) }
        #expect(finderInfo == TestDisk.current.kept(Array("APPLttxt".utf8) + [0x20, 0x00], .extendedAttributes))
        #expect(tree["Folder/big fork"]?.contents == [] && tree["Folder/big fork"]?.attributes?["com.apple.ResourceFork"] == TestDisk.current.kept(big, .extendedAttributes))
        #expect(tree["Folder/big data"]?.contents == big && tree["Folder/big data"]?.attributes?["com.apple.ResourceFork"] == nil)
        #expect(tree["empty"]?.contents == [])
        // 0xB000_0000 seconds since 1904, local time: the same instant `Timestamp(macLocal:)` gives.
        let expected = try #require(Timestamp(macLocal: 0xB000_0000))
        #expect(tree["both"]?.modification?.seconds == Int(expected.seconds))
    }

    /// Paths as the walk keeps them: nested folders, a sibling after a folder ends, a folder whose name can't name an
    /// item (`..`: "Untitled"), `/` in a name (`:`), a folder left open at the archive's end.
    @Test func paths() async throws {
        let items = [
            ClassicWriter.folder("A"), ClassicWriter.folder("B"), ClassicWriter.file("1", data: [1]), ClassicWriter.end,
            ClassicWriter.file("2", data: [2]), ClassicWriter.end, ClassicWriter.file("3", data: [3]), ClassicWriter.folder(".."),
            ClassicWriter.file("a/b", data: [4]), ClassicWriter.end, ClassicWriter.folder("C"), ClassicWriter.file("5", data: [5]),
        ]
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(ClassicWriter.archive(items)) { archive in
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
            #expect(summary.failures.isEmpty)
            let expected = ["A", "A/B", "A/B/1", "A/2", "3", "Untitled", "Untitled/a:b", "C", "C/5"]
            #expect(archive.entries.map(\.path) == expected)
            #expect(try Set(readTree(out).keys) == Set(expected))
        }
    }

    /// A fork failing its CRC fails its file, which is removed; the others are written (failures recorded).
    @Test func failures() async throws {
        var wrong = ClassicWriter.file("wrong", data: [1, 2, 3])
        wrong.dataCRC = 0x1234
        var unknown = ClassicWriter.file("unknown", data: [1])
        unknown.dataMethod = 4
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(ClassicWriter.archive([wrong, ClassicWriter.file("fine", data: [4]), unknown])) { archive in
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.map(\.error) == [
                .crcMismatch("wrong", expected: 0x1234, actual: UInt32(CRC16ARC.checksum([1, 2, 3].span))), .unsupportedMethod(.other(4), "unknown"),
            ])
        }
        #expect(try Set(readTree(out).keys) == ["fine"])
        // Stopping at the first failure, the error names the entry too.
        try await withArchive(ClassicWriter.archive([unknown])) { archive in
            let destination = FilePath(directory.url.appending(path: "stopped").path(percentEncoded: false))
            do throws(StuffItError) {
                try await archive.extract(to: destination)
                Issue.record("extracted")
            } catch {
                #expect(error == .unsupportedMethod(.other(4), "unknown"), "\(error)")
            }
        }
    }
}

@Suite(.diskLifetimes, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct CorpusExtractionTests {
    /// The icon collection extracted: every file's forks as `contents(of:fork:)` decodes them.
    @Test func icons() async throws {
        let archive = try StuffItArchive(path: StuffItSamples.path("archive.org-mg-icons/dilbert_icons.sit"))
        defer { archive.close() }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(summary.failures.isEmpty)
        let tree = try readTree(out, including: [.contents, .attributes])
        for entry in archive.entries where entry.kind == .file {
            let data = try await archive.contents(of: entry)
            let resource = try await archive.contents(of: entry, fork: .resource)
            #expect(tree[entry.path]?.contents == data, "\(entry.path)")
            #expect(tree[entry.path]?.attributes?["com.apple.ResourceFork"] == (resource.isEmpty ? nil : TestDisk.current.kept(resource, .extendedAttributes)), "\(entry.path)")
        }
    }

    /// A StuffIt X archive whose solid streams (one holds 3 files) damaged at a byte (the bulk set: 8): its damage seen
    /// alike by extraction and decoding alone.
    @Test func damagedSolidStreams() async throws {
        #expect(try await Self.checkDamaged(steps: [6]) == 1)
    }

    /// Flips a byte at each step's tenth of the archive (from 2/10 to 9/10): extraction, which decodes a shared stream once
    /// for all its files, fails the files that decoding each alone fails (`verify`), and writes the rest as
    /// `contents(of:)` decodes them, with 4 writers taking the files in any order.
    ///
    /// - Returns: The steps whose damage failed a file.
    static func checkDamaged(
        _ name: String = "archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx", steps: [Int]
    ) async throws -> Int {
        let original = try Data(contentsOf: URL(fileURLWithPath: StuffItSamples.path(name).string))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var damaged = 0
        for step in steps {
            var bytes = original
            let position = original.count * (10 + step * 10) / 100
            bytes[position] ^= 0x5A
            let file = directory.url.appending(path: "damaged-\(step).sitx")
            try bytes.write(to: file)
            guard let archive = try? StuffItArchive(path: FilePath(file.path(percentEncoded: false))) else { continue }
            defer { archive.close() }
            let failed = try await Set(archive.verify().map(\.path))
            if !failed.isEmpty { damaged += 1 }
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            options.disk.writers = 4
            let out = directory.url.appending(path: "out-\(step)")
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(Set(summary.failures.map(\.entry.path)) == failed, "byte \(position)")
            let tree = try readTree(out, including: [.contents, .attributes])
            for entry in archive.entries where entry.kind == .file && !failed.contains(entry.path) {
                let data = try await archive.contents(of: entry)
                let resource = try await archive.contents(of: entry, fork: .resource)
                #expect(tree[entry.path]?.contents == data, "\(entry.path), byte \(position)")
                #expect(tree[entry.path]?.attributes?["com.apple.ResourceFork"] == (resource.isEmpty ? nil : TestDisk.current.kept(resource, .extendedAttributes)), "\(entry.path)")
            }
        }
        return damaged
    }
}

@Suite(.bulk, .diskLifetimes, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct CorpusExtractionBulkTests {
    /// ``CorpusExtractionTests/damagedSolidStreams()`` at 8 bytes: most of the archive is its streams.
    @Test func damagedSolidStreams() async throws {
        #expect(try await CorpusExtractionTests.checkDamaged(steps: Array(1...8)) == 8)
        // Streams of several blocks: damage in a later block leaves the files before it whole.
        for name in ["archive.org-macgarden-sitx/iGlasses.sitx", "archive.org-misc/BirdFluWAVE.sitx"] {
            #expect(try await CorpusExtractionTests.checkDamaged(name, steps: Array(1...8)) >= 4, "\(name)")
        }
    }
}
