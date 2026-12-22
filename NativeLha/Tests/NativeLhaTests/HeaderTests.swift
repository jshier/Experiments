import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeLha
import Testing

/// Headers of each level, made here: what's read, what's refused, and where an archive ends.
@Suite(.diskLifetimes) struct HeaderTests {
    static let text = Array("hello world".utf8)

    @Test(arguments: [0, 1, 2, 3] as [UInt8]) func levels(_ level: UInt8) async throws {
        var stored = TestEntry("one.txt", Self.text, level: level)
        // 2001-09-09 01:46:40 UTC; an MS-DOS date (2010-01-02 03:04:06, local) at levels 0 and 1.
        stored.time = level >= 2 ? 1_000_000_000 : 0x3C22_1883
        let packed = TestEntry.compressed("two.bin", SampleBytes.mixed(5000, seed: 1), level: level)
        try await withArchive(archiveBytes([stored, packed, TestEntry("empty", level: level)])) { (archive: LhaArchive) async throws in
            #expect(archive.damage == nil)
            #expect(archive.entries.map(\.path) == ["one.txt", "two.bin", "empty"])
            #expect(archive.entries.map(\.kind) == [.file, .file, .file])
            #expect(archive.entries.map(\.size) == [11, 5000, 0])
            #expect(archive.entries[0].method.description == "-lh0-" && archive.entries[1].method.description == "-lh5-")
            let expected: Int64
            if level >= 2 { expected = 1_000_000_000 } else {
                var converter = DOSTimeConverter()
                expected = converter.time(dosDate: 0x3C22, dosTime: 0x1883)
            }
            #expect(archive.entries[0].modificationTime?.seconds == expected)
            #expect(archive.entries[1].modificationTime == nil)
            #expect(try archive.allContents() == ["one.txt": Self.text, "two.bin": packed.contents, "empty": []])
            #expect(try await archive.verify().isEmpty)
        }
    }

    @Test(arguments: [1, 2, 3] as [UInt8]) func extendedHeaders(_ level: UInt8) async throws {
        var entry = TestEntry("n.txt", Self.text, level: level)
        entry.time = 5
        entry.extended = [
            (2, Array("a/b".utf8).map { $0 == 0x2F ? 0xFF : $0 }), // No separator at the end, as the Amiga's LhA 1.22 left out.
            (0x3F, Array("a comment".utf8)), (0x50, [0xED, 0x81]), (0x51, [1, 0, 2, 0]), (0x99, [1, 2, 3]), (0x7F, []),
            (0x54, TestEntry.le(1_234_567_890, 4)),
        ]
        entry.headerCRC = 0
        try await withArchive(archiveBytes([entry, TestEntry("after", [1], level: level)])) { (archive: LhaArchive) async throws in
            let first = archive.entries[0]
            #expect(first.path == "a/b/n.txt" && first.comment == "a comment" && first.mode == 0o100755)
            #expect(first.modificationTime?.seconds == 1_234_567_890)
            #expect(try archive.contents(of: first) == Self.text)
            #expect(archive.entries.last?.path == "after")
        }
        // Windows' times win over the others; sizes of 64 bits over 32.
        entry.extended = [
            (0x41, TestEntry.le(116_444_736_000_000_000, 8) + TestEntry.le(116_444_736_100_000_005, 8) + TestEntry.le(0, 8)),
            (0x42, TestEntry.le(11, 8) + TestEntry.le(11, 8)), (0x54, TestEntry.le(7, 4)),
        ]
        entry.size = 0
        try await withArchive(archiveBytes([entry, TestEntry("after", [1], level: level)])) { (archive: LhaArchive) async throws in
            #expect(archive.entries.map(\.path) == ["n.txt", "after"])
            #expect(archive.entries[0].modificationTime == Timestamp(seconds: 10, nanoseconds: 500))
            #expect(archive.entries[0].creationTime == Timestamp(seconds: 0, nanoseconds: 0))
            #expect(archive.entries[0].size == 11)
            #expect(try archive.contents(of: archive.entries[0]) == Self.text)
        }
    }

    /// Unix's bytes after a level 0 header; other bytes there are passed over.
    @Test func level0Area() async throws {
        var entry = TestEntry("dir/x", Self.text, level: 0)
        entry.area = [UInt8(ascii: "U"), 0] + TestEntry.le(1_111_111_111, 4) + [0xA4, 0x81, 0xE8, 3, 0xE8, 3]
        var other = TestEntry("dir\\y", Self.text, level: 0)
        other.area = [1, 2, 3, 4, 5]
        try await withArchive(archiveBytes([entry, other])) { (archive: LhaArchive) async throws in
            #expect(archive.entries.map(\.path) == ["dir/x", "dir/y"])
            #expect(archive.entries[0].mode == 0o100644 && archive.entries[0].modificationTime?.seconds == 1_111_111_111)
            #expect(archive.entries[1].mode == nil)
        }
    }

    /// A level 2 header 256 bytes long would start with a 0, the archive's end: writers pad it, and one that doesn't is read.
    @Test func longHeaders() async throws {
        let long = String(repeating: "n", count: 227) // 24 + 2 + 1 + 227 + 2 = 256
        let padded = TestEntry(long, Self.text)
        #expect(padded.bytes[0] == 1)
        var unpadded = padded.bytes
        unpadded[0] = 0
        unpadded.remove(at: 256)
        for bytes in [padded.bytes, unpadded] {
            try await withArchive(bytes + TestEntry("next", [9]).bytes + [0]) { (archive: LhaArchive) async throws in
                #expect(archive.entries.map(\.path) == [long, "next"])
                #expect(try archive.contents(of: archive.entries[1]) == [9])
            }
        }
    }

    @Test func ends() async throws {
        let one = TestEntry("one", Self.text).bytes
        // A 0 and anything after it; nothing at all; CP/M's padding.
        for end in [[0], [0, 0, 0, 5, 6, 7], [], [UInt8](repeating: 0x1A, count: 100), [0x1A, 0x1A, 0]] as [[UInt8]] {
            try await withArchive(one + end) { (archive: LhaArchive) async throws in
                #expect(archive.entries.count == 1 && archive.damage == nil)
                #expect(try await archive.verify().isEmpty)
            }
        }
    }

    /// Anything else after an entry is damage, and says where: a header whose method or level is damaged, one cut short, and
    /// a folder's or link's data that runs past the end.
    @Test func damageIsNeverSilent() async throws {
        let one = TestEntry("one", Self.text), two = TestEntry("two", Self.text).bytes, three = TestEntry("three", Self.text).bytes
        var method = two, level = two
        method[3] = UInt8(ascii: "L")
        level[20] = 4
        for after in [method + three + [0], level + three + [0], Array(two.prefix(15)), [1, 2, 3], [0x1A, 0x1A, 7]] {
            try await withArchive(one.bytes + after) { (archive: LhaArchive) async throws in
                #expect(archive.entries.map(\.path) == ["one"])
                let damage = LhaError.invalidHeader("header 2 at byte \(one.bytes.count)")
                #expect(archive.damage == damage)
                #expect(try await archive.verify().map(\.error) == [damage])
            }
        }
        let folder = TestEntry.folder("d"), link = TestEntry.link("l", to: "one")
        for entry in [folder, link] {
            var bytes = entry.bytes
            bytes[8] = 0x7F // 32 KiB of data it doesn't have.
            try await withArchive(one.bytes + bytes + three + [0]) { (archive: LhaArchive) async throws in
                #expect(archive.entries.count == 2 && archive.damage != nil)
                #expect(try await archive.verify().count == 1)
            }
        }
    }

    /// The first header damaged, good entries after it: an error, not an archive that starts at the second.
    @Test func damagedFirstHeader() async {
        var sum = TestEntry("first", Self.text, level: 0)
        sum.breaksSum = true
        var method = TestEntry("first", Self.text).bytes
        method[4] = UInt8(ascii: "q")
        let second = TestEntry("second", Self.text).bytes + [0]
        await #expect(throws: LhaError.invalidHeader("header 1 at byte 0")) { try await withArchive(sum.bytes + second) { _ in } }
        await #expect(throws: LhaError.notAnArchive) { try await withArchive(method + second) { _ in } }
    }

    @Test func damagedHeaders() async throws {
        let good = TestEntry("good", Self.text)
        var sum = TestEntry("bad", Self.text, level: 1)
        sum.breaksSum = true
        var crc = TestEntry("bad", Self.text)
        crc.headerCRC = 1
        var chain = TestEntry("bad", Self.text).bytes
        chain[24] = 200 // The first extended header's length runs past the header.
        var level3 = TestEntry("bad", Self.text, level: 3).bytes
        level3[27] = 0x7F // 2 GiB of header.
        for bad in [sum.bytes, crc.bytes, chain, level3] {
            try await withArchive(good.bytes + bad + [0]) { (archive: LhaArchive) async throws in
                #expect(archive.entries.map(\.path) == ["good"])
                #expect(archive.damage == .invalidHeader("header 2 at byte \(good.bytes.count)"))
                let failures = try await archive.verify()
                #expect(failures.map(\.error) == [.invalidHeader("header 2 at byte \(good.bytes.count)")])
            }
            // The first header damaged: no archive.
            await #expect(throws: LhaError.self) { try await withArchive(bad + [0]) { _ in } }
        }
        await #expect(throws: LhaError.notAnArchive) { try await withArchive(Array("just some text, long enough for a header".utf8)) { _ in } }
        await #expect(throws: LhaError.notAnArchive) { try await withArchive([]) { _ in } }
        await #expect(throws: LhaError.notAnArchive) { try await withArchive([1, 2, 3]) { _ in } }
    }

    /// Every cut of an archive opens, or says why it doesn't, and what it lists before the cut reads.
    @Test func cuts() async throws {
        var last = TestEntry.compressed("three", SampleBytes.mixed(400, seed: 3), level: 1)
        last.extended = [(2, [0x64, 0xFF]), (0x54, [1, 2, 3, 4])]
        let entries = [TestEntry("one", Self.text, level: 0), TestEntry("two", Self.text, level: 3), last]
        let bytes = archiveBytes(entries)
        for cut in 0..<bytes.count {
            do {
                try await withArchive(Array(bytes[..<cut])) { (archive: LhaArchive) async throws in
                    for failure in try await archive.verify() {
                        switch failure.error {
                        case .truncated, .invalidHeader: break
                        default: Issue.record("\(cut): \(failure)")
                        }
                    }
                }
            } catch let error as LhaError {
                switch error {
                case .notAnArchive, .invalidHeader: #expect(cut < entries[0].bytes.count)
                default: Issue.record("\(cut): \(error)")
                }
            }
        }
    }

    /// Bytes changed anywhere: an error or an archive, never a crash.
    @Test func hostileHeaders() async throws {
        var rng = SplitMix64(seed: 0x14A)
        var mac = TestEntry("one", Self.text, level: 1)
        mac.system = UInt8(ascii: "m")
        mac.extended = [(2, [0x64, 0xFF]), (0x44, [0x41, 0, 0xFF]), (0x42, [UInt8](repeating: 1, count: 16)), (0x46, [1, 0, 0, 0])]
        let bytes = archiveBytes([mac, TestEntry("two", Self.text, level: 0), TestEntry("three", Self.text), TestEntry("four", Self.text, level: 3)])
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for round in 0..<1500 {
            var damaged = bytes
            for _ in 0..<(1 + rng.next() % 4) { damaged[Int(rng.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: rng.next()) }
            // The sums, mended, so that what they cover is parsed.
            if round % 2 == 0 { damaged[1] = damaged[2..<min(damaged.count, 2 + Int(damaged[0]))].reduce(0, &+) }
            let url = directory.url.appending(path: "damaged")
            try Data(damaged).write(to: url)
            guard let archive = try? LhaArchive(path: FilePath(url.path(percentEncoded: false))) else { continue }
            _ = try await archive.verify()
            _ = Array(archive.entries)
        }
    }

    @Test func recognizing() {
        for level in 0...3 as ClosedRange<UInt8> {
            let bytes = TestEntry("name", Self.text, level: level).bytes
            #expect(hasMagic(Array(bytes)))
            #expect(hasMagic(Array(bytes[..<24])), "A first piece is enough")
            #expect(!hasMagic(Array(bytes[..<21])))
            var other = bytes
            other[3] = UInt8(ascii: "x")
            #expect(!hasMagic(Array(other)))
        }
        var broken = TestEntry("name", Self.text, level: 0)
        broken.breaksSum = true
        #expect(!hasMagic(Array(broken.bytes)))
        #expect(!hasMagic(Array([UInt8]())))
    }

    /// An archive after a program; a header inside DECLHA's own program isn't the archive's.
    @Test func selfExtractors() async throws {
        let archive = archiveBytes([TestEntry("in", Self.text)])
        let program = Array("MZ".utf8) + SampleBytes.random(5000, seed: 2)
        try await withArchive(program + archive) { #expect($0.entries.map(\.path) == ["in"]) }
        #expect(isSelfExtractor(program + archive))
        #expect(!isSelfExtractor(archive) && !isSelfExtractor(program))
        // A header's look-alike in the program: a method's name and a level, and nothing that parses.
        var loose = [UInt8](repeating: 9, count: 40)
        loose.replaceSubrange(2..<7, with: Array("-lh5-".utf8))
        loose[20] = 2
        try await withArchive(program + loose + program + archive) { (archive: LhaArchive) async throws in
            #expect(archive.entries.map(\.path) == ["in"])
        }
        let own = TestEntry("own", [1, 2]).bytes
        try await withArchive(program + Array("LHA-SFX".utf8) + own + [0] + archive) { #expect($0.entries.map(\.path) == ["in"]) }
    }
}
