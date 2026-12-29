import Bytes
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// What's wrong with an archive itself, its entries whole (``Archive/problems``): an expansion publishes what it has and
/// says so, `unwrap expand` then exits 1, and a failed entry still fails it. Cabinets, LHA, and RAR alike.
@Suite(.diskLifetimes) struct ArchiveProblemTests {
    /// An archive named `name` listing `one.txt` ("one"), damaged beside it, and what its problem says.
    struct Damaged: Sendable, CustomTestStringConvertible {
        var name: String
        var bytes: [UInt8]
        /// The same with `one.txt`'s data damaged too.
        var withFailedEntry: [UInt8]
        var says: String

        var testDescription: String { name }
    }

    /// A RAR5 archive of one stored file, with or without its end block; `crc` replaces the file's checksum.
    static func rar5(endBlock: Bool, crc: UInt32? = nil) -> [UInt8] {
        func block(_ body: [UInt8], data: [UInt8] = []) -> [UInt8] {
            let checked = [UInt8(body.count)] + body
            var sum: [UInt8] = []
            sum.append(CRC32.checksum(checked.span.bytes), as: Byte4.self, .littleEndian)
            return sum + checked + data
        }
        let data = Array("one".utf8), name = Array("one.txt".utf8)
        var checksum: [UInt8] = []
        checksum.append(crc ?? CRC32.checksum(data.span.bytes), as: Byte4.self, .littleEndian)
        // Type, header flags (a data area), its size, file flags (a CRC), size, attributes, CRC, method, host, name.
        let file: [UInt8] = [2, 2, UInt8(data.count), 4, UInt8(data.count), 0xA4, 0x83, 0x02] + checksum + [0, 1, UInt8(name.count)] + name
        return Array("Rar!".utf8) + [0x1A, 0x07, 0x01, 0x00] + block([1, 0, 0]) + block(file, data: data) + (endBlock ? block([5, 0, 0]) : [])
    }

    /// An LHA archive of stored files whose second header's sum is wrong.
    static func lha(failedEntry: Bool) -> [UInt8] {
        var first = UnwrapLhaDamageTests.entry("one.txt", "one")
        // The last byte is the data's.
        if failedEntry { first[first.count - 1] ^= 1 }
        return first + UnwrapLhaDamageTests.entry("two.txt", "two", damage: 1) + [0]
    }

    /// The first cabinet of a set of two, the second (which holds only `two.txt`'s folder) not there.
    static func cabinet(failedEntry: Bool) -> [UInt8] {
        let set = TestCabinet(
            folders: [.stored(Array("one".utf8)), .stored(Array("two".utf8))],
            files: [.init("one.txt", folder: 0, size: 3), .init("two.txt", folder: 1, size: 3)]
        )
        var first = set.set(cuts: [.init(folder: 1, block: 0)], names: ["damaged.cab", "b.cab"])[0]
        // The folder's one stored block ends the cabinet.
        if failedEntry { first[first.count - 1] ^= 1 }
        return first
    }

    static let cases = [
        Damaged(name: "damaged.rar", bytes: rar5(endBlock: false), withFailedEntry: rar5(endBlock: false, crc: 1), says: "no end-of-archive block"),
        Damaged(name: "damaged.lzh", bytes: lha(failedEntry: false), withFailedEntry: lha(failedEntry: true), says: "header 2 at byte"),
        Damaged(name: "damaged.cab", bytes: cabinet(failedEntry: false), withFailedEntry: cabinet(failedEntry: true), says: "b.cab"),
    ]

    @Test(arguments: cases) func expansionPublishesAndWarns(_ damaged: Damaged) async throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let url = directory.url.appending(path: damaged.name), path = FilePath(url.path(percentEncoded: false))
        try Data(damaged.bytes).write(to: url)
        let archive = try Archive.open(path)
        #expect(archive.problems.count == 1 && archive.problems.first?.error.message.contains(damaged.says) == true)
        #expect(try await archive.verify().map(\.error.message) == archive.problems.map(\.error.message))
        archive.close()

        // Extraction is as it was: the problem thrown after what could be extracted, or recorded.
        for stops in [true, false] {
            let out = directory.url.appending(path: "extracted-\(stops)")
            var options = ArchiveOptions()
            options.disk.stopsOnFirstFailure = stops
            var thrown = "", recorded: [String] = []
            do throws(ArchiveError) {
                let opened = try Archive.open(path)
                defer { opened.close() }
                let summary = try await opened.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
                recorded = summary.failures.map(\.error.message)
                #expect(summary.problems.isEmpty)
            } catch {
                thrown = error.message
            }
            #expect(stops ? thrown.contains(damaged.says) : recorded.count == 1 && recorded[0].contains(damaged.says), "\(thrown) \(recorded)")
            #expect(try String(contentsOf: out.appending(path: "one.txt"), encoding: .utf8) == "one")
        }

        let result = try await ArchiveExpansion.expand(path)
        await ArchiveExpansion.waitForRemovals()
        #expect(try String(contentsOfFile: result.path.string, encoding: .utf8) == "one")
        #expect(result.summary.problems.count == 1 && result.summary.failures.isEmpty)
        let warning = try #require(ArchiveExpansion.warning(for: result.summary))
        #expect(warning.contains(damaged.says) && warning.contains("Everything it lists was expanded."), "\(warning)")
        #expect(FileManager.default.fileExists(atPath: path.string))
    }

    @Test(arguments: cases) func aFailedEntryStillFailsTheExpansion(_ damaged: Damaged) async throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let url = directory.url.appending(path: damaged.name)
        try Data(damaged.withFailedEntry).write(to: url)
        do throws(ArchiveError) {
            let result = try await ArchiveExpansion.expand(FilePath(url.path(percentEncoded: false)))
            Issue.record("expanded to \(result.path)")
        } catch {
            #expect(error.message.contains("one.txt"), "\(error.message)")
        }
        await ArchiveExpansion.waitForRemovals()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)) == [damaged.name])
    }

    @Test(.enabled(if: UnwrapExecutable.path != nil, "`unwrap` isn't built beside the tests"), arguments: cases)
    func unwrapExpandExitsOne(_ damaged: Damaged) throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let url = directory.url.appending(path: damaged.name)
        try Data(damaged.bytes).write(to: url)
        let result = try UnwrapExecutable.run(["expand", url.path(percentEncoded: false)], closedOutput: false)
        #expect(result.status == 1)
        #expect(result.errors.contains(damaged.says) && result.errors.contains("expanded to"), "\(result.errors)")
        #expect(try String(contentsOf: directory.url.appending(path: "one.txt"), encoding: .utf8) == "one")
    }

    @Test func wholeRARHasNoProblems() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "whole.rar")
        try Data(Self.rar5(endBlock: true)).write(to: url)
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        #expect(archive.problems.isEmpty)
        #expect(try await archive.verify().isEmpty)
        archive.close()
    }

    /// `tar` writing to its standard output pads a `.tar.gz` to its record size with zeros.
    @Test func paddedTarGzip() async throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        try Data("one".utf8).write(to: directory.url.appending(path: "one.txt"))
        let url = directory.url.appending(path: "padded.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/bin/sh")
        // bsdtar pads its output to the record size (GNU tar, Linux's `tar`, doesn't).
        #if canImport(Darwin)
        tar.arguments = ["-c", "/usr/bin/tar cz one.txt > padded.tar.gz"]
        #else
        tar.arguments = ["-c", "/usr/bin/bsdtar -cz one.txt > padded.tar.gz"]
        #endif
        tar.currentDirectoryURL = directory.url
        tar.environment = ProcessInfo.processInfo.environment.merging(ExternalTool.withoutMacMetadata) { $1 }
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
        #expect(try Data(contentsOf: url).count.isMultiple(of: 10_240))
        let path = FilePath(url.path(percentEncoded: false))
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(try await archive.verify().isEmpty)
        #expect(try await archive.catalog().map(\.path.description) == ["one.txt"])
        let out = directory.url.appending(path: "out")
        _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(try String(contentsOf: out.appending(path: "one.txt"), encoding: .utf8) == "one")
    }
}
