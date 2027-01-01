import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// APFS compression against Apple's tools: `aa extract` on the same files (LZBITMAP byte for byte; LZFSE form and
/// contents), and `xip --expand`'s rules (LZVN) checked rule by rule (a signed `.xip` can't be made in a test).
@Suite(.diskLifetimes, .needs(.fileCompression)) struct DecmpfsTests {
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

    @Test(.systemTools("aa"), arguments: [(UInt8(14), StoragePolicy.appleArchive), (12, .appleArchiveLZFSE)])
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
        try ExternalTool.run(#require(ExternalTool.systemTool("aa")), ["extract", "-i", stream.path, "-d", reference.path])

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
        try await extract(files, into: destination, storage: .compressed(.xipExpand))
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
            ("text", testBytes(1_050_013, seed: 7, compressible: true)),
            ("random", testBytes(1_050_000, seed: 8, compressible: false)),
        ]
        var options = ExtractionSettings()
        let storage = Storage.compressed(.appleArchiveLZFSE)
        options.stagingCapacity = 64 << 10
        let destination = try Destination(directory.filePath("streamed-\(writes)"))
        let (report, source) = try await extract(files, into: destination, options: options, storage: storage, writesPerFile: writes)
        destination.close()
        #expect(source.releaseCount == 2 && report.files == 2)
        let reference = try Destination(directory.filePath("whole"))
        defer { reference.close() }
        var writer = FileWriter(reference)
        for (path, bytes) in files {
            try withPath(path) { try writer.writeFile($0, contents: bytes.span.bytes, storage: storage) }
            let mine = directory.path("streamed-\(writes)/\(path)")
            #expect(try readItem(at: mine).contents == bytes)
            #expect(decmpfsStoredBytes(mine) == decmpfsStoredBytes(directory.path("whole/\(path)")), "\(path)")
        }
    }
}

/// zlib in a resource fork (`decmpfs` type 4, afsctool's Resource Manager layout) on every path: read back through the
/// file system (the kernel decodes type 4, so a wrong layout fails to read), each path's fork byte for byte the one
/// `FileWriter` writes, and the layout checked field by field.
extension DecmpfsTests {
    /// Bytes zlib compresses to about a third: in every 16 KiB, 4 KiB of random bytes, then text. A chunk of them
    /// doesn't fit the attribute (so it's a fork), and zlib's levels store them differently.
    static func zlibData(_ count: Int, seed: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 16_384)
        var block: UInt64 = 0
        while bytes.count < count {
            bytes += testBytes(4_096, seed: seed &+ block, compressible: false) + testBytes(12_288, seed: seed &+ block, compressible: true)
            block += 1
        }
        return Array(bytes.prefix(count))
    }

    /// The 50-byte resource map after the chunks, as zlib4.c (the probe that read back) writes it.
    static let resourceMap: [UInt8] = .init(repeating: 0, count: 25) + [0x1C, 0, 0x32, 0, 0] + Array("cmpf".utf8)
        + [0, 0, 0, 0x0A, 0, 0x01, 0xFF, 0xFF] + [UInt8](repeating: 0, count: 8)

    /// A file to write with zlib, and whether it ends up compressed (`nil`: whichever, by what its blocks would save).
    typealias ZlibCase = (path: String, bytes: [UInt8], isCompressed: Bool?)

    /// The files every path writes: empty, small, about a block, and at and around a chunk, a few, and as many as are written at once, of
    /// bytes that compress and that don't. Only what nobody could doubt says how it's stored; for the rest ``SavingBlocksTests`` has the
    /// disk's own count.
    static let zlibCases: [ZlibCase] = {
        var files: [ZlibCase] = [
            ("empty", [], false),
            ("repeated-20003", [UInt8](repeating: 0x61, count: 20_000) + Array("end".utf8), true),
            ("text-20000", testBytes(20_000, seed: 21, compressible: true), true),
            ("random-200000", testBytes(200_000, seed: 24, compressible: false), false),
            ("random-1100000", testBytes(1_100_000, seed: 25, compressible: false), false),
            ("runs-1048577", SampleTree.runs(1_048_577), true),
        ]
        for size in [1, 111, 112, 3_567, 4_096, 4_097] {
            files.append(("random-\(size)", testBytes(size, seed: UInt64(size), compressible: false), nil))
            files.append(("text-\(size)", testBytes(size, seed: UInt64(size), compressible: true), nil))
        }
        for (index, size) in [3_000, 65_535, 65_536, 65_537, 131_071, 131_072, 131_073, 1_048_575, 1_048_576].enumerated() {
            files.append(("mixed-\(size)", zlibData(size, seed: UInt64(100 + index)), size > 60_000 ? true : nil))
        }
        return files
    }()

    /// Checks one written file: contents read back through the kernel, `UF_COMPRESSED`, what it's stored in, and a fork's layout.
    static func expectZlibFile(_ url: URL, _ bytes: [UInt8], isCompressed: Bool?, _ name: String) throws {
        let item = try readItem(at: url, including: [.contents, .flags])
        let type = decmpfsType(url), stored = decmpfsStoredBytes(url)
        #expect(item.contents == bytes, "\(name): contents")
        #expect(item.isCompressed == (type != nil), "\(name): UF_COMPRESSED")
        if let isCompressed { #expect((type != nil) == isCompressed, "\(name): \(type.map { "type \($0)" } ?? "plain")") }
        switch type {
        case nil: break
        case 4?: expectResourceManagerFork(stored, size: bytes.count, name)
        // The longest attribute the kernel reads (`MAX_DECMPFS_XATTR_SIZE`).
        case 3?: #expect(stored.count <= 3_802, "\(name): the attribute's size")
        case let type?: Issue.record("\(name): type \(type) isn't zlib's")
        }
    }

    /// Writes the cases whole, alone (``FileWriter``), at `level`; returns each one's stored bytes.
    static func writeWhole(_ files: [ZlibCase], into directory: TemporaryDirectory, _ name: String, level: Int? = nil) throws -> [String: [UInt8]] {
        let destination = try Destination(directory.filePath(name))
        defer { destination.close() }
        var writer = FileWriter(destination)
        var stored: [String: [UInt8]] = [:]
        for (path, bytes, isCompressed) in files {
            let form = try withPath(path) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(.zlib, level: level))) }
            let url = directory.path("\(name)/\(path)")
            #expect(form == (decmpfsType(url) == 4 ? .resourceFork : decmpfsType(url) == 3 ? .inline : .plain), "\(path)")
            try expectZlibFile(url, bytes, isCompressed: isCompressed, path)
            stored[path] = decmpfsStoredBytes(url)
        }
        return stored
    }

    /// Checks a type-4 fork (`stored`: the `decmpfs` header, then the fork) against afsctool's layout, for a file of
    /// `size` bytes.
    static func expectResourceManagerFork(_ stored: [UInt8], size: Int, _ name: String) {
        func be(_ at: Int) -> Int { Int(stored[16 + at]) << 24 | Int(stored[17 + at]) << 16 | Int(stored[18 + at]) << 8 | Int(stored[19 + at]) }
        func le(_ at: Int) -> Int { Int(stored[16 + at]) | Int(stored[17 + at]) << 8 | Int(stored[18 + at]) << 16 | Int(stored[19 + at]) << 24 }
        let fork = stored.count - 16
        let chunks = (size + 65_535) / 65_536
        guard fork >= 0x108 + chunks * 8 + 50 else {
            Issue.record("\(name): a fork of \(fork) bytes")
            return
        }
        let mapStart = be(4)
        #expect(be(0) == 0x100 && be(8) == mapStart - 0x100 && be(12) == 50, "\(name): header")
        #expect(mapStart + 50 == fork, "\(name): the map ends the fork")
        #expect(stored[(16 + 16)..<(16 + 0x100)].allSatisfy { $0 == 0 }, "\(name): the header's zeros")
        #expect(be(0x100) == mapStart - 0x104, "\(name): the resource's length")
        #expect(le(0x104) == chunks, "\(name): the chunk count")
        var next = 4 + chunks * 8
        for index in 0..<chunks {
            let offset = le(0x108 + index * 8), count = le(0x10C + index * 8)
            #expect(offset == next && count > 0 && count <= 65_537, "\(name): chunk \(index)")
            next = offset + count
        }
        #expect(0x104 + next == mapStart, "\(name): the chunks end where the map starts")
        #expect(Array(stored.suffix(50)) == resourceMap, "\(name): the map")
    }

    @Test func zlibForksWrittenWhole() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try Self.writeWhole(Self.zlibCases, into: directory, "whole")
    }

    /// An extraction stores each file as `FileWriter` does, whatever is gathered of it first and in however many writes it comes (a
    /// fork that doesn't pay is read back and rewritten plain).
    @Test(arguments: [(1 << 20, 1), (64 << 10, 1), (64 << 10, 7)])
    func zlibForksInAnExtraction(_ staging: Int, _ writes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.zlibCases
        let reference = try Self.writeWhole(files, into: directory, "whole")
        var options = ExtractionSettings()
        options.stagingCapacity = staging
        let destination = try Destination(directory.filePath("out"))
        let entries = files.map { (path: $0.path, bytes: $0.bytes) }
        let (report, source) = try await extract(entries, into: destination, options: options, storage: .compressed(.compressing(.zlib)), writesPerFile: writes)
        destination.close()
        #expect(source.releaseCount == files.count)
        #expect(report.files == files.count)
        for (path, bytes, isCompressed) in files {
            let url = directory.path("out/\(path)")
            try Self.expectZlibFile(url, bytes, isCompressed: isCompressed, path)
            #expect(decmpfsStoredBytes(url) == reference[path], "\(path): stored as written whole")
        }
    }

    /// A file in pieces (compressed in parallel and in place, across bridges, written in turn) stores the fork
    /// `FileWriter` does; an incompressible one is read back from its fork and rewritten plain.
    @Test(arguments: [(12_000, 1_100_017, true), (100_000, 1_100_017, true), (1 << 20, 2_100_017, true), (10_000, 131_073, true), (12_000, 300_001, false)])
    func zlibForksInPieces(_ pieceSize: Int, _ size: Int, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = compressible ? Self.zlibData(size, seed: 31) : testBytes(size, seed: 32, compressible: false)
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var options = ExtractionSettings()
        options.writers = 6
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, storage: .compressed(.compressing(.zlib)), first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            #expect(file.isCompressed)
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        #expect(source.releaseCount == pieces.count + source.retainCount)
        #expect(report.files == 1)
        let url = directory.path("out/big")
        try Self.expectZlibFile(url, bytes, isCompressed: compressible, "big")
        let reference = try Self.writeWhole([("big", bytes, compressible)], into: directory, "whole")
        #expect(decmpfsStoredBytes(url) == reference["big"])
    }

    /// The level changes the bytes: 1 stores more than 6 (the default), 6 more than 9; every level reads back.
    @Test func zlibLevelsChangeTheFork() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files: [ZlibCase] = [("big", Self.zlibData(300_000, seed: 41), true)]
        var stored: [[UInt8]] = []
        for level in [1, 6, 9] {
            try stored.append(Self.writeWhole(files, into: directory, "level-\(level)", level: level)["big"] ?? [])
        }
        #expect(stored[0].count > stored[1].count && stored[1].count > stored[2].count, "\(stored.map(\.count))")
        #expect(try Self.writeWhole(files, into: directory, "default")["big"] == stored[1])
    }

    /// What an archive says a file was stored with is what it's stored with here: that type, where it saves a block; or, asked to, by the
    /// rules of the tool that wrote the archive, the ones compared with it byte for byte (``compressesAsAaExtractDoes(_:_:)``,
    /// ``followsXipExpandsRules()``). (What `aa` does for LZ4 isn't known.) Types nobody checked have
    /// no policy.
    @Test func archivedTypesAreKept() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let text = testBytes(70_000, seed: 61, compressible: true), runs = [UInt8](repeating: 0x61, count: 20_000)
        // (Each codec has a type in an attribute, odd, and one in a fork.)
        let lz4 = try #require(StoragePolicy.forArchivedType(16, asAppleArchive: true))
        for (type, bytes, tool) in [(UInt32(16), text, lz4), (14, text, .appleArchive), (12, text, .appleArchiveLZFSE), (8, text, .lzvnForks), (3, runs, .zlibInline)] {
            let policy = try #require(StoragePolicy.forArchivedType(type))
            for (name, policy) in [("archived", policy), ("tool", tool)] {
                try withPath("\(name)-\(type)") { _ = try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(policy)) }
                let url = directory.path("out/\(name)-\(type)")
                #expect(decmpfsType(url) == type, "\(name) \(type)")
                #expect(try readItem(at: url).contents == bytes, "\(name) \(type)")
            }
            #expect(StoragePolicy.forArchivedType(type, asAppleArchive: true) == tool, "\(type)")
        }
        #expect(StoragePolicy.forArchivedType(4) == nil)
    }

    /// zlib's fork has more overhead (a 264-byte header and count, 8 bytes a chunk, a 50-byte map): its largest file
    /// is smaller than the Apple codecs'.
    @Test func zlibForksFitThirtyTwoBitOffsets() {
        func worst(_ size: Int) -> Int {
            let chunks = (size + 65_535) / 65_536
            return 0x108 + chunks * 8 + size + chunks + 50
        }
        var low = 0, high = Int(UInt32.max)
        while low < high {
            let middle = (low + high + 1) / 2
            if worst(middle) <= Int(UInt32.max) { low = middle } else { high = middle - 1 }
        }
        #expect(Decmpfs.forkFits(size: low, layout: .resourceManager))
        #expect(!Decmpfs.forkFits(size: low + 1, layout: .resourceManager))
        #expect(Decmpfs.forkFits(size: low + 1, layout: .offsets))
        #expect(Decmpfs.forkFits(size: 0, layout: .resourceManager) && !Decmpfs.forkFits(size: 1 << 32, layout: .resourceManager))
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

@Suite(.bulk, .diskLifetimes, .needs(.fileCompression)) struct DecmpfsBulkTests {
    /// zlib forks at every chunk count up to three batches, each a byte short of the boundary, on it, and a byte past
    /// it: written whole (one batch or several), streamed in three writes, and gathered (the 64 KiB staging) all read
    /// back and store the same bytes.
    @Test func zlibForksAtEveryChunkBoundary() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var files: [DecmpfsTests.ZlibCase] = []
        for chunks in 1...48 {
            for delta in [-1, 0, 1] {
                let size = chunks * 65_536 + delta
                files.append(("mixed-\(size)", DecmpfsTests.zlibData(size, seed: UInt64(size)), true))
            }
        }
        let reference = try DecmpfsTests.writeWhole(files, into: directory, "whole", level: 9)
        var options = ExtractionSettings()
        options.stagingCapacity = 64 << 10
        let destination = try Destination(directory.filePath("out"))
        let entries = files.map { (path: $0.path, bytes: $0.bytes) }
        let (report, _) = try await extract(entries, into: destination, options: options, storage: .compressed(.compressing(.zlib, level: 9)), writesPerFile: 3)
        destination.close()
        #expect(report.files == files.count)
        for (path, bytes, isCompressed) in files {
            let url = directory.path("out/\(path)")
            try DecmpfsTests.expectZlibFile(url, bytes, isCompressed: isCompressed, path)
            #expect(decmpfsStoredBytes(url) == reference[path], "\(path)")
        }
    }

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
        #expect(report.files == 1 && report.fileBytes == size)
        #expect(decmpfsType(directory.path("out/huge")) == nil)
    }
}
