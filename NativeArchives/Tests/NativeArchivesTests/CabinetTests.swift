import Bytes
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import NativeCab
import Testing

/// Cabinets through the archive layer. (NativeCab's tests have the format's own cases.)
@Suite(.diskLifetimes) struct CabinetTests {
    static let data = SampleBytes.text(100_000, seed: 5)
    static let files = [("one.txt", 10), ("sub\\two.txt", 70000), ("sub\\three.txt", 29990)]

    static func expected(_ name: String) -> [UInt8] {
        switch name {
        case "one.txt": Array(data[..<10])
        case "sub/two.txt": Array(data[10..<70010])
        default: Array(data[70010...])
        }
    }

    /// Detected by its bytes or (when they say nothing) its extension, and by neither when it's another program.
    @Test func detection() throws {
        #expect(ArchiveFormat(magic: Array("MSCF\0\0\0\0".utf8).span.bytes, pathExtension: "bin") == .cabinet)
        #expect(ArchiveFormat(magic: Array("......".utf8).span.bytes, pathExtension: "CAB") == .cabinet)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = FilePath(directory.url.appending(path: "setup.exe").path(percentEncoded: false))
        try Data(Array("MZ".utf8) + [UInt8](repeating: 0, count: 200)).write(to: URL(filePath: path.string))
        #expect(try ArchiveFormat(detecting: path) == nil)
    }

    @Test func operations() async throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let url = directory.url.appending(path: "files.cab"), path = FilePath(url.path(percentEncoded: false))
        try Data(TestCabinet(.lzx(Self.data, windowBits: 16), files: Self.files).bytes()).write(to: url)
        let archive = try Archive.open(path)
        #expect(archive.format == .cabinet && archive.format.description == "cabinet" && archive.knownEntryCount == 3)
        #expect(try await archive.verify().isEmpty)
        let catalog = try await archive.catalog()
        #expect(catalog.map(\.path.description) == ["one.txt", "sub/two.txt", "sub/three.txt"])
        #expect(catalog.map(\.size) == [10, 70000, 29990])
        var collect = ContentsFormatTests.Collect()
        let result = try await archive.read(ContentRequest(.selection(.all)), into: &collect)
        #expect(result.unmatched.isEmpty && !result.stoppedEarly)
        #expect(collect.bytes.allSatisfy { $0.value == Self.expected($0.key) } && collect.bytes.count == 3)
        #expect(Set(collect.checks.values) == ["checked"])
        #expect(try await ExtractionFootprint.of(archive) != nil)
        archive.close()
        // Expanded beside itself, as Unwrap does: a folder named for it.
        let expanded = try await ArchiveExpansion.expand(path)
        await ArchiveExpansion.waitForRemovals()
        #expect(expanded.path.lastComponent?.string == "files")
        let tree = try readTree(URL(filePath: expanded.path.string), including: [.contents])
        #expect(Set(tree.keys) == ["one.txt", "sub", "sub/two.txt", "sub/three.txt"])
        #expect(tree.allSatisfy { $0.value.contents == nil || $0.value.contents == Self.expected($0.key) })
    }

    /// Damage, a missing part of a set, and a version nothing reads: each said as what it is.
    @Test func failures() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "a.cab"), path = FilePath(url.path(percentEncoded: false))
        let cabinet = TestCabinet(.msZip(Self.data), files: Self.files)
        try Data(cabinet.set(cuts: [.init(block: 2)], names: ["a.cab", "b.cab"])[0]).write(to: url)
        var failures = try await Archive.open(path).verify()
        #expect(failures.map(\.path) == ["sub/two.txt", "b.cab"])
        #expect(failures.map(\.error.message) == [
            "'sub/two.txt' is partly in the cabinet 'b.cab', which is missing.", "The cabinet 'b.cab' of this set is missing.",
        ])
        // Known without reading anything, for a listing to say.
        #expect(try Archive.open(path).problems.map(\.error.message) == ["The cabinet 'b.cab' of this set is missing."])
        try Data([1, 2, 3]).write(to: directory.url.appending(path: "b.cab"))
        #expect(try Archive.open(path).problems.map(\.error.message) == ["The cabinet 'b.cab' of this set can't be used. Not a cabinet (no MSCF signature)."])
        try FileManager.default.removeItem(at: directory.url.appending(path: "b.cab"))
        var bytes = cabinet.bytes()
        bytes[bytes.count - 1] ^= 1
        try Data(bytes).write(to: url)
        failures = try await Archive.open(path).verify()
        #expect(failures.map(\.path) == ["sub/three.txt"])
        #expect(failures.first?.error.message == "Checksum mismatch in the data of 'sub/three.txt'.")
        bytes[25] = 2
        try Data(bytes).write(to: url)
        do throws(ArchiveError) {
            _ = try Archive.open(path)
            Issue.record("Opened")
        } catch {
            #expect(error.message == "“a.cab”, a cabinet of version 2.3, can’t be read.")
        }
    }
}
