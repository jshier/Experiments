import Bytes
import BytesTesting
import BytesTestSupport
import Darwin
import Disk
import DiskTestSupport
import Foundation
import System
import Testing

/// APFS compression against Apple's tools: `aa extract` on the same files (LZBITMAP byte for byte; LZFSE form and
/// contents), and `xip --expand`'s rules (LZVN) checked rule by rule (a signed `.xip` can't be made in a test).
@Suite(.diskLifetimes) struct DecmpfsTests {
    /// Writes Apple Archive streams with exactly the fields asked for, including Xcode's `AFT` (what `aa archive` can't
    /// make).
    struct ArchiveStreamWriter {
        private(set) var bytes: [UInt8] = []

        private static func field(_ key: String, _ subtype: Character) -> [UInt8] {
            Array(key.utf8) + [UInt8(ascii: subtype.unicodeScalars.first!)]
        }

        /// `TYP`, then `PAT` with the path, then `MOD`.
        private static func fields(type: Character, path: String, mode: UInt16) -> [UInt8] {
            var fields = field("TYP", "1") + [UInt8(ascii: type.unicodeScalars.first!)] + field("PAT", "P")
            fields.append(UInt16(path.utf8.count), as: Byte2.self, .littleEndian)
            fields += Array(path.utf8) + field("MOD", "2")
            fields.append(mode, as: Byte2.self, .littleEndian)
            return fields
        }

        private mutating func append(_ fields: [UInt8], _ data: [UInt8] = []) {
            bytes += Array("AA01".utf8)
            bytes.append(UInt16(6 + fields.count), as: Byte2.self, .littleEndian)
            bytes += fields + data
        }

        mutating func directory(_ path: String) {
            append(Self.fields(type: "D", path: path, mode: 0o755))
        }

        mutating func file(_ path: String, _ data: [UInt8], diskCompression: UInt8) {
            var fields = Self.fields(type: "F", path: path, mode: 0o644)
            if data.count < 65_536 {
                fields += Self.field("DAT", "A")
                fields.append(UInt16(data.count), as: Byte2.self, .littleEndian)
            } else {
                fields += Self.field("DAT", "B")
                fields.append(UInt32(data.count), as: Byte4.self, .littleEndian)
            }
            fields += Self.field("FLG", "1") + [0x20] + Self.field("AFT", "1") + [diskCompression]
            append(fields, data)
        }
    }

    /// Small files at many sizes (where the room an encoder gets changes its output), and files whose last chunk is
    /// short, against `aa extract`.
    static var cases: [(String, [UInt8])] {
        var files: [(String, [UInt8])] = []
        let sizes = Array(stride(from: 20, through: 4_200, by: 167)) + [65_536 + 168, 131_072 + 280, 300_007]
        for (index, size) in sizes.enumerated() {
            for compressible in [true, false] where compressible || index % 6 == 0 {
                files.append(("\(compressible ? "text" : "random")-\(size)", testBytes(size, seed: UInt64(index * 2 + (compressible ? 0 : 1)), compressible: compressible)))
            }
        }
        return files
    }

    @Test(arguments: [(UInt8(14), StoragePolicy.appleArchive), (12, .appleArchiveLZFSE)])
    func compressesAsAaExtractDoes(_ type: UInt8, _ policy: StoragePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.cases
        var writer = ArchiveStreamWriter()
        writer.directory("")
        for (path, bytes) in files {
            writer.file(path, bytes, diskCompression: type)
        }
        let stream = directory.path("files.aar")
        try Data(writer.bytes).write(to: stream)
        let reference = directory.path("reference")
        try ExternalTool.run("/usr/bin/aa", ["extract", "-i", stream.path, "-d", reference.path])

        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let (report, source) = try await extract(files.map { ($0.0, $0.1) }, into: destination, storage: .compressed(policy))
        #expect(source.releaseCount == files.count)
        #expect(report.files == files.count)
        var compressed = 0
        for (path, bytes) in files {
            let mine = directory.path("out/\(path)"), theirs = reference.appending(path: path)
            #expect(try readItem(at: mine).contents == bytes, "\(path)")
            let theirType = decmpfsType(theirs)
            #expect(decmpfsType(mine) == theirType, "\(path): Apple's \(theirType.map(String.init) ?? "plain")")
            if type == 14 { #expect(decmpfsStoredBytes(mine) == decmpfsStoredBytes(theirs), "\(path): stored bytes") }
            if theirType != nil { compressed += 1 }
        }
        #expect(compressed > files.count / 2)
        #expect(report.inlineFiles + report.forkFiles == compressed)
    }

    /// `xip --expand`'s rules: plain at 16 KiB and under, PNGs plain, the fork kept at four fifths of the 4 KiB blocks
    /// and dropped past it, never inline, and short last chunks given only their own room (LZVN's raw marker 0x06).
    @Test func followsXipExpandsRules() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + testBytes(40_000, seed: 1, compressible: true)
        // Random bytes padded with text: the fork's share of the blocks crosses 4/5 between these.
        func mixed(_ size: Int, randomShare: Double) -> [UInt8] {
            let random = Int(Double(size) * randomShare)
            return testBytes(random, seed: 9, compressible: false) + testBytes(size - random, seed: 10, compressible: true)
        }
        let files: [(String, [UInt8])] = [
            ("small", testBytes(16_384, seed: 2, compressible: true)),
            ("over", testBytes(16_385, seed: 3, compressible: true)),
            ("image.png", png),
            ("mostly-random", mixed(400_000, randomShare: 0.85)),
            ("half-random", mixed(400_000, randomShare: 0.5)),
            ("short-tail", testBytes(65_536 * 2 + 30, seed: 4, compressible: true)),
        ]
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let (report, _) = try await extract(files, into: destination, storage: .compressed(.xipExpand))
        #expect(report.inlineFiles == 0)
        let out = directory.path("out")
        #expect(decmpfsType(out.appending(path: "small")) == nil)
        #expect(decmpfsType(out.appending(path: "over")) == 8)
        #expect(decmpfsType(out.appending(path: "image.png")) == nil)
        #expect(decmpfsType(out.appending(path: "mostly-random")) == nil)
        #expect(decmpfsType(out.appending(path: "half-random")) == 8)
        for (path, bytes) in files {
            #expect(try readItem(at: out.appending(path: path)).contents == bytes, "\(path)")
        }
        // The short last chunk (30 bytes, under LZVN's room): stored raw behind 0x06.
        let stored = decmpfsStoredBytes(out.appending(path: "short-tail"))
        let fork = Array(stored.dropFirst(16))
        let lastStart = Int(UInt32(fork[8]) | UInt32(fork[9]) << 8 | UInt32(fork[10]) << 16 | UInt32(fork[11]) << 24)
        #expect(fork[lastStart] == 0x06)
        // The block rule exactly.
        let policy = StoragePolicy.xipExpand
        #expect(policy.pays(4096 * 4, 4096 * 5))
        #expect(!policy.pays(4096 * 4 + 1, 4096 * 5))
    }

    /// A resource fork among a compressed file's attachments (AppleDouble from a ZIP, cpio, or tar carries one): setting
    /// it makes the kernel decompress the file (its data intact, `UF_COMPRESSED` gone, the fork the archive's). The
    /// report said it was stored compressed; it says plain now, for files compressed inline and in a fork, with
    /// attachments planned or given by path.
    @Test(arguments: [false, true])
    func aResourceForkDecompressesAndIsCountedSo(_ byPath: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let files = [testBytes(200_000, seed: 1, compressible: true), [UInt8](repeating: 0x61, count: 20_000)]
        var blob = ExtendedAttributeBlob()
        let fork = Array("RESOURCE FORK DATA".utf8)
        blob.append(name: "com.apple.ResourceFork", value: fork.span.bytes)
        let report = try await Extraction.run(into: destination, source: ArraySource(files)) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, name) in ["forked", "inline"].enumerated() {
                let token = try await planFile(&planner, name, index: index, size: files[index].count, storage: .compressed(.appleArchive), attachments: !byPath)
                if byPath {
                    try withPath(name) { path throws(DiskError) in
                        try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
                    }
                } else {
                    try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
                }
            }
        }
        #expect(report.files == 2)
        #expect(report.plainFiles == 2)
        #expect(report.forkFiles == 0)
        #expect(report.inlineFiles == 0)
        for (index, name) in ["forked", "inline"].enumerated() {
            let item = try readItem(at: directory.path("out/" + name), including: [.contents, .flags])
            #expect(item.contents == files[index] && item.isCompressed == false, "\(name)")
            #expect(extendedAttribute("com.apple.ResourceFork", of: directory.path("out/" + name)) == fork, "\(name)")
        }
    }

    /// The one limit every path (whole, streamed, in pieces) compresses under: the worst-case fork, every chunk raw
    /// behind a table of `chunks + 1` offsets, fits 32-bit offsets. 65,531 chunks and 15 bytes do (the fork ends at
    /// `UInt32.max`); one byte more doesn't (it ends at 2^32, where a streamed incompressible file trapped storing its
    /// end in the table).
    @Test func forksFitThirtyTwoBitOffsets() {
        let largest = 65_531 * 65_536 + 15
        #expect(Decmpfs.forkFits(size: largest))
        #expect((65_532 + 1) * 4 + largest + 65_532 == Int(UInt32.max))
        #expect(!Decmpfs.forkFits(size: largest + 1))
        #expect(Decmpfs.forkFits(size: 0) && Decmpfs.forkFits(size: 1) && Decmpfs.forkFits(size: 1 << 31))
        #expect(!Decmpfs.forkFits(size: 1 << 32) && !Decmpfs.forkFits(size: Int.max) && !Decmpfs.forkFits(size: -1))
    }

    /// zlib (type 3) inline, read back through the kernel; files whose attribute wouldn't fit stay plain.
    @Test func zlibInline() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let small = [UInt8](repeating: 0x61, count: 20_000) + Array("end".utf8)
        let large = testBytes(200_000, seed: 6, compressible: true)
        #expect(try withPath("small") { try writer.writeFile($0, contents: small.span.bytes, storage: .compressed(.zlibInline)) } == .inline)
        #expect(try withPath("large") { try writer.writeFile($0, contents: large.span.bytes, storage: .compressed(.zlibInline)) } == .plain)
        #expect(decmpfsType(directory.path("out/small")) == 3)
        #expect(try readItem(at: directory.path("out/small")).contents == small)
        #expect(try readItem(at: directory.path("out/large")).contents == large)
    }

    /// A streamed file (written in several writes, bigger than the staging buffer) is stored as the same file written
    /// whole: the same fork bytes; and one whose fork doesn't pay is rewritten plain from the fork.
    @Test(arguments: [1, 7])
    func streamedFilesMatchWholeOnes(_ writes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files: [(String, [UInt8])] = [
            ("text", testBytes(3_000_000 + 13, seed: 7, compressible: true)),
            ("random", testBytes(1_500_000, seed: 8, compressible: false)),
        ]
        var options = ExtractionSettings()
        options.stagingCapacity = 64 << 10
        let destination = try Destination(directory.filePath("streamed-\(writes)"))
        let (report, source) = try await extract(files, into: destination, options: options, storage: .compressed(.appleArchive), writesPerFile: writes)
        destination.close()
        #expect(source.releaseCount == 2)
        #expect(report.forkFiles == 1 && report.plainFiles == 1)
        let reference = try Destination(directory.filePath("whole"))
        defer { reference.close() }
        var writer = FileWriter(reference)
        for (path, bytes) in files {
            try withPath(path) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.appleArchive)) }
            let mine = directory.path("streamed-\(writes)/\(path)")
            #expect(try readItem(at: mine).contents == bytes)
            #expect(decmpfsStoredBytes(mine) == decmpfsStoredBytes(directory.path("whole/\(path)")), "\(path)")
        }
    }
}

/// One buffer of random bytes written until `size` (a streamed file far bigger than memory needs to be).
private final class RepeatingSource: ContentSource, @unchecked Sendable {
    // Unchecked: immutable after `init`.
    let buffer: [UInt8]
    let size: Int

    init(size: Int) {
        buffer = testBytes(1 << 20, seed: 9, compressible: false)
        self.size = size
    }

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
        var written = 0
        let buffer = buffer
        while written < size {
            let count = min(buffer.count, size - written)
            do throws(DiskError) {
                let span = buffer.span.bytes.extracting(0..<count)
                try await output.write(span)
            } catch {
                throw .disk(error)
            }
            written += count
        }
    }

    func release(_ contents: Int) {}
}

@Suite(.bulk, .diskLifetimes) struct DecmpfsBulkTests {
    /// A streamed, incompressible file one byte past the fork's limit (`Decmpfs.forkFits`) is written plain: its fork's
    /// next table entry trapped past 4 GiB. Opt-in: it writes 4 GiB (`DISK_HUGE=1`).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DISK_HUGE"] != nil, "writes a 4 GiB file: set DISK_HUGE=1"))
    func aStreamedFilePastTheForkLimitIsPlain() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let size = 65_531 * 65_536 + 16
        let report = try await Extraction.run(into: destination, source: RepeatingSource(size: size)) { (planner: inout Planner<RepeatingSource>) throws(DiskError) in
            let name = Array("huge".utf8)
            _ = try await planner.file(EntryPath(validating: name.span.bytes), size: size, contents: 0, storage: .compressed(.appleArchive))
        }
        #expect(report.plainFiles == 1 && report.fileBytes == size)
    }
}
