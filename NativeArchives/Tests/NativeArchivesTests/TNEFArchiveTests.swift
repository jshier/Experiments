import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// `winmail.dat` through the archive layer: recognized whatever its name, listed, verified, extracted.
@Suite(.diskLifetimes) struct TNEFArchiveTests {
    /// Two attachments, the second with `sum` added to its checksum.
    static func message(damage sum: UInt16 = 0) -> Data {
        var bytes: [UInt8] = [0x78, 0x9F, 0x3E, 0x22, 1, 0]
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        func attribute(_ id: Int, _ data: [UInt8], adding: UInt16 = 0) {
            bytes.append(2)
            bytes += le(id, 4)
            bytes += le(data.count, 4) + data
            bytes += le(Int(data.reduce(0) { $0 &+ UInt16($1) } &+ adding), 2)
        }
        for (name, contents, wrong) in [("one.txt", "first", UInt16(0)), ("two.txt", "second", sum)] {
            attribute(0x0006_9002, le(1, 2) + le(-1, 4) + le(0, 8))
            attribute(0x0001_8010, Array(name.utf8) + [0])
            attribute(0x0006_800F, Array(contents.utf8), adding: wrong)
        }
        return Data(bytes)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func opensListsAndExtracts() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.path("letter.bin")
        try Self.message().write(to: url)
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        #expect(archive.format == .tnef && archive.problems.isEmpty)
        let catalog = try await archive.catalog()
        #expect(catalog.count == 2)
        let failures = try await archive.verify()
        #expect(failures.isEmpty)
        let out = directory.path("out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(summary.failures.isEmpty)
        let tree = try readTree(out)
        #expect(tree.mapValues(\.contents) == ["one.txt": Array("first".utf8), "two.txt": Array("second".utf8)])
    }

    /// An attachment without data is a problem of the archive's, listed; another version of TNEF is unsupported.
    @Test(.ownThreads(timeLimit: .minutes(1))) func lostDataAndOtherVersions() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.path("winmail.dat")
        // A title and nothing else.
        try (Self.message() + Data([2, 2, 0x90, 6, 0, 14, 0, 0, 0] + [UInt8](repeating: 0, count: 16))).write(to: url)
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        #expect(archive.problems.map(\.path) == ["Untitled"])
        let failures = try await archive.verify()
        #expect(failures.map(\.path) == ["Untitled"])

        let old = directory.path("old.dat")
        try Data([0x78, 0x9F, 0x3E, 0x22, 1, 0, 1, 6, 0x90, 8, 0, 4, 0, 0, 0, 0, 0, 2, 0, 2, 0]).write(to: old)
        #expect {
            _ = try Archive.open(FilePath(old.path(percentEncoded: false)))
        } throws: { error in
            if case .unsupported = error as? ArchiveError { true } else { false }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func aWrongSumIsReported() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.path("winmail.dat")
        try Self.message(damage: 1).write(to: url)
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let failures = try await archive.verify()
        #expect(failures.map(\.path) == ["two.txt"])
    }
}
