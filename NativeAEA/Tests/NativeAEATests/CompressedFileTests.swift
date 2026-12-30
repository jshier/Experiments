import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Single compressed files: each streaming format decoded into one file by Disk's writers, whole or in pieces, empty,
/// concatenated, damaged, cut short, or not one at all.
@Suite(.diskLifetimes) struct CompressedFileTests {
    /// How a fixture is compressed.
    enum Kind: String, CaseIterable, CustomTestStringConvertible {
        case gzip, gzipMembers, bzip2, xz, zstd, lzma, compress, lz4Frame, appleLZ4, lzfse, brotli, lzip, lzmaTLZ

        var testDescription: String { rawValue }
        var fileExtension: String {
            switch self {
            case .gzip, .gzipMembers: "gz"
            case .bzip2: "bz2"
            case .xz: "xz"
            case .zstd: "zst"
            case .lzma: "lzma"
            case .compress: "Z"
            case .lz4Frame, .appleLZ4: "lz4"
            case .lzfse: "lzfse"
            case .brotli: "br"
            case .lzip: "lz"
            case .lzmaTLZ: "tlz"
            }
        }
    }

    /// Homebrew's `xz`, the only maker of `.lzma` (LZMA_Alone) files here.
    static let brewXZ = "/opt/homebrew/bin/xz"
    /// Homebrew's `lz4`, the maker of standard LZ4 frames.
    static let brewLZ4 = "/opt/homebrew/bin/lz4"

    /// `bytes` compressed as `kind`, written as `name.EXT` in `directory`.
    static func compressed(_ bytes: [UInt8], _ kind: Kind, name: String, in directory: URL) throws -> FilePath {
        let plain = directory.appending(path: name)
        let packed = directory.appending(path: "\(name).\(kind.fileExtension)")
        switch kind {
        case .gzip:
            var compressor = try Compressor(for: .deflate(.gzip))
            try Data(compressor.compressAll(bytes.span.bytes)).write(to: packed)
        case .zstd:
            // With a checksum, as the `zstd` tool writes them (damage to literals decodes otherwise).
            var encoder = ZstdEncoder(level: 3, checksum: true)
            var output = [UInt8](repeating: 0, count: ZstdEncoder.maximumCompressedSize(forByteCount: bytes.count))
            var produced = 0
            try output.withOutputRawSpan { span throws(BytesError) in
                try encoder.compressAll(bytes.span.bytes, into: &span)
                produced = span.byteCount
            }
            try Data(output[..<produced]).write(to: packed)
        case .brotli:
            var compressor = try Compressor(for: .brotli())
            try Data(compressor.compressAll(bytes.span.bytes)).write(to: packed)
        case .gzipMembers:
            // Two members, as `cat a.gz b.gz` makes: one file of both halves.
            var compressor = try Compressor(for: .deflate(.gzip))
            let half = bytes.count / 2
            var both = try compressor.compressAll(Array(bytes[..<half]).span.bytes)
            try both += compressor.compressAll(Array(bytes[half...]).span.bytes)
            try Data(both).write(to: packed)
        case .bzip2:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/bzip2", ["-k", "-f", plain.path])
        case .xz:
            // Compression's LZMA is the xz format.
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/compression_tool", ["-encode", "-a", "lzma", "-i", plain.path, "-o", packed.path])
        case .lzma:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run(brewXZ, ["--format=lzma", "-k", "-f", plain.path])
        case .lzmaTLZ:
            // lzma-utils' `.tlz`: LZMA_Alone, no magic.
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run(brewXZ, ["--format=lzma", "-k", "-f", plain.path])
            try FileManager.default.moveItem(at: directory.appending(path: "\(name).lzma"), to: packed)
        case .lzip:
            // Two members (bsdtar's, one per half), as `cat a.lz b.lz` makes.
            let half = bytes.count / 2
            var both: [UInt8] = []
            for part in [Array(bytes[..<half]), Array(bytes[half...])] {
                try Data(part).write(to: plain)
                _ = try ExternalTool.run("/usr/bin/bsdtar", ["--format", "raw", "--lzip", "-cf", packed.path, name], in: directory)
                try both += Data(contentsOf: packed)
            }
            try Data(both).write(to: packed)
        case .compress:
            // `compress` writes nothing for empty input (and refuses to shrink nothing: `-f`).
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/compress", ["-f", plain.path])
        case .lz4Frame:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run(brewLZ4, ["-q", "-f", plain.path, packed.path])
        case .appleLZ4, .lzfse:
            try Data(bytes).write(to: plain)
            _ = try ExternalTool.run("/usr/bin/compression_tool", ["-encode", "-a", kind == .lzfse ? "lzfse" : "lz4", "-i", plain.path, "-o", packed.path])
        }
        try? FileManager.default.removeItem(at: plain)
        return FilePath(packed.path(percentEncoded: false))
    }

    static let kinds = Kind.allCases.filter {
        ($0 != .lzma && $0 != .lzmaTLZ || FileManager.default.isExecutableFile(atPath: brewXZ)) && ($0 != .lz4Frame || FileManager.default.isExecutableFile(atPath: brewLZ4))
    }

    /// Every format at sizes around the piece size (1 MiB): empty, small (one block, one job), exactly one piece,
    /// several with a short last one.
    @Test(.systemTools("compression_tool"), arguments: kinds, [0, 1_000, 1 << 20, 3 * (1 << 20) + 17])
    func decodesIntoOneFile(_ kind: Kind, _ size: Int) async throws {
        // `compress` writes nothing for empty input: there's no `.Z` of nothing.
        guard kind != .compress || size > 0 else { return }
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        let bytes = SampleBytes.text(size, seed: UInt64(size) &+ 7)
        let path = try Self.compressed(bytes, kind, name: "sample", in: directory.url)
        let file = try CompressedFile(path: path)
        defer { file.close() }
        #expect(try await file.verify() == size)
        // Prefixes: none, a byte, what sniffing asks for, past a read buffer's worth (several reads of input), and past
        // the end (the whole stream).
        for count in [0, 1, 512, 300_000, size + 5] {
            #expect(try file.decodedPrefix(count) == Array(bytes.prefix(count)), "\(count)")
        }
        let out = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { out.close() }
        var options = AEAExtractionOptions()
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let statistics = try await file.extract(into: out, name: "sample.txt", options: options)
        #expect(statistics.files == 1 && statistics.fileBytes == size)
        #expect(statistics.unreleasedBuffers == 0)
        // One item, by the name it was given (what an expansion publishes unwrapped).
        #expect(statistics.topLevelNames.isSingle && statistics.topLevelNames.first == Array("sample.txt".utf8))
        #expect(statistics.duplicatesDropped == 0 && statistics.failures.isEmpty)
        #expect(progress.entries == 1 && progress.bytes == size && progress.fractionCompleted == 1)
        #expect(try readItem(at: directory.path("out/sample.txt")).contents == bytes)
    }

    /// A stream whose middle is damaged, or that's cut short, fails, and leaves no file (Disk removes a file it didn't
    /// finish). Not `.Z`: LZW has no checksum and no end (its stream ends wherever its input does, as `uncompress`
    /// reads it). Apple's frames have no checksum: only cut ones are caught (their end marker is missing). Nor has Brotli.
    @Test(.systemTools("compression_tool"), arguments: kinds.filter { $0 != .gzipMembers && $0 != .compress })
    func damagedAndCutStreamsFail(_ kind: Kind) async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        // Pieces before the failure, so a partial file exists to be removed.
        let bytes = SampleBytes.mixed(3 << 20, seed: 3)
        let path = try Self.compressed(bytes, kind, name: "sample", in: directory.url)
        let packed = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        let hasChecksum = kind != .appleLZ4 && kind != .lzfse && kind != .brotli
        let cases = [("damaged", Self.flipped(packed, at: packed.count * 3 / 4)), ("cut", Array(packed[..<(packed.count * 3 / 4)]))]
        for (label, broken) in cases where hasChecksum || label == "cut" {
            try Data(broken).write(to: URL(filePath: path.string))
            let file = try CompressedFile(path: path)
            defer { file.close() }
            await #expect(throws: AEAError.self, "\(label)") { _ = try await file.verify() }
            // A cut stream's start decodes, or (when the cut is inside the block holding it, as in a one-block LZ4
            // frame) fails: never a shorter prefix.
            if label == "cut" {
                do throws(AEAError) {
                    #expect(try file.decodedPrefix(512) == Array(bytes.prefix(512)), "\(label)")
                } catch {
                    #expect(kind == .lz4Frame, "\(error)")
                }
            }
            let out = try Destination(FilePath(directory.path("out-\(label)").path(percentEncoded: false)))
            defer { out.close() }
            await #expect(throws: AEAError.self, "\(label)") { _ = try await file.extract(into: out, name: "sample.txt") }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("out-\(label)").path).isEmpty, "\(label)")
        }
    }

    /// Bytes after the stream: damage after Brotli and LZMA_Alone, as `brotli -d` ("corrupt input") and `xz
    /// --format=lzma -d` ("Compressed data is corrupt") say; ignored after bzip2 and lzip (bytes that don't start another
    /// stream or member), as `bzip2 -d` and `xz --format=lzip -d` ignore them. Short (staged with the stream) and long
    /// (past the first read).
    @Test(arguments: kinds.filter { [.brotli, .lzma, .bzip2, .lzip].contains($0) }, [8, 300_000])
    func trailingBytes(_ kind: Kind, _ count: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        let bytes = SampleBytes.text(1_000, seed: 5)
        let path = try Self.compressed(bytes, kind, name: "sample", in: directory.url)
        let packed = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        try Data(packed + [UInt8](repeating: 0x6A, count: count)).write(to: URL(filePath: path.string))
        let file = try CompressedFile(path: path)
        defer { file.close() }
        if kind == .bzip2 || kind == .lzip {
            #expect(try await file.verify() == bytes.count)
        } else {
            await #expect(throws: AEAError.self) { _ = try await file.verify() }
        }
    }

    /// Two whole Brotli streams in one `.br`: Brotli doesn't concatenate, and `brotli -d` fails on the second as on any
    /// trailing bytes (the plan's review, 2026-12-12).
    @Test func brotliDoesNotConcatenate() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        let bytes = SampleBytes.text(1_000, seed: 6)
        let path = try Self.compressed(bytes, .brotli, name: "twice", in: directory.url)
        let packed = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        try Data(packed + packed).write(to: URL(filePath: path.string))
        let file = try CompressedFile(path: path)
        defer { file.close() }
        await #expect(throws: AEAError.self) { _ = try await file.verify() }
    }

    private static func flipped(_ bytes: [UInt8], at index: Int) -> [UInt8] {
        var copy = bytes
        for offset in index..<min(index + 8, copy.count) {
            copy[offset] ^= 0x5A
        }
        return copy
    }

    /// A file cut short after it was opened: an error, also where several tasks decode it from a mapping, whose pages past the file's end would fault.
    @Test func cutAfterOpening() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        // (Hardly compressed: large enough for several tasks.)
        var generator = SplitMix64(seed: 44)
        let bytes = (0..<1_500_000).map { _ in UInt8(truncatingIfNeeded: generator.next()) & 0x3F }
        let path = try Self.compressed(bytes, .gzip, name: "cut", in: directory.url)
        var options = AEAReadOptions()
        options.decodeThreads = 8
        let file = try CompressedFile(path: path)
        defer { file.close() }
        #expect(try await file.verify(options: options) == bytes.count)
        #expect(truncate(path.string, 300_000) == 0)
        await #expect(throws: AEAError.self) { _ = try await file.verify(options: options) }
    }

    /// What isn't a streaming compressed file is refused when opened: other contents, a `.lzma` with an invalid
    /// properties byte or cut short.
    @Test func otherFilesAreRefused() throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFileTests")
        defer { directory.remove() }
        func refused(_ name: String, _ bytes: [UInt8]) throws -> AEAError? {
            let file = directory.path(name)
            try Data(bytes).write(to: file)
            return #expect(throws: AEAError.self, "\(name)") { _ = try CompressedFile(path: FilePath(file.path(percentEncoded: false))) }
        }
        _ = try refused("notes.txt.gz", Array("just text, not gzip".utf8))
        // An LZMA properties byte past 224 (lc, lp, pb out of range).
        _ = try refused("bad.lzma", [0xFF] + [UInt8](repeating: 0, count: 12))
        _ = try refused("short.lzma", [0x5D, 0, 0])
    }
}
