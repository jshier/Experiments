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

/// Compressed files whose units decode apart (`.xz` blocks, lzip members), written in no order as they're decoded: the same file, the same failures, and nothing left behind,
/// as where they're decoded in order.
@Suite(.diskLifetimes, .enabled(if: FileManager.default.isExecutableFile(atPath: CompressedFileTests.brewXZ), "Homebrew's xz makes the files")) struct CompressedFilePiecesTests {
    static let bytes = SampleBytes.mixed((3 << 20) + 17, seed: 21)

    /// ``bytes`` as an `.xz` file of blocks of `blockSize` bytes, checked by `check`.
    static func xz(blockSize: Int = 400_000, check: String = "crc64", in directory: TemporaryDirectory) throws -> [UInt8] {
        let plain = directory.path("plain")
        try Data(bytes).write(to: plain)
        _ = try ExternalTool.run(CompressedFileTests.brewXZ, ["-1", "-k", "-f", "-T2", "--check=\(check)", "--block-size=\(blockSize)", plain.path])
        return try [UInt8](Data(contentsOf: directory.path("plain.xz")))
    }

    /// What extracting `packed` gave: the file's bytes, and the statistics; or why it failed, once nothing was left.
    static func extracted(
        _ packed: [UInt8], _ ext: String, pieces: Bool, decoders: Int = 8, in directory: TemporaryDirectory, _ name: String
    ) async throws -> Result<[UInt8], AEAError> {
        let path = directory.path("\(name).\(ext)"), folder = directory.path("\(name)-\(pieces)")
        try Data(packed).write(to: path)
        let file = try CompressedFile(path: FilePath(path.path(percentEncoded: false)))
        defer { file.close() }
        let out = try Destination(FilePath(folder.path(percentEncoded: false)))
        defer { out.close() }
        var options = AEAExtractionOptions()
        options.prefersPieces = pieces
        // One decoder decodes in order.
        options.read.decodeThreads = pieces ? decoders : 1
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let statistics: AEAStatistics
        do throws(AEAError) {
            statistics = try await file.extract(into: out, name: "file", options: options)
        } catch {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "\(name)")
            return .failure(error)
        }
        let contents = try #require(readItem(at: folder.appending(path: "file")).contents)
        #expect(statistics.files == 1 && statistics.fileBytes == contents.count && statistics.failures.isEmpty && statistics.unreleasedBuffers == 0, "\(name)")
        #expect(statistics.topLevelNames.isSingle && statistics.topLevelNames.first == Array("file".utf8))
        #expect(progress.entries == 1 && progress.expectedBytes == progress.bytes && progress.fractionCompleted == 1, "\(name)")
        return .success(contents)
    }

    /// Whether `packed` is one that's written in pieces, with `options` changed.
    static func isInPieces(_ packed: [UInt8], _ ext: String, in directory: TemporaryDirectory, _ change: (inout AEAExtractionOptions) -> Void) throws -> Bool {
        let path = directory.path("asked.\(ext)")
        try Data(packed).write(to: path)
        let file = try CompressedFile(path: FilePath(path.path(percentEncoded: false)))
        defer { file.close() }
        let out = try Destination(FilePath(directory.path("asked").path(percentEncoded: false)))
        defer { out.close() }
        var options = AEAExtractionOptions()
        options.read.decodeThreads = 8
        change(&options)
        return file.isWrittenInPieces(into: out, name: "file", options: options)
    }

    /// Every count of decoders, every check, blocks of odd and even sizes.
    @Test(arguments: ["none", "crc32", "crc64", "sha256"], [2, 3, 16]) func sameFile(check: String, decoders: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        for blockSize in [400_000, 1 << 20] {
            let packed = try Self.xz(blockSize: blockSize, check: check, in: directory)
            #expect(try await Self.extracted(packed, "xz", pieces: true, decoders: decoders, in: directory, "\(blockSize)") == .success(Self.bytes))
        }
    }

    /// Where it's chosen: whole pieces, or units too large to be held by every decoder; several of them, several decoders, a file that isn't gathered first.
    @Test func chooses() throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        // Nothing to decode: 48 MiB that take a moment to pack.
        let plain = directory.path("plain")
        try Data(count: 48 << 20).write(to: plain)
        func packed(_ blockSize: Int) throws -> [UInt8] {
            _ = try ExternalTool.run(CompressedFileTests.brewXZ, ["-0", "-k", "-f", "-T2", "--block-size=\(blockSize)", plain.path])
            return try [UInt8](Data(contentsOf: directory.path("plain.xz")))
        }
        let whole = try packed(16 << 20), odd = try packed((16 << 20) + 65_536), one = try packed(64 << 20)
        #expect(try Self.isInPieces(whole, "xz", in: directory) { _ in })
        #expect(try !Self.isInPieces(odd, "xz", in: directory) { _ in })
        #expect(try !Self.isInPieces(one, "xz", in: directory) { $0.prefersPieces = true })
        // Two blocks of 32 MiB don't fit in 50, and do in 80: in order then.
        let large = try packed((32 << 20) + 65_536)
        #expect(try Self.isInPieces(large, "xz", in: directory) { $0.read.bufferBudget = 50 << 20 })
        #expect(try !Self.isInPieces(large, "xz", in: directory) { $0.read.bufferBudget = 80 << 20 })
        #expect(try Self.isInPieces(odd, "xz", in: directory) { $0.prefersPieces = true })
        #expect(try !Self.isInPieces(whole, "xz", in: directory) { $0.read.decodeThreads = 1 })
        #expect(try !Self.isInPieces(whole, "xz", in: directory) { $0.read.bufferBudget = 1 << 20 })
        #expect(try !Self.isInPieces(whole, "xz", in: directory) { $0.disk.stagingCapacity = 48 << 20 })
    }

    /// Each block damaged, two at once, each one's check, an index that's wrong about them, and the file cut short anywhere: the same error as in order, and no file.
    @Test func damaged() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        let packed = try Self.xz(in: directory)
        // Each block's start and size in the file, as `xz` lists them.
        let list = try ExternalTool.run(CompressedFileTests.brewXZ, ["--robot", "--list", "-vv", directory.path("plain.xz").path])
        var blocks: [(offset: Int, storedSize: Int)] = []
        for line in list.split(separator: "\n") where line.hasPrefix("block\t") {
            let columns = line.split(separator: "\t")
            try blocks.append((#require(Int(columns[4])), #require(Int(columns[6]))))
        }
        #expect(blocks.count == 8)
        var cases: [(name: String, packed: [UInt8])] = []
        func damaged(_ name: String, _ offsets: Int...) {
            var copy = packed
            for offset in offsets { copy[offset] ^= 0x5A }
            cases.append((name, copy))
        }
        for (index, block) in blocks.enumerated() {
            damaged("block \(index)", block.offset + block.storedSize / 2)
            damaged("check \(index)", block.offset + block.storedSize - 1)
            damaged("header \(index)", block.offset + 2)
            if index < 7 { damaged("blocks \(index) and 7", blocks[7].offset + 5_000, block.offset + block.storedSize / 2) }
        }
        damaged("index", packed.count - 12 - 10)
        damaged("footer", packed.count - 3)
        for part in 1..<10 { cases.append(("cut \(part)", Array(packed[..<(packed.count * part / 10)]))) }
        for (name, packed) in cases {
            let pieces = try await Self.extracted(packed, "xz", pieces: true, in: directory, name)
            let inOrder = try await Self.extracted(packed, "xz", pieces: false, in: directory, name)
            guard case let .failure(error) = pieces, case let .failure(expected) = inOrder else {
                Issue.record("\(name): \(pieces), \(inOrder)")
                continue
            }
            // (In order, one task stops at the piece it was filling; several say where the block starts, as they always have.)
            switch (error, expected) {
            case let (.streamDecompressionFailed(_, error), .streamDecompressionFailed(_, expected)): #expect(error == expected, "\(name)")
            default: #expect("\(error)" == "\(expected)", "\(name)")
            }
        }
    }

    /// lzip's members; and what trails the last made to look like a member's end, which decoding in order then ignores, and damage, which it reports.
    @Test func lzipMembers() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        // (Each of two halves: the sizes of the second from its trailer.)
        let path = try CompressedFileTests.compressed(Self.bytes, .lzip, name: "members", in: directory.url)
        let packed = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        func number(_ bytes: ArraySlice<UInt8>) -> Int { bytes.reversed().reduce(0) { $0 << 8 | Int($1) } }
        func little(_ value: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        #expect(try Self.isInPieces(packed, "lz", in: directory) { $0.prefersPieces = true })
        #expect(try await Self.extracted(packed, "lz", pieces: true, in: directory, "whole") == .success(Self.bytes))
        let forged = packed + [1, 2, 3, 4] + Array(packed[(packed.count - 16)..<(packed.count - 8)]) + little(number(packed[(packed.count - 8)...]) + 20)
        #expect(try Self.isInPieces(forged, "lz", in: directory) { $0.prefersPieces = true })
        #expect(try await Self.extracted(forged, "lz", pieces: true, in: directory, "trailing") == .success(Self.bytes))
        for (name, offset) in [("first", packed.count / 4), ("second", packed.count * 3 / 4), ("checksum", packed.count - 20)] {
            var damaged = packed
            damaged[offset] ^= 0x5A
            let pieces = try await Self.extracted(damaged, "lz", pieces: true, in: directory, name)
            let inOrder = try await Self.extracted(damaged, "lz", pieces: false, in: directory, name)
            guard case .failure = pieces, case .failure = inOrder else {
                Issue.record("\(name)")
                continue
            }
            #expect("\(pieces)" == "\(inOrder)", "\(name)")
        }
    }

    /// What's there already stays where the policy says so, is replaced where it says that, and isn't touched by a file that fails.
    @Test func existingFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        let packed = try Self.xz(in: directory)
        var damaged = packed
        damaged[packed.count / 2] ^= 0x5A
        for (name, packed, policy, expected) in [
            ("skip", packed, ExistingItemPolicy.skip, Array("old".utf8)), ("replace", packed, .replace, Self.bytes), ("fail", packed, .fail, Array("old".utf8)),
            ("damaged", damaged, .replace, Array("old".utf8)),
        ] {
            let path = directory.path("\(name).xz"), folder = directory.path(name)
            try Data(packed).write(to: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("old".utf8).write(to: folder.appending(path: "file"))
            let file = try CompressedFile(path: FilePath(path.path(percentEncoded: false)))
            defer { file.close() }
            let out = try Destination(FilePath(folder.path(percentEncoded: false)))
            defer { out.close() }
            var options = AEAExtractionOptions()
            options.prefersPieces = true
            options.read.decodeThreads = 4
            options.existingItems = policy
            // In order where something is there: whether it's lost to a damaged file then depends on where the damage is, not on which block is done first.
            #expect(!file.isWrittenInPieces(into: out, name: "file", options: options) && file.isWrittenInPieces(into: out, name: "other", options: options))
            do throws(AEAError) {
                try await file.extract(into: out, name: "file", options: options)
                #expect(name == "skip" || name == "replace", "\(name)")
            } catch {
                #expect(name == "fail" || name == "damaged", "\(name): \(error)")
            }
            #expect(try readItem(at: folder.appending(path: "file")).contents == expected, "\(name)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["file"], "\(name)")
        }
    }

    /// A folder that can't be written: the file is a failure on the list, where the first one doesn't end the extraction, and the progress ends at its total, as in order.
    @Test(.enabled(if: getuid() != 0, "root writes anywhere")) func unwritableFolder() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        let path = directory.path("file.xz"), folder = directory.path("out")
        try Data(Self.xz(in: directory)).write(to: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o555])
        for pieces in [true, false] {
            let file = try CompressedFile(path: FilePath(path.path(percentEncoded: false)))
            defer { file.close() }
            let out = try Destination(FilePath(folder.path(percentEncoded: false)))
            defer { out.close() }
            let progress = ExtractionProgress()
            var options = AEAExtractionOptions()
            options.prefersPieces = pieces
            options.read.decodeThreads = pieces ? 4 : 1
            options.disk.stopsOnFirstFailure = false
            options.disk.progress = progress
            #expect(file.isWrittenInPieces(into: out, name: "file", options: options) == pieces)
            let statistics = try await file.extract(into: out, name: "file", options: options)
            #expect(statistics.failures.count == 1 && statistics.unreleasedBuffers == 0)
            #expect(progress.bytes == progress.expectedBytes, "\(pieces): \(progress.bytes) of \(progress.expectedBytes)")
        }
    }

    /// Cancelled before it begins: the cancellation's error, and nothing there. (At every piece: BytesCompression's `UnorderedStreamSourceTests`.)
    @Test func cancelled() async throws {
        let directory = try TemporaryDirectory(prefix: "CompressedFilePiecesTests")
        defer { directory.remove() }
        let path = directory.path("file.xz"), folder = directory.path("out")
        try Data(Self.xz(in: directory)).write(to: path)
        let file = try CompressedFile(path: FilePath(path.path(percentEncoded: false)))
        defer { file.close() }
        let out = try Destination(FilePath(folder.path(percentEncoded: false)))
        defer { out.close() }
        let error: AEAError? = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var options = AEAExtractionOptions()
            options.prefersPieces = true
            options.read.decodeThreads = 4
            do throws(AEAError) {
                try await file.extract(into: out, name: "file", options: options)
                return nil
            } catch {
                return error
            }
        }.value
        guard case .cancelled = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
