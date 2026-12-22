import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// tar archives built byte by byte: the edges the step-6 review found (numbers that overflow, sizes no input backs,
/// archives without end blocks, GNU's negative times, chained links, `._` files that aren't AppleDouble, names that
/// spell another format's magic, the archive's own quarantine), each checked against what tar does.
@Suite(.diskLifetimes) struct TarEdgeTests {
    /// A ustar header block, its checksum computed: fields given as octal numbers, or as raw bytes (`sizeField`,
    /// `timeField`: base 256).
    static func header(
        _ name: String, size: Int = 0, type: Character = "0", mode: Int = 0o644, link: String = "", sizeField: [UInt8]? = nil,
        timeField: [UInt8]? = nil
    ) -> [UInt8] {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], at offset: Int) {
            block.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        func octal(_ value: Int, at offset: Int, width: Int) {
            put(Array(String(value, radix: 8).leftPadded(to: width - 1).utf8) + [0], at: offset)
        }
        put(Array(name.utf8), at: 0)
        octal(mode, at: 100, width: 8)
        octal(0, at: 108, width: 8)
        octal(0, at: 116, width: 8)
        if let sizeField { put(sizeField, at: 124) } else { octal(size, at: 124, width: 12) }
        if let timeField { put(timeField, at: 136) } else { octal(1_700_000_000, at: 136, width: 12) }
        block[156] = type.asciiValue!
        put(Array(link.utf8), at: 157)
        put(Array("ustar\0".utf8) + Array("00".utf8), at: 257)
        put([UInt8](repeating: 0x20, count: 8), at: 148)
        let sum = block.reduce(0) { $0 + Int($1) }
        put(Array(String(sum, radix: 8).leftPadded(to: 6).utf8) + [0, 0x20], at: 148)
        return block
    }

    /// An entry: its header, its data, and the data's padding to 512.
    static func entry(_ name: String, _ data: [UInt8] = [], type: Character = "0", mode: Int = 0o644, link: String = "") -> [UInt8] {
        header(name, size: type == "0" ? data.count : 0, type: type, mode: mode, link: link) + padded(data)
    }

    static func padded(_ data: [UInt8]) -> [UInt8] {
        data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
    }

    /// A pax `x` entry holding `records` (`LENGTH KEY=VALUE\n` each, the length counting itself).
    static func pax(_ records: [(String, [UInt8])]) -> [UInt8] {
        var body: [UInt8] = []
        for (key, value) in records {
            let rest = 1 + key.utf8.count + 1 + value.count + 1
            var length = rest + 1
            while String(length).count + rest != length {
                length = String(length).count + rest
            }
            body += Array("\(length) \(key)=".utf8) + value + [0x0A]
        }
        return header("PaxHeader", size: body.count, type: "x") + padded(body)
    }

    static let end = [UInt8](repeating: 0, count: 1024)

    /// A base-256 field of `width` bytes holding `value` (two's complement for a negative one).
    static func base256(_ value: Int, width: Int) -> [UInt8] {
        var field = (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - $0))) }
        if value >= 0 { field[0] = 0x80 }
        return field
    }

    /// Writes `bytes` as `name` in `directory`, opened as a stream archive.
    static func archive(_ bytes: [UInt8], _ name: String = "edge.tar", in directory: TemporaryDirectory) throws -> StreamArchive {
        let file = directory.url.appending(path: name)
        try Data(bytes).write(to: file)
        return try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
    }

    /// Extracts `archive` into `directory/out` (made fresh).
    static func extract(_ archive: StreamArchive, in directory: TemporaryDirectory, options: DestinationOptions = .init()) async throws -> URL {
        let out = directory.url.appending(path: "out-\(UUID().uuidString)")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: options)
        defer { destination.close() }
        try await archive.extract(into: destination)
        return out
    }

    static func attribute(_ url: URL, _ name: String) -> String? {
        ExtendedAttributes.value(name, ofItemAt: FilePath(url.path), maximumCount: 256).map { String(decoding: $0, as: UTF8.self) }
    }

    static func info(_ url: URL) -> stat {
        var info = stat()
        _ = lstat(url.path, &info)
        return info
    }

    /// Numbers that overflow `Int` and sizes no input backs fail as invalid archives, listing and verifying too (they
    /// trapped, or tried to allocate a petabyte).
    @Test func hugeNumbersFailWithoutTrapping() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let nines = Array(String(repeating: "9", count: 19).utf8)
        let archives: [[UInt8]] = [
            Self.pax([("size", nines)]) + Self.entry("f", Array("hello".utf8)) + Self.end,
            Self.pax([("uid", nines)]) + Self.entry("f", Array("hello".utf8)) + Self.end,
            Self.pax([("size", Array(String(Int.max).utf8))]) + Self.entry("f", Array("hello".utf8)) + Self.end,
            Self.header("f", sizeField: Self.base256(Int.max, width: 12)) + Self.end,
            Self.header("PaxHeader", type: "x", sizeField: Self.base256(1 << 50, width: 12)) + Self.end,
        ]
        for (index, bytes) in archives.enumerated() {
            let opened = try Self.archive(bytes, "huge-\(index).tar", in: directory)
            defer { opened.close() }
            await #expect(throws: AEAError.self, "\(index)") { try await opened.forEachEntry { _ in } }
            await #expect(throws: AEAError.self, "\(index)") { try await opened.verify() }
        }
    }

    /// Valid archives this doesn't read say so: calling them invalid would say they're damaged. (macOS's `tar` writes the pax
    /// form for any file with holes.)
    @Test func sparseFilesAreUnsupportedNotInvalid() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let archives = [
            "pax": Self.pax([("GNU.sparse.major", Array("1".utf8))]) + Self.entry("GNUSparseFile.0/a", Array("data".utf8)) + Self.end,
            "gnu": Self.header("a", type: "S") + Self.end,
            "multivolume": Self.header("a", type: "M") + Self.end,
        ]
        for (name, bytes) in archives {
            let opened = try Self.archive(bytes, "\(name).tar", in: directory)
            defer { opened.close() }
            let error = await #expect(throws: AEAError.self) { try await opened.verify() }
            guard case .unsupportedArchive = error else {
                Issue.record("\(name): \(String(describing: error))")
                continue
            }
        }
    }

    /// The archive's own `com.apple.quarantine` (which may say a user approved the file) never replaces the one the
    /// extraction sets; with none set, it's restored as the archive has it.
    @Test func theExtractionsQuarantineWins() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let bytes = Self.pax([("SCHILY.xattr.com.apple.quarantine", Array("00c1;00000000;Approved;".utf8)), ("SCHILY.xattr.user.note", Array("n".utf8))])
            + Self.entry("f", Array("hello".utf8)) + Self.end
        let opened = try Self.archive(bytes, in: directory)
        defer { opened.close() }
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0083;65000000;Safari;".utf8))
        let quarantined = try await Self.extract(opened, in: directory, options: options)
        #expect(Self.attribute(quarantined.appending(path: "f"), "com.apple.quarantine") == TestDisk.current.kept("0083;65000000;Safari;", .extendedAttributes))
        #expect(Self.attribute(quarantined.appending(path: "f"), "user.note") == TestDisk.current.kept("n", .extendedAttributes))
        let plain = try await Self.extract(opened, in: directory)
        #expect(Self.attribute(plain.appending(path: "f"), "com.apple.quarantine") == TestDisk.current.kept("00c1;00000000;Approved;", .extendedAttributes))
    }

    /// Many tars have no end blocks: the stream ending after an entry's data (padded, or with its padding cut) is the
    /// end, whatever the data's size; ending inside a header isn't.
    @Test func endsWithoutEndBlocks() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        for size in [1000, 1024, 3000] {
            let data = SampleBytes.text(size, seed: UInt64(size))
            let full = Self.entry("f", data)
            for bytes in [full, Array(full[..<(512 + size)])] {
                let opened = try Self.archive(bytes, "no-end-\(size)-\(bytes.count).tar", in: directory)
                defer { opened.close() }
                let out = try await Self.extract(opened, in: directory)
                #expect(try [UInt8](Data(contentsOf: out.appending(path: "f"))) == data, "\(size), \(bytes.count)")
            }
            let cut = full + Array(Self.entry("g", data)[..<100])
            let opened = try Self.archive(cut, "cut-\(size).tar", in: directory)
            defer { opened.close() }
            await #expect(throws: AEAError.self) { try await opened.verify() }
        }
    }

    /// GNU tar writes a time before 1970 in base 256, negative (two's complement): read as that time.
    @Test func gnuTimesBefore1970() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let time = -315_619_200 // 1960-01-01.
        let bytes = Self.header("old.txt", size: 4, timeField: Self.base256(time, width: 12)) + Self.padded(Array("old\n".utf8)) + Self.end
        let opened = try Self.archive(bytes, in: directory)
        defer { opened.close() }
        let out = try await Self.extract(opened, in: directory)
        #expect(Self.info(out.appending(path: "old.txt")).modificationTimespec.tv_sec == time)
        // A negative size is still refused.
        let negative = Self.header("f", sizeField: Self.base256(-5, width: 12)) + Self.end
        let refused = try Self.archive(negative, "negative.tar", in: directory)
        defer { refused.close() }
        await #expect(throws: AEAError.self) { try await refused.verify() }
    }

    /// A link to a link's name links the file (the links are made in parallel, in any order).
    @Test func chainedHardLinks() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        var bytes = Self.entry("f0", Array("chain\n".utf8))
        for index in 1...60 {
            bytes += Self.entry("f\(index)", type: "1", link: "f\(index - 1)")
        }
        let opened = try Self.archive(bytes + Self.end, in: directory)
        defer { opened.close() }
        let out = try await Self.extract(opened, in: directory)
        let first = Self.info(out.appending(path: "f0"))
        #expect(first.st_nlink == 61)
        for index in 1...60 {
            #expect(Self.info(out.appending(path: "f\(index)")).st_ino == first.st_ino, "f\(index)")
        }
    }

    /// A link to itself leaves the file as it is (as bsdtar does), even replacing existing items.
    @Test func aLinkToItselfKeepsTheFile() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let bytes = Self.entry("a", Array("kept\n".utf8)) + Self.entry("a", type: "1", link: "a") + Self.end
        let opened = try Self.archive(bytes, in: directory)
        defer { opened.close() }
        var options = DestinationOptions()
        options.existingItems = .replace
        let out = try await Self.extract(opened, in: directory, options: options)
        #expect(try String(contentsOf: out.appending(path: "a"), encoding: .utf8) == "kept\n")
    }

    /// A `._NAME` file that isn't AppleDouble (by its magic) is the file it is, beside its namesake or alone.
    @Test func dotUnderscoreFilesThatArentAppleDouble() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let notes = Array("not apple\n".utf8)
        for (index, bytes) in [Self.entry("._notes", notes) + Self.entry("notes", Array("n\n".utf8)), Self.entry("._notes", notes)].enumerated() {
            let opened = try Self.archive(bytes + Self.end, "dot-\(index).tar", in: directory)
            defer { opened.close() }
            let out = try await Self.extract(opened, in: directory)
            #expect(try [UInt8](Data(contentsOf: out.appending(path: "._notes"))) == notes, "\(index)")
        }
    }

    /// A tar whose first member's name spells a compressed format's magic is a tar.
    @Test func namesThatSpellAMagic() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        for name in ["bvx2-notes.txt", "bv41-notes.txt", "BZh91AY&SY", "PK\u{3}\u{4}-notes.txt", "AA01-notes.txt"] {
            let opened = try Self.archive(Self.entry(name, Array("x\n".utf8)) + Self.end, "magic.tar", in: directory)
            defer { opened.close() }
            #expect(opened.kind == .tar && opened.compression == nil, "\(name)")
            let out = try await Self.extract(opened, in: directory)
            #expect(FileManager.default.fileExists(atPath: out.appending(path: name).path), "\(name)")
        }
    }

    /// A v7 directory (a regular file's type, its name ending in `/`) is a directory; an attribute with an empty name
    /// is passed over (bsdtar ignores it).
    @Test func v7DirectoriesAndEmptyAttributeNames() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let bytes = Self.entry("d/", mode: 0o755) + Self.entry("d/f", Array("f\n".utf8))
            + Self.pax([("SCHILY.xattr.", Array("v".utf8)), ("SCHILY.xattr.user.kept", Array("k".utf8))]) + Self.entry("g", Array("g\n".utf8)) + Self.end
        let opened = try Self.archive(bytes, in: directory)
        defer { opened.close() }
        let out = try await Self.extract(opened, in: directory)
        #expect(Self.info(out.appending(path: "d")).st_mode & S_IFMT == S_IFDIR)
        #expect(FileManager.default.fileExists(atPath: out.appending(path: "d/f").path))
        #expect(Self.attribute(out.appending(path: "g"), "user.kept") == TestDisk.current.kept("k", .extendedAttributes))
    }

    /// macOS tar's `tar -C dir .` writes `._.` for the root before `./`: merged into the root, not a failure.
    @Test(.needs(.extendedAttributes), .systemTools("tar")) func theRootsAppleDouble() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let source = directory.url.appending(path: "root")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("f\n".utf8).write(to: source.appending(path: "f.txt"))
        #expect(throws: Never.self) { try ExtendedAttributes.set("user.rootattr", to: Array("r".utf8), onItemAt: source.path) }
        let file = directory.url.appending(path: "root.tar")
        _ = try ExternalTool.run(ExternalTool.systemTool("tar")!, ["-c", "-f", file.path, "-C", source.path, "."], in: directory.url)
        let opened = try StreamArchive(path: FilePath(file.path(percentEncoded: false)))
        defer { opened.close() }
        let out = try await Self.extract(opened, in: directory)
        #expect(try String(contentsOf: out.appending(path: "f.txt"), encoding: .utf8) == "f\n")
    }

    /// `ditto -c` writes a file's `._NAME` after it, so its attributes come by path once the file is read-only (or
    /// locked): they're still set, and the mode and flags are what the archive says.
    @Test(.needs(.extendedAttributes), .systemTools("ditto")) func attributesAfterAReadOnlyFile() async throws {
        let directory = try TemporaryDirectory(prefix: "TarEdgeTests")
        defer { directory.remove() }
        let source = directory.url.appending(path: "Tree")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appending(path: "readonly.txt")
        try Data("ro\n".utf8).write(to: file)
        #expect(throws: Never.self) { try ExtendedAttributes.set("user.ro", to: Array("kept".utf8), onItemAt: file.path) }
        #expect(chmod(file.path, 0o444) == 0)
        for (name, arguments) in [("tree.cpio", ["-c"]), ("tree.cpgz", ["-c", "-z"])] {
            let archive = directory.url.appending(path: name)
            _ = try ExternalTool.run(ExternalTool.systemTool("ditto")!, arguments + ["Tree", archive.path], in: directory.url)
            let opened = try StreamArchive(path: FilePath(archive.path(percentEncoded: false)))
            defer { opened.close() }
            let out = try await Self.extract(opened, in: directory)
            let extracted = out.appending(path: "readonly.txt")
            #expect(Self.attribute(extracted, "user.ro") == "kept", "\(name)")
            #expect(Self.info(extracted).st_mode & 0o777 == 0o444, "\(name)")
        }
    }
}

private extension String {
    /// Zeros before the string, to `width` characters.
    func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}
