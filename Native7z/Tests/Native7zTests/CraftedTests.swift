import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Testing

/// Archives written here, a header at a time: one folder per ``Folder`` (one coder each), its substreams in order, then
/// the entries (each with a stream takes the next substream).
enum Crafted {
    struct Folder {
        var method: [UInt8] = [0x00]
        var properties: [UInt8] = []
        var packed: [UInt8]
        /// The folder's unpack size: the packed size, unless claimed otherwise.
        var size: UInt64?
        /// Its substreams' sizes: one of the whole folder, unless given.
        var substreams: [UInt64]?
        /// Their CRCs: computed from `packed` (the Copy coder's data is its packed bytes) unless given; `nil` none.
        var crcs: [UInt32]??

        var unpackSize: UInt64 { size ?? UInt64(packed.count) }
        var substreamSizes: [UInt64] { substreams ?? [unpackSize] }
    }

    struct Entry {
        var name: String
        /// A directory: an empty stream that isn't an empty file.
        var isDirectory = false
        /// An empty file.
        var isEmpty = false
        /// Windows' attributes, a Unix mode in the high half with 0x8000.
        var attributes: UInt32?

        static func file(_ name: String, mode: UInt32 = 0o100644) -> Entry {
            Entry(name: name, attributes: 0x8000 | mode << 16)
        }

        static func link(_ name: String) -> Entry {
            Entry(name: name, attributes: 0x8000 | 0o120777 << 16)
        }

        static func directory(_ name: String) -> Entry {
            Entry(name: name, isDirectory: true, attributes: 0x10 | 0x8000 | 0o040755 << 16)
        }
    }

    static func number(_ value: UInt64) -> [UInt8] { HostileTests.number(value) }

    /// Bits, most significant first.
    static func bits(_ values: [Bool]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: (values.count + 7) / 8)
        for (index, value) in values.enumerated() where value {
            bytes[index / 8] |= 0x80 >> UInt8(index % 8)
        }
        return bytes
    }

    /// A property: its ID, size, and data.
    static func property(_ id: UInt8, _ data: [UInt8]) -> [UInt8] {
        [id] + number(UInt64(data.count)) + data
    }

    /// The archive: the folders' packed bytes back to back, then the header.
    static func archive(_ folders: [Folder], _ entries: [Entry]) -> [UInt8] {
        var header: [UInt8] = [0x01]
        if !folders.isEmpty {
            header += [0x04]
            header += [0x06] + number(0) + number(UInt64(folders.count)) + [0x09]
            for folder in folders {
                header += number(UInt64(folder.packed.count))
            }
            header += [0x00]
            header += [0x07, 0x0B] + number(UInt64(folders.count)) + [0x00]
            for folder in folders {
                let flags = UInt8(folder.method.count) | (folder.properties.isEmpty ? 0 : 0x20)
                header += number(1) + [flags] + folder.method
                if !folder.properties.isEmpty { header += number(UInt64(folder.properties.count)) + folder.properties }
            }
            header += [0x0C]
            for folder in folders {
                header += number(folder.unpackSize)
            }
            header += [0x00]
            header += [0x08, 0x0D]
            for folder in folders {
                header += number(UInt64(folder.substreamSizes.count))
            }
            header += [0x09]
            for folder in folders {
                for size in folder.substreamSizes.dropLast() {
                    header += number(size)
                }
            }
            // CRCs: every substream's, defined or not.
            var crcs: [UInt32?] = []
            for folder in folders {
                switch folder.crcs {
                case let .some(.some(given)):
                    crcs += given.map(Optional.some)
                case .some(.none):
                    crcs += Array(repeating: nil, count: folder.substreamSizes.count)
                case .none:
                    var offset = 0
                    for size in folder.substreamSizes {
                        let end = min(offset + Int(size), folder.packed.count)
                        crcs.append(CRC32.checksum(Array(folder.packed[min(offset, end)..<end]).span.bytes))
                        offset += Int(size)
                    }
                }
            }
            if crcs.contains(where: { $0 != nil }) {
                header += [0x0A, 0x00] + bits(crcs.map { $0 != nil })
                for crc in crcs.compactMap(\.self) {
                    header += HostileTests.little32(crc)
                }
            }
            header += [0x00, 0x00]
        }
        header += [0x05] + number(UInt64(entries.count))
        let empty = entries.map { $0.isDirectory || $0.isEmpty }
        if empty.contains(true) {
            header += property(0x0E, bits(empty))
            let emptyFiles = entries.filter { $0.isDirectory || $0.isEmpty }.map(\.isEmpty)
            if emptyFiles.contains(true) { header += property(0x0F, bits(emptyFiles)) }
        }
        var names: [UInt8] = [0x00]
        for entry in entries {
            names += entry.name.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] } + [0, 0]
        }
        header += property(0x11, names)
        if entries.contains(where: { $0.attributes != nil }) {
            var data: [UInt8] = [0x00] + bits(entries.map { $0.attributes != nil }) + [0x00]
            for attributes in entries.compactMap(\.attributes) {
                data += HostileTests.little32(attributes)
            }
            header += property(0x15, data)
        }
        header += [0x00, 0x00]
        return HostileTests.archive(packed: folders.flatMap(\.packed), header: header)
    }

    /// Stored files and links, a folder each: `(entry, data)`.
    static func stored(_ items: [(Entry, String)]) -> [UInt8] {
        archive(items.map { Folder(packed: Array($0.1.utf8)) }, items.map(\.0))
    }

    /// `bytes` written to `name` in `directory`, opened.
    static func open(_ bytes: [UInt8], named name: String, in directory: TemporaryDirectory, password: String? = nil) throws -> SevenZipArchive {
        let url = directory.path(name)
        try Data(bytes).write(to: url)
        return try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: password)
    }

    /// LZMA2's uncompressed chunks of `pieces`, each resetting the dictionary, and the end marker.
    static func lzma2(_ pieces: [[UInt8]]) -> [UInt8] {
        var bytes: [UInt8] = []
        for piece in pieces {
            bytes += [0x01, UInt8((piece.count - 1) >> 8), UInt8(truncatingIfNeeded: piece.count - 1)] + piece
        }
        return bytes + [0x00]
    }
}

/// Headers and layouts made to hurt: each must fail with an error, never trap or allocate what it claims.
@Suite(.diskLifetimes)
struct CraftedTests {
    /// A coder with no inputs left its folder with no packed stream, and the sizes' check indexed pack offsets that
    /// weren't there (with no pack info): refused as damage, in the header and in an encoded header.
    @Test
    func coderWithNoInputs() throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        // One folder: one Copy coder declaring 0 inputs and 1 output; no pack info.
        let folder: [UInt8] = [0x0B, 0x01, 0x00, 0x01, 0x11, 0x00, 0x00, 0x01, 0x0C, 0x05, 0x00]
        let names: [UInt8] = [0x00, 0x66, 0x00, 0x00, 0x00]
        let header: [UInt8] = [0x01, 0x04, 0x07] + folder + [0x00, 0x05, 0x01] + Crafted.property(0x11, names) + [0x00, 0x00]
        #expect(throws: SevenZipError.invalidHeader("folder's coders (a coder with no inputs)")) {
            _ = try Crafted.open(HostileTests.archive(packed: [], header: header), named: "plain.7z", in: directory)
        }
        let encoded: [UInt8] = [0x17, 0x07] + folder + [0x00]
        #expect(throws: SevenZipError.invalidHeader("folder's coders (a coder with no inputs)")) {
            _ = try Crafted.open(HostileTests.archive(packed: [], header: encoded), named: "encoded.7z", in: directory)
        }
    }

    /// LZMA2's dictionary byte past 40 names no size (it once indexed past the xz framings LZMA2 was decoded behind,
    /// when its folder was split at its blocks): refused as unsupported properties for the folder's entries, however
    /// it's read.
    @Test
    func lzma2DictionaryPastForty() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let first = [UInt8](repeating: 0x61, count: 300), second = [UInt8](repeating: 0x62, count: 200)
        let entries: [Crafted.Entry] = [.file("a"), .file("b")]
        var options = SevenZipExtractionOptions()
        // A segment per block: the split path.
        options.minimumSegment = 0
        options.disk.stopsOnFirstFailure = false
        for dictionary: UInt8 in [16, 40, 41, 0xFF] {
            let folder = Crafted.Folder(
                method: [0x21], properties: [dictionary], packed: Crafted.lzma2([first, second]), size: 500, substreams: [300, 200],
                crcs: [CRC32.checksum(first.span.bytes), CRC32.checksum(second.span.bytes)]
            )
            let archive = try Crafted.open(Crafted.archive([folder], entries), named: "dictionary-\(dictionary).7z", in: directory)
            let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "out-\(dictionary)", options: options)
            let failures = try await archive.verify()
            if dictionary <= 40 {
                #expect(summary.failures.isEmpty, "\(dictionary): \(summary.failures)")
                #expect(failures.isEmpty)
                #expect(try Data(contentsOf: root.appending(path: "b")) == Data(second))
            } else {
                #expect(summary.failures.map(\.error) == [.unsupportedFeature("LZMA2 properties"), .unsupportedFeature("LZMA2 properties")])
                #expect(failures.map(\.error) == [.unsupportedFeature("LZMA2 properties"), .unsupportedFeature("LZMA2 properties")])
                #expect(throws: SevenZipError.unsupportedFeature("LZMA2 properties")) { _ = try archive.contents(of: archive.entries[1]) }
            }
        }
    }

    /// Verification splits a folder of LZMA2 blocks into runs, as extraction does, and combines each entry's CRC from
    /// its pieces: entries crossing runs (one across three), a wrong CRC on one of them, and a block that fails to
    /// decode. Split, an undecodable block fails only the entries with bytes in it; whole (`minimumSegment` past the
    /// folder), every entry from the first in it on, as before.
    @Test
    func verificationCombinesRuns() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var generator = SplitMix64(seed: 7)
        let blocks = [300, 200, 250, 150].map { count in (0..<count).map { _ in UInt8(truncatingIfNeeded: generator.next()) } }
        let data = blocks.flatMap(\.self)
        func crc(_ range: Range<Int>) -> UInt32 {
            CRC32.checksum(Array(data[range]).span.bytes)
        }
        let entries: [Crafted.Entry] = [.file("a"), .file("b"), .file("c")]
        // a: blocks 0–1; b: 1, 2, and 3; c: 3.
        let sizes: [UInt64] = [350, 450, 100]
        let ranges = [0..<350, 350..<800, 800..<900]
        // An LZMA chunk resetting everything, whose range coder doesn't start with 0: undecodable, its sizes intact.
        let undecodable: [UInt8] = [0xE0, 0x00, 0xC7, 0x00, 0x09, 0x5D, 0xFF] + [UInt8](repeating: 0, count: 9)
        let cases: [(name: String, packed: [UInt8], crcs: [UInt32], split: [String], whole: [String])] = [
            ("intact", Crafted.lzma2(blocks), ranges.map(crc), [], []),
            ("wrong-crc", Crafted.lzma2(blocks), [crc(ranges[0]), crc(ranges[1]) ^ 1, crc(ranges[2])], ["b"], ["b"]),
            (
                "undecodable", Array(Crafted.lzma2([blocks[0]]).dropLast()) + undecodable + Crafted.lzma2([blocks[2], blocks[3]]),
                ranges.map(crc), ["a", "b"], ["a", "b", "c"]
            ),
        ]
        for testCase in cases {
            let folder = Crafted.Folder(method: [0x21], properties: [16], packed: testCase.packed, size: 900, substreams: sizes, crcs: testCase.crcs)
            let archive = try Crafted.open(Crafted.archive([folder], entries), named: "\(testCase.name).7z", in: directory)
            for (minimumSegment, expected) in [(0, testCase.split), (1 << 20, testCase.whole)] {
                for decoders in [1, 3] {
                    var options = SevenZipExtractionOptions()
                    options.minimumSegment = minimumSegment
                    options.maxDecoders = decoders
                    let failures = try await archive.verify(options: options)
                    #expect(failures.map(\.entry.path) == expected, "\(testCase.name), \(minimumSegment), \(decoders): \(failures)")
                    if testCase.name == "undecodable" {
                        #expect(!failures.contains { if case .crcMismatch = $0.error { true } else { false } }, "\(failures)")
                    }
                }
            }
        }
        // An empty entry first, in no run, whose CRC isn't that of no bytes: it fails split, merged two blocks a run
        // (400), and whole (until review, split folders never checked it).
        let empty = Crafted.Folder(
            method: [0x21], properties: [16], packed: Crafted.lzma2(blocks), size: 900, substreams: [0] + sizes, crcs: [1] + ranges.map(crc)
        )
        let archive = try Crafted.open(Crafted.archive([empty], [.file("e")] + entries), named: "empty-first.7z", in: directory)
        for minimumSegment in [0, 400, 1 << 20] {
            var options = SevenZipExtractionOptions()
            options.minimumSegment = minimumSegment
            let failures = try await archive.verify(options: options)
            #expect(failures.map(\.entry.path) == ["e"], "\(minimumSegment): \(failures)")
        }
    }

    /// A link's claimed size made its capture buffer before anything was decoded (a 176-byte archive took 2 GB): a
    /// link too long to be a target is refused before anything is read or allocated for it, in every layout.
    @Test
    func oversizedLinksAreRefused() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        // A solid Copy folder claiming 64 MiB from 64 bytes: a link of all but its last byte, then a file.
        let claimed: UInt64 = 64 << 20
        let solid = Crafted.Folder(packed: Array(repeating: 0x4C, count: 64), size: claimed, substreams: [claimed - 1, 1], crcs: .some(nil))
        let segmented = try Crafted.open(Crafted.archive([solid], [.link("link"), .file("file")]), named: "segmented.7z", in: directory)
        // A stored link of 64 KiB.
        let stored = try Crafted.open(Crafted.stored([(.link("link"), String(repeating: "a", count: 64 << 10))]), named: "stored.7z", in: directory)
        for (name, archive) in [("segmented", segmented), ("stored", stored)] {
            let link = archive.entries[0]
            let refusal = SevenZipError.unsupportedFeature("a symbolic link target of \(link.size) bytes")
            #expect(throws: refusal) { _ = try archive.linkTarget(of: link) }
            let (summary, root) = try await Fixtures.extract(archive, into: directory, name: name, options: options)
            #expect(summary.failures.first?.error == refusal, "\(name): \(summary.failures)")
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: "link").path(percentEncoded: false))) == nil)
        }
    }

    /// An encrypted folder whose coders can't be decoded isn't a wrong password: `checkPassword()` throws why.
    @Test
    func checkPasswordReportsUnsupportedMethods() throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        // An unknown method (coder 0) over 7zAES (coder 1), which reads the pack stream.
        let header = HostileTests.header(
            coders: [([0x7F, 0x7F, 0x7F], 1), ([0x06, 0xF1, 0x07, 0x01], 1)], bindings: [(0, 1)], packedInputs: [1], packSize: 16,
            unpackSizes: [16, 16]
        )
        let archive = try Crafted.open(HostileTests.archive(packed: Array(repeating: 0, count: 16), header: header), named: "aes.7z", in: directory, password: "secret")
        #expect(archive.hasEncryptedData)
        #expect(throws: SevenZipError.unsupportedMethod(0x7F7F7F, "f0")) { _ = try archive.checkPassword() }
        #expect(!archive.isPasswordVerified)
    }

    // Names that clean to one path (`a.txt`, `./a.txt`, `d//a.txt`), with the writers' order forced: DuplicateTests.

    /// Links pointing out of the destination are made as stored (as every format here makes them), and nothing is ever
    /// written through one: a link then a file beneath it, a file then a link at its path, a link then a directory of
    /// the same name with contents, a link to a link.
    @Test(arguments: [ExistingItemPolicy.fail, .replace, .skip])
    func nothingIsWrittenThroughLinks(policy: ExistingItemPolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let target = outside.path(percentEncoded: false)
        let cases: [(String, [(Crafted.Entry, String)])] = [
            ("link-then-file", [(.link("d"), target), (.file("d/x"), "payload")]),
            ("file-then-link", [(.file("f"), "data"), (.link("f"), target + "/f")]),
            ("link-then-directory", [(.link("d"), target), (.directory("d"), ""), (.file("d/y"), "payload")]),
            ("link-to-link", [(.link("a"), "b"), (.link("b"), target), (.file("a/z"), "payload"), (.file("b/z"), "payload")]),
            ("relative", [(.link("up"), "../outside"), (.file("up/w"), "payload")]),
        ]
        var options = SevenZipExtractionOptions()
        options.existingItems = policy
        options.disk.stopsOnFirstFailure = false
        for (name, items) in cases {
            let folders = items.filter { !$0.0.isDirectory }.map { Crafted.Folder(packed: Array($0.1.utf8)) }
            let archive = try Crafted.open(Crafted.archive(folders, items.map(\.0)), named: "\(name).7z", in: directory)
            _ = try await Fixtures.extract(archive, into: directory, name: "out-\(name)", options: options)
            #expect(try FileManager.default.contentsOfDirectory(atPath: target).isEmpty, "\(name), \(policy): written through a link")
        }
    }

    /// A file or link with no name is named after the archive less its extension, as `7zz x` names it (with a `~` when
    /// it has none); a file whose name cleans to nothing is a failure, not skipped silently; a directory named nothing
    /// is the destination.
    @Test
    func unnamedEntries() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = Crafted.stored([(.file(""), "abc")])
        for (archiveName, written) in [("empty-names.7z", "empty-names"), ("odd.name.bin", "odd.name"), ("plain", "plain~")] {
            let archive = try Crafted.open(bytes, named: archiveName, in: directory)
            var events: [String] = []
            let observer = SevenZipExtractionObserver { event in
                if case let .pathAdjusted(_, path) = event { events.append(path.string) }
            }
            let root = directory.path("out-\(archiveName)")
            let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), observer: observer)
            #expect(summary.failures.isEmpty)
            #expect(try String(contentsOf: root.appending(path: written), encoding: .utf8) == "abc", "\(archiveName)")
            #expect(events == [written])
        }
        // Names that clean to nothing: the files fail, the directory is skipped, the rest is extracted.
        let items: [(Crafted.Entry, String)] = [(.file(".."), "a"), (.file("."), "b"), (.directory("."), ""), (.file("x"), "e")]
        let folders = items.filter { !$0.0.isDirectory }.map { Crafted.Folder(packed: Array($0.1.utf8)) }
        let archive = try Crafted.open(Crafted.archive(folders, items.map(\.0)), named: "dots.7z", in: directory)
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "dots", options: options)
        #expect(summary.failures.map(\.error) == [.disk(.unsafePath("..")), .disk(.unsafePath("."))])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) == ["x"])
        await #expect(throws: SevenZipError.disk(.unsafePath(".."))) { _ = try await Fixtures.extract(archive, into: directory, name: "dots-stop") }
    }
}
