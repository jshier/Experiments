import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import Testing

/// `ar` archives built here: the layouts and the hostile forms no tool writes.
@Suite(.diskLifetimes) struct ArTests {
    /// A member as its header's fields and data.
    static func member(_ name: String, _ data: [UInt8], size: Int? = nil, blank: Bool = false, pad: Bool = true) -> [UInt8] {
        func field(_ text: String, _ width: Int) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0x20, count: max(0, width - text.utf8.count)) }
        var bytes = field(name, 16)
        for (value, width) in [("1577970245", 12), ("0", 6), ("0", 6), ("100644", 8)] {
            bytes += field(blank ? "" : value, width)
        }
        bytes += field(String(size ?? data.count), 10)
        bytes += [0x60, 0x0A]
        bytes += data
        if pad, data.count & 1 != 0 { bytes.append(0x0A) }
        return bytes
    }

    static func archive(_ members: [[UInt8]]) -> [UInt8] { Array("!<arch>\n".utf8) + members.flatMap(\.self) }

    static func listing(_ bytes: [UInt8]) async throws -> [String] {
        let directory = try TemporaryDirectory(prefix: "ArTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "t.a")
        try Data(bytes).write(to: file)
        let archive = try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        var lines: [String] = []
        try await archive.forEachEntry { lines.append("\($0.path):\($0.size)") }
        return lines
    }

    @Test func namesOfEveryForm() async throws {
        let bytes = Self.archive([
            Self.member("/", [1, 2, 3], blank: true), // GNU's symbol table.
            Self.member("//", Array("a_long_name_indeed.o/\nsub/x.o/\n".utf8), blank: true),
            Self.member("short.o/", [1]),
            Self.member("/0", [1, 2]),
            Self.member("/22", [1, 2, 3]),
            Self.member("#1/12", Array("bsd-name\0\0\0\0".utf8) + [9]),
            Self.member("#1/16", Array("__.SYMDEF SORTED".utf8) + [9, 9]),
            Self.member("plain", [1, 2, 3], pad: false), // The last member, odd, without its pad byte.
        ])
        #expect(try await Self.listing(bytes) == ["short.o:1", "a_long_name_indeed.o:2", "sub/x.o:3", "bsd-name:1", "plain:3"])
    }

    @Test(arguments: [
        member("#1/20", Array("short".utf8)), // A name longer than the member.
        member("/99", [1]), // No table.
        member("#1/4", [0, 0, 0, 0, 1]), // An empty name.
        member("x", [1], size: 100, pad: false), // Past the end.
        Array(member("x", [1]).dropLast(30)), // A header cut.
        member("name", [], size: -1),
    ])
    func hostileMembersFail(_ bytes: [UInt8]) async {
        await #expect(throws: AEAError.self) { _ = try await Self.listing(Self.archive([bytes])) }
    }

    /// A member named outside the destination is refused, and nothing is written there.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: ["../escape", "/etc/absolute", "a/../../escape"])
    func namesOutsideAreRefused(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "ArTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "t.a")
        let data = Array(name.utf8)
        try Data(Self.archive([Self.member("#1/\(data.count)", data + [1])])).write(to: file)
        let archive = try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        let destination = try Destination(FilePath(directory.url.appending(path: "in/out").path(percentEncoded: false)))
        defer { destination.close() }
        await #expect(throws: AEAError.self) { _ = try await archive.extract(into: destination) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.appending(path: "in").path(percentEncoded: false)) == ["out"])
        #expect(!FileManager.default.fileExists(atPath: directory.url.appending(path: "escape").path(percentEncoded: false)))
    }

    /// Of two members of one name, `ar x` leaves the last.
    @Test(.ownThreads(timeLimit: .minutes(1))) func duplicateNamesKeepTheLast() async throws {
        let directory = try TemporaryDirectory(prefix: "ArTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "t.a")
        try Data(Self.archive([Self.member("same", [1]), Self.member("same", [2, 2])])).write(to: file)
        let archive = try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        try await archive.extract(into: destination)
        #expect(try Data(contentsOf: out.appending(path: "same")) == Data([2, 2]))
    }
}
