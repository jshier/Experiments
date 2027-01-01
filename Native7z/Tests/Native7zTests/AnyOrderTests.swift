import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Testing

/// Large files of a folder in runs, whose writer takes the chunks as they're decoded and not in the file's order (`SevenZipExtractionOptions.leastUnorderedFile`):
/// here small ones, over many small blocks.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(5)))
struct AnyOrderTests {
    /// Blocks of 1 byte to 24 KB, and every 40th of 60 KB, more than a decoder may hold however many buffers there are (16 of 2 KB); three files over them, which begin and end inside chunks, a small one between, and an empty one.
    private static let blocks: [[UInt8]] = {
        var random = SplitMix64(seed: 11)
        return (0..<600).map { block in
            let count = block % 40 == 20 ? 60_000 : 1 + Int(random.next() % 24_000)
            return (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        }
    }()

    private static let data = blocks.flatMap(\.self)
    private static let files: [Range<Int>] = {
        let ends = [data.count / 3 + 17, data.count / 3 + 18, data.count / 3 + 18, data.count - 100_001, data.count]
        return ends.indices.map { ($0 == 0 ? 0 : ends[$0 - 1])..<ends[$0] }
    }()

    private static func options(decoders: Int, chunks: Int) -> SevenZipExtractionOptions {
        var options = SevenZipExtractionOptions()
        options.leastUnorderedFile = 1
        options.disk.stagingCapacity = 4096
        options.chunkSize = 2048
        options.minimumSegment = 0
        options.maxDecoders = decoders
        options.decodingMemory = chunks * options.chunkSize!
        return options
    }

    private static func archive(_ name: String, packed: [UInt8], in directory: TemporaryDirectory, wrong: Int? = nil) throws -> SevenZipArchive {
        let checksums = files.indices.map { CRC32.checksum(Array(data[files[$0]]).span.bytes) ^ ($0 == wrong ? 1 : 0) }
        let folder = Crafted.Folder(
            method: [0x21], properties: [16], packed: packed, size: UInt64(data.count), substreams: files.map { UInt64($0.count) }, crcs: checksums
        )
        return try Crafted.open(Crafted.archive([folder], files.indices.map { .file("\($0)") }), named: "\(name).7z", in: directory)
    }

    /// Everything arrives, where it belongs, with the least memory and with much, one decoder and many. Again and again: a chunk that's decoded in the moment its writer
    /// begins to wait must not be lost.
    @Test(arguments: [(1, 2), (3, 2), (8, 16), (8, 400)])
    func everyChunkArrives(decoders: Int, chunks: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Self.archive("whole", packed: Crafted.lzma2(Self.blocks), in: directory)
        #expect(archive.independentRunCounts()[0] > 100)
        for round in 0..<(isOptimizedBuild ? 40 : 6) {
            let (summary, root) = try await Fixtures.extract(archive, into: directory, name: "\(round)", options: Self.options(decoders: decoders, chunks: chunks))
            #expect(summary.failures.isEmpty, "\(summary.failures)")
            for (number, range) in Self.files.enumerated() {
                #expect(try Data(contentsOf: root.appending(path: "\(number)")) == Data(Self.data[range]), "file \(number), round \(round)")
            }
            try FileManager.default.removeItem(at: root)
        }
    }

    /// A wrong checksum, and a block that can't be decoded: the file with it fails and isn't left behind, the others are whole, and nothing waits for what won't come.
    @Test(arguments: [1, 6], [2, 64])
    func damage(decoders: Int, chunks: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var options = Self.options(decoders: decoders, chunks: chunks)
        options.disk.stopsOnFirstFailure = false
        let wrong = try Self.archive("wrong", packed: Crafted.lzma2(Self.blocks), in: directory, wrong: 3)
        let (summary, root) = try await Fixtures.extract(wrong, into: directory, name: "wrong", options: options)
        #expect(summary.failures.map(\.entry.path) == ["3"], "\(summary.failures)")
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "3").path))
        #expect(try Data(contentsOf: root.appending(path: "4")) == Data(Self.data[Self.files[4]]))

        // An LZMA chunk of 200 bytes that resets everything, whose range coder doesn't start with 0, for the first block of that size or more past the second file's start.
        let block = Self.blocks.indices.first { index in
            Self.blocks[..<index].reduce(0) { $0 + $1.count } > Self.files[3].lowerBound + 200_000 && Self.blocks[index].count > 200
        }!
        let undecodable: [UInt8] = [0xE0, 0x00, 0xC7, 0x00, 0x09, 0x5D, 0xFF] + [UInt8](repeating: 0, count: 9)
        let packed = Array(Crafted.lzma2(Array(Self.blocks[..<block])).dropLast()) + undecodable
            + Crafted.lzma2([Array(Self.blocks[block].dropFirst(200))] + Array(Self.blocks[(block + 1)...]))
        let (broken, brokenRoot) = try await Fixtures.extract(Self.archive("broken", packed: packed, in: directory), into: directory, name: "broken", options: options)
        #expect(broken.failures.map(\.entry.path) == ["3"], "\(broken.failures)")
        #expect(!broken.failures.contains { if case .crcMismatch = $0.error { true } else { false } })
        #expect(!FileManager.default.fileExists(atPath: brokenRoot.appending(path: "3").path))
        for number in [0, 1, 4] {
            #expect(try Data(contentsOf: brokenRoot.appending(path: "\(number)")) == Data(Self.data[Self.files[number]]), "file \(number)")
        }
    }

    /// A file that's there and kept, its chunks dropped.
    @Test func kept() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Self.archive("kept", packed: Crafted.lzma2(Self.blocks), in: directory)
        var options = Self.options(decoders: 4, chunks: 8)
        options.existingItems = .skip
        let root = directory.path("there")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: root.appending(path: "3"))
        let (summary, _) = try await Fixtures.extract(archive, into: directory, name: "there", options: options)
        #expect(summary.failures.isEmpty)
        #expect(try Data(contentsOf: root.appending(path: "3")) == Data("kept".utf8))
        #expect(try Data(contentsOf: root.appending(path: "0")) == Data(Self.data[Self.files[0]]))
    }

    /// A file that's to be replaced stays, if nothing of the new one can be decoded.
    @Test func replacedByNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let undecodable: [UInt8] = [0xE0, 0x00, 0xC7, 0x00, 0x09, 0x5D, 0xFF] + [UInt8](repeating: 0, count: 9)
        let packed = undecodable + Crafted.lzma2([Array(Self.blocks[0].dropFirst(200))] + Array(Self.blocks.dropFirst()))
        let archive = try Self.archive("replacing", packed: packed, in: directory)
        var options = Self.options(decoders: 1, chunks: 2)
        options.existingItems = .replace
        let root = directory.path("there")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: root.appending(path: "0"))
        await #expect(throws: SevenZipError.self) { _ = try await Fixtures.extract(archive, into: directory, name: "there", options: options) }
        #expect(try Data(contentsOf: root.appending(path: "0")) == Data("precious".utf8))
    }

    /// Stopped anywhere, nothing waits for what won't come.
    @Test func cancelled() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Self.archive("stopped", packed: Crafted.lzma2(Self.blocks), in: directory)
        for round in 0..<20 {
            let options = Self.options(decoders: 1 + round % 5, chunks: 2 + round)
            let task = Task(executorPreference: OwnThreads.executor) {
                _ = try? await Fixtures.extract(archive, into: directory, name: "\(round)", options: options)
            }
            for _ in 0..<(round * 7) { await Task.yield() }
            task.cancel()
            await task.value
        }
    }
}
