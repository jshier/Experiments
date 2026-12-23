import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import Foundation
import NativeStuffIt
import Testing

/// Classic StuffIt archives built byte by byte: entry headers with their CRCs, folders, stored forks.
enum ClassicWriter {
    struct Item {
        var name: [UInt8]
        /// Folder start (0x20) or end (0x21) markers; files are nil.
        var folder: UInt8?
        var data: [UInt8] = []
        var resource: [UInt8] = []
        var dataMethod: UInt8 = 0
        var resourceMethod: UInt8 = 0
        var type: UInt32 = 0x5445_5854 // TEXT
        var creator: UInt32 = 0x7474_7874 // ttxt
        var flags: UInt16 = 0x0100
        var modified: UInt32 = 0xB000_0000
        /// Stored CRCs, when the test wants them wrong.
        var dataCRC: UInt16?
        /// The data fork's packed bytes, when they aren't `data` (an encrypted fork's), and its padding byte.
        var dataPacked: [UInt8]?
        var dataPadding: UInt8 = 0
    }

    static func file(_ name: String, data: [UInt8], resource: [UInt8] = []) -> Item {
        Item(name: Array(name.utf8), folder: nil, data: data, resource: resource)
    }

    static func folder(_ name: String) -> Item { Item(name: Array(name.utf8), folder: 0x20) }
    static let end = Item(name: [], folder: 0x21)

    static func archive(_ items: [Item], magic: [UInt8] = Array("SIT!".utf8), totalSize: Int? = nil) -> [UInt8] {
        var body: [UInt8] = []
        for item in items {
            var header = [UInt8](repeating: 0, count: 112)
            if let marker = item.folder {
                header[0] = marker
                header[1] = marker
            } else {
                header[0] = item.resourceMethod
                header[1] = item.dataMethod
            }
            header[2] = UInt8(item.name.count)
            header.replaceSubrange(3..<(3 + item.name.count), with: item.name)
            put(item.type, at: 66, in: &header)
            put(item.creator, at: 70, in: &header)
            put16(item.flags, at: 74, in: &header)
            put(item.modified, at: 76, in: &header)
            put(item.modified, at: 80, in: &header)
            if item.folder == nil {
                put(UInt32(item.resource.count), at: 84, in: &header)
                put(UInt32(item.data.count), at: 88, in: &header)
                put(UInt32(item.resource.count), at: 92, in: &header)
                put(UInt32((item.dataPacked ?? item.data).count), at: 96, in: &header)
                put16(CRC16ARC.checksum(item.resource.span), at: 100, in: &header)
                put16(item.dataCRC ?? CRC16ARC.checksum(item.data.span), at: 102, in: &header)
                header[105] = item.dataPadding
            }
            put16(CRC16ARC.checksum(header[0..<110].span), at: 110, in: &header)
            body += header + item.resource + (item.dataPacked ?? item.data)
        }
        var archive = magic + [UInt8(items.count >> 8), UInt8(truncatingIfNeeded: items.count)] + [0, 0, 0, 0] + Array("rLau".utf8) + [1] + [UInt8](repeating: 0, count: 7)
        put(UInt32(totalSize ?? 22 + body.count), at: 6, in: &archive)
        return archive + body
    }

    static func put(_ value: UInt32, at offset: Int, in bytes: inout [UInt8]) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * index))
        }
    }

    static func put16(_ value: UInt16, at offset: Int, in bytes: inout [UInt8]) {
        bytes[offset] = UInt8(value >> 8)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value)
    }
}

/// Opens `bytes` written to a temporary file.
@discardableResult
func withArchive<T>(_ bytes: [UInt8], named name: String = "test.sit", _ body: (StuffItArchive) async throws -> T) async throws -> T {
    let directory = try TemporaryDirectory()
    let url = directory.url.appending(path: name)
    try Data(bytes).write(to: url)
    let archive = try StuffItArchive(path: FilePath(url.path(percentEncoded: false)))
    defer { archive.close() }
    return try await body(archive)
}

@Suite struct ClassicTests {
    func magic(_ bytes: [UInt8]) -> Bool { StuffItArchive.hasMagic(bytes.span.bytes) }

    @Test func signatures() {
        let header: [UInt8] = Array("SIT!".utf8) + [0, 0, 0, 0, 0, 22] + Array("rLau".utf8)
        #expect(magic(header))
        for signature in ["STin", "STi0", "STi9", "ST00", "ST46"] {
            #expect(magic(Array(signature.utf8) + header[4...]), "\(signature)")
        }
        for signature in ["STix", "STa0", "ST0a", "SIT?"] {
            #expect(!magic(Array(signature.utf8) + header[4...]), "\(signature)")
        }
        // No `rLau`, or too short.
        #expect(!magic(header[0..<10] + Array("rLaX".utf8)))
        #expect(!magic(Array(header[0..<13])))
    }

    /// Folders nest; an end marker without a start is ignored; a folder left open ends with the archive (XADMaster).
    @Test func folders() async throws {
        let items = [
            ClassicWriter.file("top", data: Array("hello".utf8), resource: [1, 2, 3]),
            ClassicWriter.folder("A"), ClassicWriter.folder("B"), ClassicWriter.file("deep", data: []), ClassicWriter.end,
            ClassicWriter.file("inA", data: [9]), ClassicWriter.end, ClassicWriter.end,
            ClassicWriter.folder("open"), ClassicWriter.file("last", data: [7]),
        ]
        try await withArchive(ClassicWriter.archive(items)) { archive in
            #expect(archive.entries.map(\.path) == ["top", "A", "A/B", "A/B/deep", "A/inA", "open", "open/last"])
            #expect(archive.entries.map(\.kind) == [.file, .directory, .directory, .file, .file, .directory, .file])
            let top = archive.entries[0]
            let data = try await archive.contents(of: top)
            let resource = try await archive.contents(of: top, fork: .resource)
            #expect(data == Array("hello".utf8) && resource == [1, 2, 3])
            #expect(top.finderInfo.type.description == "TEXT" && top.finderInfo.creator.description == "ttxt" && top.finderInfo.flags == 0x0100)
            #expect(top.modificationTime != nil)
            // No resource fork: `nil`, and empty contents.
            #expect(archive.entries[3].resourceFork == nil && archive.entries[3].dataFork?.size == 0)
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
        }
    }

    /// Mac Roman names in UTF-8 (decomposed), `/` as `:`, unusable names as `Untitled`, at most 31 bytes.
    @Test func names() async throws {
        var accented = ClassicWriter.file("", data: [])
        accented.name = [0x43, 0x61, 0x66, 0x8E] // "Caf" + é in Mac Roman
        var slash = ClassicWriter.file("a/b", data: [])
        slash.name = Array("a/b".utf8)
        let dots = ClassicWriter.file("..", data: [])
        var long = ClassicWriter.file("", data: [])
        long.name = [UInt8](repeating: 0x41, count: 31)
        try await withArchive(ClassicWriter.archive([accented, slash, dots, long])) { archive in
            #expect(archive.entries.map(\.path) == ["Cafe\u{301}", "a:b", "Untitled", String(repeating: "A", count: 31)])
        }
    }

    @Test func damage() async throws {
        let good = ClassicWriter.archive([ClassicWriter.file("a", data: Array(repeating: 5, count: 100))])
        // A header byte changed: its CRC fails.
        var corrupt = good
        corrupt[22 + 5] ^= 1
        await #expect(throws: StuffItError.invalidHeader("entry header at 22")) { _ = try await withArchive(corrupt) { $0.entries.count } }
        // The total size claims more than the file holds: the next header is past the end.
        let long = ClassicWriter.archive([ClassicWriter.file("a", data: [1])], totalSize: 22 + 113 + 112)
        await #expect(throws: StuffItError.truncated("the entry header at 135")) { _ = try await withArchive(long) { $0.entries.count } }
        // Cut inside the fork's data: listed, then truncated when read.
        try await withArchive(Array(good.dropLast(10))) { archive in
            await #expect(throws: StuffItError.truncated("the data of 'a'")) { _ = try await archive.contents(of: archive.entries[0]) }
        }
        // A wrong CRC.
        var wrong = ClassicWriter.file("a", data: [1, 2, 3])
        wrong.dataCRC = 0x1234
        try await withArchive(ClassicWriter.archive([wrong])) { archive in
            let failures = try await archive.verify()
            #expect(failures.map(\.error) == [.crcMismatch("a", expected: 0x1234, actual: UInt32(CRC16ARC.checksum([1, 2, 3].span)))])
        }
        // Not an archive; other StuffIt formats.
        await #expect(throws: StuffItError.notAStuffItArchive) { _ = try await withArchive(Array(repeating: 0, count: 100)) { $0.entries.count } }
        let five = Array("StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/".utf8) + [0x0D, 0x0A]
        await #expect(throws: StuffItError.truncated("the archive header")) { _ = try await withArchive(five) { $0.entries.count } }
        await #expect(throws: StuffItError.truncated("the StuffIt X headers")) { _ = try await withArchive(Array("StuffIt!".utf8) + [0, 0]) { $0.entries.count } }
    }

    /// Methods without a decoder and encrypted forks: listed, refused when read.
    @Test func unsupported() async throws {
        var unknown = ClassicWriter.file("unknown", data: [1, 2])
        unknown.dataMethod = 4
        var encrypted = ClassicWriter.file("secret", data: Array(repeating: 0, count: 32))
        encrypted.dataMethod = 0x80 | 13
        try await withArchive(ClassicWriter.archive([unknown, encrypted])) { archive in
            #expect(archive.entries[0].dataFork?.method == .other(4))
            #expect(archive.entries[1].isEncrypted)
            let errors = try await archive.verify().map(\.error)
            #expect(errors == [.unsupportedMethod(.other(4), "unknown"), .encrypted("secret")])
        }
    }
}
