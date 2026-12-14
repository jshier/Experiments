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

    /// A file to write with zlib, and the `decmpfs` type it's stored with (`nil`: plain).
    typealias ZlibCase = (path: String, bytes: [UInt8], type: UInt32?)

    /// The files every path writes: empty, inline (3), at the inline limit, forks (4) at and around chunk and batch
    /// boundaries, and incompressible ones whose fork doesn't pay (plain).
    static var zlibCases: [ZlibCase] {
        var files: [ZlibCase] = [
            ("empty", [], nil),
            ("tiny", Array("zlib".utf8), 3),
            ("repeated-20003", [UInt8](repeating: 0x61, count: 20_000) + Array("end".utf8), 3),
            // One chunk that compresses too big for the attribute: a one-chunk fork.
            ("text-20000", testBytes(20_000, seed: 21, compressible: true), 4),
            // Raw behind the marker: 16 + 1 + 3,567 bytes is the largest attribute (3,584); one byte more stays plain.
            ("random-3567", testBytes(3_567, seed: 22, compressible: false), 3),
            ("random-3568", testBytes(3_568, seed: 23, compressible: false), nil),
            ("random-200000", testBytes(200_000, seed: 24, compressible: false), nil),
            ("random-1100000", testBytes(1_100_000, seed: 25, compressible: false), nil),
        ]
        let sizes = [1, 3_000, 65_535, 65_536, 65_537, 131_071, 131_072, 131_073, 1_048_575, 1_048_576, 1_048_577, 3_000_013]
        for (index, size) in sizes.enumerated() {
            files.append(("mixed-\(size)", zlibData(size, seed: UInt64(100 + index)), size < 65_535 ? 3 : 4))
        }
        return files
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

    /// Checks one written file: contents read back through the kernel, its form, `UF_COMPRESSED`, and a fork's layout.
    static func expectZlibFile(_ url: URL, _ bytes: [UInt8], type: UInt32?, _ name: String) throws {
        let item = try readItem(at: url, including: [.contents, .flags])
        #expect(item.contents == bytes, "\(name): contents")
        #expect(decmpfsType(url) == type, "\(name): type")
        #expect(item.isCompressed == (type != nil), "\(name): UF_COMPRESSED")
        let stored = decmpfsStoredBytes(url)
        if type == 4 {
            expectResourceManagerFork(stored, size: bytes.count, name)
        } else if type == 3 {
            #expect(stored.count <= 3_584, "\(name): the attribute's size")
        }
    }

    /// Writes the cases with `FileWriter` (whole files: inline, one batch, several batches, or plain from memory) at
    /// `level`; returns each one's stored bytes.
    static func writeWhole(_ files: [ZlibCase], into directory: TemporaryDirectory, _ name: String, level: Int? = nil) throws -> [String: [UInt8]] {
        let destination = try Destination(directory.filePath(name))
        defer { destination.close() }
        var writer = FileWriter(destination)
        var stored: [String: [UInt8]] = [:]
        for (path, bytes, type) in files {
            let form = try withPath(path) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(.zlib, level: level))) }
            let url = directory.path("\(name)/\(path)")
            #expect(form == (type == 4 ? .resourceFork : type == 3 ? .inline : .plain), "\(path)")
            try expectZlibFile(url, bytes, type: type, path)
            stored[path] = decmpfsStoredBytes(url)
        }
        return stored
    }

    @Test func zlibForksWrittenWhole() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        _ = try Self.writeWhole(Self.zlibCases, into: directory, "whole")
    }

    /// The scheduler's paths store each file as `FileWriter` does: prepared batches of small files (the default
    /// staging), one batch written whole and several batches (64 KiB staging, one write), and streamed (64 KiB
    /// staging, seven writes; a fork that doesn't pay is read back and rewritten plain).
    @Test(arguments: [(1 << 20, 1), (64 << 10, 1), (64 << 10, 7)])
    func zlibForksOnTheSchedulersPaths(_ staging: Int, _ writes: Int) async throws {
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
        #expect(report.forkFiles == files.count(where: { $0.type == 4 }))
        #expect(report.inlineFiles == files.count(where: { $0.type == 3 }))
        for (path, bytes, type) in files {
            let url = directory.path("out/\(path)")
            try Self.expectZlibFile(url, bytes, type: type, path)
            #expect(decmpfsStoredBytes(url) == reference[path], "\(path): stored as written whole")
        }
    }

    /// A file in pieces (compressed in parallel and in place, across bridges, written in turn) stores the fork
    /// `FileWriter` does; an incompressible one is read back from its fork and rewritten plain.
    @Test(arguments: [(12_000, 3_000_017, true), (100_000, 3_000_017, true), (1 << 20, 3_000_017, true), (10_000, 131_073, true), (12_000, 1_500_000, false)])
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
        #expect(report.files == 1 && report.forkFiles == (compressible ? 1 : 0))
        let url = directory.path("out/big")
        try Self.expectZlibFile(url, bytes, type: compressible ? 4 : nil, "big")
        let reference = try Self.writeWhole([("big", bytes, compressible ? 4 : nil)], into: directory, "whole")
        #expect(decmpfsStoredBytes(url) == reference["big"])
    }

    /// Whether a fork pays counts all of it, the 272-byte table and the 50-byte map with the chunk: a one-chunk file
    /// whose fork comes to 93% of its bytes only with the map stays plain, and one whose chunk is a little smaller is
    /// a fork.
    @Test func zlibForksPayCountingTheMap() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let size = 65_536
        // A chunk of `random` random bytes, then random 7-bit ones, the last `zeros` of it zeros. The encoder's block
        // choices make the size step with `random` (by about 64 bytes here); `zeros` then shrinks it about 7/8 of a
        // byte at a time.
        let randomBytes = testBytes(size, seed: 51, compressible: false), sevenBit = testBytes(size, seed: 52, compressible: false).map { $0 & 0x7F }
        func chunk(_ random: Int, zeros: Int = 0) -> [UInt8] {
            Array(randomBytes[..<random] + sevenBit[random..<(size - zeros)]) + [UInt8](repeating: 0, count: zeros)
        }
        // The chunk's compressed size, read from the fork of a file it starts (the rest zeros, so that fork pays).
        var probes = 0
        func compressedSize(_ random: Int, zeros: Int = 0) throws -> Int {
            probes += 1
            let bytes = chunk(random, zeros: zeros) + [UInt8](repeating: 0, count: size)
            let name = "probe-\(probes)"
            #expect(try withPath(name) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(.zlib))) } == .resourceFork)
            let fork = Array(decmpfsStoredBytes(directory.path("out/\(name)")).dropFirst(16))
            return Int(fork[0x10C]) | Int(fork[0x10D]) << 8 | Int(fork[0x10E]) << 16 | Int(fork[0x10F]) << 24
        }
        // The fork (272 + chunk + 50 bytes) pays under 93% of 65,536 (60,948.48): a chunk of 60,626 bytes or less.
        let largestPaying = (size * 93 - 1) / 100 - 272 - 50
        // The fewest random bytes whose chunk is past that, by bisection (the size grows with them, if not strictly).
        var low = 1, high = size - 1
        while low < high {
            let middle = (low + high) / 2
            if try compressedSize(middle) > largestPaying { high = middle } else { low = middle + 1 }
        }
        // Then zeros, a byte at a time: the first chunk within the map's 50 bytes of paying (the map decides it), and
        // the first that pays.
        var decided: Int?, paying: Int?
        for zeros in 0..<400 {
            let compressed = try compressedSize(low, zeros: zeros)
            if decided == nil, compressed > largestPaying, compressed <= largestPaying + 50 { decided = zeros }
            if compressed <= largestPaying {
                paying = zeros
                break
            }
        }
        let over = try #require(decided, "no chunk the map decides at \(low) random bytes"), under = try #require(paying)
        for (name, zeros, type) in [("over", over, nil), ("under", under, UInt32(4))] as [(String, Int, UInt32?)] {
            let bytes = chunk(low, zeros: zeros)
            try withPath(name) { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.compressing(.zlib))) }
            try Self.expectZlibFile(directory.path("out/\(name)"), bytes, type: type, name)
        }
    }

    /// The level changes the bytes: 1 stores more than 6 (the default), 6 more than 9; every level reads back.
    @Test func zlibLevelsChangeTheFork() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files: [ZlibCase] = [("big", Self.zlibData(1_500_000, seed: 41), 4)]
        var stored: [[UInt8]] = []
        for level in [1, 6, 9] {
            try stored.append(Self.writeWhole(files, into: directory, "level-\(level)", level: level)["big"] ?? [])
        }
        #expect(stored[0].count > stored[1].count && stored[1].count > stored[2].count, "\(stored.map(\.count))")
        #expect(try Self.writeWhole(files, into: directory, "default")["big"] == stored[1])
    }

    /// `compressing` is `aa extract`'s rules for any codec (the presets for LZBITMAP and LZFSE); zlib's inline preset,
    /// and an archive's type 3, stay inline only, and type 4 has no preset.
    @Test func compressingMatchesThePresets() {
        #expect(StoragePolicy.compressing(.lzbitmap) == .appleArchive)
        #expect(StoragePolicy.compressing(.lzfse) == .appleArchiveLZFSE)
        #expect(StoragePolicy.compressing(.lzfse, level: 9) == .appleArchiveLZFSE)
        #expect(StoragePolicy.compressing(.zlib) != .zlibInline)
        #expect(StoragePolicy.compressing(.zlib, level: 6) == .compressing(.zlib))
        #expect(StoragePolicy.compressing(.zlib, level: 1).level == 1)
        #expect(StoragePolicy.forArchivedType(3) == .zlibInline)
        #expect(StoragePolicy.forArchivedType(4) == nil)
        #expect(DiskCodec(decmpfsType: 4) == .zlib)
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
                files.append(("mixed-\(size)", DecmpfsTests.zlibData(size, seed: UInt64(size)), 4))
            }
        }
        let reference = try DecmpfsTests.writeWhole(files, into: directory, "whole", level: 9)
        var options = ExtractionSettings()
        options.stagingCapacity = 64 << 10
        let destination = try Destination(directory.filePath("out"))
        let entries = files.map { (path: $0.path, bytes: $0.bytes) }
        let (report, _) = try await extract(entries, into: destination, options: options, storage: .compressed(.compressing(.zlib, level: 9)), writesPerFile: 3)
        destination.close()
        #expect(report.forkFiles == files.count)
        for (path, bytes, type) in files {
            let url = directory.path("out/\(path)")
            try DecmpfsTests.expectZlibFile(url, bytes, type: type, path)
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
        #expect(report.plainFiles == 1 && report.fileBytes == size)
    }
}
