import Bytes
import BytesTestSupport
import Disk
import Foundation
import NativeStuffIt
import Testing

/// StuffIt 5 archives built byte by byte: the signature and archive header, entries in sequence (a folder's entries
/// after it, each naming its folder's header offset), stored forks.
enum StuffIt5Writer {
    struct Item {
        var name: [UInt8]
        var isFolder = false
        var children: [Item] = []
        var data: [UInt8] = []
        var resource: [UInt8]?
        var dataMethod: UInt8 = 0
        var comment: [UInt8]?
        /// The entry version: 1 has 4 more bytes in its second block.
        var version: UInt8 = 3
        /// Flag 0x20, and a 5-byte key on each fork with bytes.
        var encrypted = false
        /// A key on the data fork whatever its size (StuffIt 7's encryption leaves one on an empty data fork).
        var dataKey: [UInt8]?
        /// A folder header of no use (size 0xFFFFFFFF) after this folder's, as some archives have.
        var placeholderAfter = false
        /// The folder offset written, when the test wants one no folder has.
        var folderOffset: UInt32?
        var type: UInt32 = 0x5445_5854 // TEXT
        var creator: UInt32 = 0x7474_7874 // ttxt
        var flags: UInt16 = 0x0100
        var modified: UInt32 = 0xB000_0000
        var dataCRC: UInt16?
    }

    static func file(_ name: String, data: [UInt8], resource: [UInt8]? = nil) -> Item {
        Item(name: Array(name.utf8), data: data, resource: resource)
    }

    static func folder(_ name: String, _ children: [Item]) -> Item {
        Item(name: Array(name.utf8), isFolder: true, children: children)
    }

    static let signature = Array("StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n".utf8)

    /// The archive: header, then `items` (the top level).
    static func archive(_ items: [Item]) -> [UInt8] {
        var bytes = signature + [UInt8](repeating: 0, count: 100 - signature.count)
        bytes[80] = 0x1A
        bytes[82] = 5
        ClassicWriter.put16(UInt16(items.count), at: 92, in: &bytes)
        ClassicWriter.put(100, at: 94, in: &bytes)
        for item in items {
            append(item, folder: 0, to: &bytes)
        }
        ClassicWriter.put(UInt32(bytes.count), at: 84, in: &bytes)
        return bytes
    }

    static func append(_ item: Item, folder: UInt32, to bytes: inout [UInt8]) {
        let start = bytes.count
        var header = [UInt8](repeating: 0, count: 46)
        ClassicWriter.put(0xA5A5_A5A5, at: 0, in: &header)
        header[4] = item.version
        header[9] = (item.isFolder ? 0x40 : 0) | (item.encrypted ? 0x20 : 0)
        ClassicWriter.put(item.modified, at: 10, in: &header)
        ClassicWriter.put(item.modified, at: 14, in: &header)
        ClassicWriter.put(item.folderOffset ?? folder, at: 26, in: &header)
        ClassicWriter.put16(UInt16(item.name.count), at: 30, in: &header)
        let dataKey = item.dataKey ?? (item.encrypted && !item.data.isEmpty ? [1, 2, 3, 4, 5] : [])
        if item.isFolder {
            header += [0, UInt8(item.children.count)]
        } else {
            ClassicWriter.put(UInt32(item.data.count), at: 34, in: &header)
            ClassicWriter.put(UInt32(item.data.count), at: 38, in: &header)
            ClassicWriter.put16(item.dataCRC ?? CRC16ARC.checksum(item.data.span), at: 42, in: &header)
            header += [item.dataMethod, UInt8(dataKey.count)] + dataKey
        }
        header += item.name
        if let comment = item.comment {
            header += [0, UInt8(comment.count), 0, 0] + comment
        }
        ClassicWriter.put16(UInt16(header.count), at: 6, in: &header)
        // The second block.
        var second = [UInt8](repeating: 0, count: 14 + (item.version == 1 ? 22 : 18))
        second[1] = item.resource == nil ? 0 : 1
        ClassicWriter.put(item.isFolder ? 0x1234_5678 : item.type, at: 4, in: &second)
        ClassicWriter.put(item.isFolder ? 0x1234_5678 : item.creator, at: 8, in: &second)
        ClassicWriter.put16(item.flags, at: 12, in: &second)
        if let resource = item.resource {
            var fork = [UInt8](repeating: 0, count: 14)
            ClassicWriter.put(UInt32(resource.count), at: 0, in: &fork)
            ClassicWriter.put(UInt32(resource.count), at: 4, in: &fork)
            ClassicWriter.put16(CRC16ARC.checksum(resource.span), at: 8, in: &fork)
            let key: [UInt8] = item.encrypted && !resource.isEmpty ? [5, 4, 3, 2, 1] : []
            fork[13] = UInt8(key.count)
            second += fork + key
        }
        bytes += header + second + (item.resource ?? []) + item.data
        if item.isFolder {
            if item.placeholderAfter {
                var placeholder = [UInt8](repeating: 0, count: 48)
                ClassicWriter.put(0xA5A5_A5A5, at: 0, in: &placeholder)
                placeholder[9] = 0x40
                ClassicWriter.put(0xFFFF_FFFF, at: 34, in: &placeholder)
                bytes += placeholder
            }
            for child in item.children {
                append(child, folder: UInt32(start), to: &bytes)
            }
        }
    }
}

@Suite struct StuffIt5Tests {
    /// Files and folders nested, read as XADMaster reads them: a placeholder folder header skipped, comments and entry
    /// version 1's longer block stepped over, forks where their headers say.
    @Test func tree() async throws {
        var commented = StuffIt5Writer.file("b", data: Array("bee".utf8), resource: [1, 2, 3])
        commented.comment = Array("a comment".utf8)
        var old = StuffIt5Writer.file("c", data: [9, 9])
        old.version = 1
        var outer = StuffIt5Writer.folder("F", [commented, StuffIt5Writer.folder("G", [old])])
        outer.placeholderAfter = true
        let items = [StuffIt5Writer.file("a", data: Array("hello".utf8)), outer, StuffIt5Writer.file("d", data: [])]
        try await withArchive(StuffIt5Writer.archive(items)) { archive in
            #expect(archive.format == .stuffIt5)
            #expect(archive.entries.map(\.path) == ["a", "F", "F/b", "F/G", "F/G/c", "d"])
            #expect(archive.entries.map(\.kind) == [.file, .directory, .file, .directory, .file, .file])
            let b = archive.entries[2]
            let data = try await archive.contents(of: b), resource = try await archive.contents(of: b, fork: .resource)
            let deep = try await archive.contents(of: archive.entries[4])
            #expect(data == Array("bee".utf8) && resource == [1, 2, 3] && deep == [9, 9])
            #expect(b.finderInfo.type.description == "TEXT" && b.finderInfo.creator.description == "ttxt" && b.finderInfo.flags == 0x0100)
            // A folder's type and creator aren't read (its Finder information is a `DInfo`).
            #expect(archive.entries[1].finderInfo.type.rawValue == 0 && archive.entries[1].finderInfo.flags == 0x0100)
            #expect(archive.entries[0].resourceFork == nil && archive.entries[5].dataFork?.size == 0)
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
        }
    }

    /// An entry naming a folder no header is at goes to the top, as XADMaster puts it.
    @Test func unknownFolder() async throws {
        var stray = StuffIt5Writer.file("stray", data: [1])
        stray.folderOffset = 12345
        try await withArchive(StuffIt5Writer.archive([StuffIt5Writer.folder("F", [stray])])) { archive in
            #expect(archive.entries.map(\.path) == ["F", "stray"])
        }
    }

    /// Names: Mac Roman, unless every name is valid UTF-8 and one isn't ASCII (StuffIt on Mac OS X wrote UTF-8).
    @Test func names() async throws {
        var macRoman = StuffIt5Writer.file("", data: [])
        macRoman.name = [0x43, 0x61, 0x66, 0x8E] // "Caf" + é in Mac Roman
        var utf8 = StuffIt5Writer.file("Café ƒ", data: [])
        utf8.name = Array("Caf\u{E9} \u{192}".utf8)
        try await withArchive(StuffIt5Writer.archive([macRoman, StuffIt5Writer.file("plain", data: [])])) { archive in
            #expect(archive.entries.map(\.path) == ["Cafe\u{301}", "plain"])
        }
        try await withArchive(StuffIt5Writer.archive([utf8, StuffIt5Writer.file("a/b", data: [])])) { archive in
            #expect(archive.entries.map { Array($0.path.utf8) } == [Array("Caf\u{E9} \u{192}".utf8), Array("a:b".utf8)])
        }
        // One name not UTF-8: all of them Mac Roman (`√©` stays itself, not `é`).
        var both = utf8
        both.name = [0xC3, 0xA9]
        try await withArchive(StuffIt5Writer.archive([both, macRoman])) { archive in
            #expect(archive.entries.map(\.path) == ["\u{221A}\u{A9}", "Cafe\u{301}"])
        }
    }

    /// Encrypted forks: listed, refused when read; a key on an empty data fork (StuffIt 7) too.
    @Test func encrypted() async throws {
        var secret = StuffIt5Writer.file("secret", data: [1, 2, 3], resource: [4])
        secret.encrypted = true
        var seven = StuffIt5Writer.file("seven", data: [])
        seven.encrypted = true
        seven.dataKey = [1, 2, 3, 4, 5]
        try await withArchive(StuffIt5Writer.archive([secret, seven, StuffIt5Writer.file("open", data: [7])])) { archive in
            #expect(archive.entries.map(\.isEncrypted) == [true, true, false])
            #expect(archive.entries[0].resourceFork?.isEncrypted == true)
            await #expect(throws: StuffItError.encrypted("secret")) { _ = try await archive.contents(of: archive.entries[0]) }
            let open = try await archive.contents(of: archive.entries[2])
            #expect(open == [7])
            let failures = try await archive.verify()
            #expect(failures.map { "\($0.path) \($0.fork)" } == ["secret resource", "secret data", "seven data"])
        }
    }

    /// An archive inside a larger file (a MacBinary's data fork): read at its range, offsets the mapping's.
    @Test func embedded() async throws {
        let archive = StuffIt5Writer.archive([StuffIt5Writer.folder("F", [StuffIt5Writer.file("x", data: Array("embedded".utf8))])])
        let bytes = [UInt8](repeating: 0xEE, count: 128) + archive + [UInt8](repeating: 0xEE, count: 50)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "wrapped.bin")
        try Data(bytes).write(to: url)
        let path = FilePath(url.path(percentEncoded: false))
        let file = try MappedFile(path: path)
        let opened = try StuffItArchive(file: file, range: 128..<(128 + archive.count), path: path)
        defer { opened.close() }
        #expect(opened.entries.map(\.path) == ["F", "F/x"])
        #expect(try await opened.contents(of: opened.entries[1]) == Array("embedded".utf8))
        // A range ending inside the fork's bytes: truncated, never the wrapper's bytes after the range.
        let short = try StuffItArchive(file: file, range: 128..<(128 + archive.count - 3), path: path)
        defer { short.close() }
        await #expect(throws: StuffItError.truncated("the data of 'F/x'")) { _ = try await short.contents(of: short.entries[1]) }
        #expect(try await short.verify().map(\.error) == [.truncated("the data of 'F/x'")])
        let classic = ClassicWriter.archive([ClassicWriter.file("c", data: [3, 2, 1])])
        let both = [UInt8](repeating: 0, count: 7) + classic
        try Data(both).write(to: url)
        let classicFile = try MappedFile(path: path)
        let inner = try StuffItArchive(file: classicFile, range: 7..<both.count, path: path)
        defer { inner.close() }
        #expect(inner.format == .classic && inner.entries.map(\.path) == ["c"])
        #expect(try await inner.contents(of: inner.entries[0]) == [3, 2, 1])
    }

    @Test func depth() async throws {
        // The classic writer's folders are flat markers (StuffIt 5's nest, recursively, past a test thread's stack).
        func nested(_ depth: Int) -> [UInt8] {
            ClassicWriter.archive(Array(repeating: ClassicWriter.folder("d"), count: depth) + [ClassicWriter.file("x", data: [1])])
        }
        // 512 folders: the file is at depth 512, the deepest read.
        #expect(try await withArchive(nested(512)) { $0.entries.count } == 513)
        await #expect(throws: StuffItError.invalidHeader("folders nested past 512 levels")) {
            _ = try await withArchive(nested(513)) { $0.entries.count }
        }
    }

    @Test func damage() async {
        let good = StuffIt5Writer.archive([StuffIt5Writer.folder("F", [StuffIt5Writer.file("a", data: Array(repeating: 5, count: 40))])])
        var version = good
        version[82] = 4
        await #expect(throws: StuffItError.invalidHeader("archive version 4")) { _ = try await withArchive(version) { $0.entries.count } }
        var magic = good
        magic[100] = 0
        await #expect(throws: StuffItError.invalidHeader("entry header at 100")) { _ = try await withArchive(magic) { $0.entries.count } }
        // More entries claimed than there are: the header past the end is truncated.
        var count = good
        count[93] = 2
        await #expect(throws: StuffItError.self) { _ = try await withArchive(count) { $0.entries.count } }
        // Cut everywhere: an error or fewer bytes read, never a trap.
        for cut in 0..<good.count {
            let entries = try? await withArchive(Array(good[..<cut])) { archive in
                _ = try? await archive.verify()
                return archive.entries.count
            }
            #expect(entries == nil || cut >= 100, "\(cut)")
        }
    }
}
