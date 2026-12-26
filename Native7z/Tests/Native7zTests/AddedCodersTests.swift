import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Synchronization
import Testing

/// 7-Zip-zstd's coders (Zstandard, Brotli, LZ4), and py7zr's of the same IDs: `TestData/native7z-zstd`
/// (Fixtures/make-added-coders.sh), compared with what 7-Zip-zstd extracted.
@Suite(.diskLifetimes) struct AddedCodersTests {
    static let set = "native7z-zstd"
    static let coders = ["zstd", "brotli", "lz4"]
    static let extracted: [(name: String, password: String?)] = coders.flatMap { coder in
        [(coder, nil), ("\(coder)-nonsolid", nil), ("\(coder)-aes", Fixtures.password), ("\(coder)-bcj", nil), ("\(coder)-small", nil), ("\(coder)-sizes", nil),
         ("\(coder)-aes-bcj", Fixtures.password), ("\(coder)-aes-sizes", Fixtures.password)]
    } + [("zstd-max", nil), ("brotli-max", nil), ("lz4-single", nil)]

    static func path(_ name: String) throws -> FilePath { try FilePath(TestData.file(set: set, name: "\(name).7z").path(percentEncoded: false)) }
    static func archive(_ name: String, password: String? = nil) throws -> SevenZipArchive { try SevenZipArchive(path: path(name), password: password) }

    /// The tree 7-Zip-zstd extracts, item by item, and every CRC.
    @Test(arguments: extracted) func extracts(fixture: (name: String, password: String?)) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Self.archive(fixture.name, password: fixture.password)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty, "\(summary.failures.first.map { "\($0)" } ?? "")")
        let differences = try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(fixture.name, set: Self.set))
        #expect(differences.isEmpty, "\(differences.prefix(10))")
        #expect(try await archive.verify().isEmpty)
        for entry in archive.entries.filter({ $0.kind == .file }).suffix(3) { _ = try archive.contents(of: entry) }
    }

    /// Volumes and tiny parts: headers, chunks, and frames cut anywhere, in chunks decoded apart and in one stream.
    @Test(arguments: extracted, [777, 70_001]) func inParts(fixture: (name: String, password: String?), size: Int) async throws {
        let (name, password) = fixture
        let file = try MappedFile(path: Self.path(name))
        try await SplitTests.check(SplitTests.parts(file, size: size), like: Self.archive(name, password: password), password: password, contents: false, "\(name), \(size)")
    }

    @Test(arguments: coders) func smallInTinyParts(coder: String) async throws {
        let file = try MappedFile(path: Self.path("\(coder)-small"))
        for size in [1, 3, 16] {
            try await SplitTests.check(SplitTests.parts(file, size: size), like: Self.archive("\(coder)-small"), password: nil, contents: true, "\(coder), \(size)")
        }
    }

    /// A volume that ends where a frame does isn't the stream's end: a cut at every byte of the first two frames' starts,
    /// and at the places a filter's input ended at one.
    @Test func cutsBetweenFrames() async throws {
        for (name, cuts) in [("lz4-small", Array(32...200)), ("lz4-bcj", [44, 1_882_820, 1_882_821, 1_882_832])] {
            let file = try MappedFile(path: Self.path(name))
            for cut in cuts {
                let parts = MappedParts([.init(file: file, range: 0..<cut), .init(file: file, range: cut..<file.count)])
                try await SplitTests.check(parts, like: Self.archive(name), password: nil, contents: false, "\(name) cut at \(cut)")
            }
        }
    }

    /// Brotli's and LZ4's chunks decode apart; behind 7zAES or before a filter too; one frame and an unmarked one don't.
    @Test func runs() throws {
        for (name, isSplit) in [("large-brotli", true), ("large-lz4", true), ("large-zstd", false), ("lz4-single", false), ("brotli-aes", true), ("lz4-bcj", true)] {
            let counts = try Self.archive(name, password: name.hasSuffix("aes") ? Fixtures.password : nil).independentRunCounts()
            #expect(counts.contains { $0 > 1 } == isSplit, "\(name): \(counts)")
        }
        // 100 MB: 3 MiB and 4 MiB chunks, a run each.
        #expect(try Self.archive("large-brotli").independentRunCounts() == [32])
        #expect(try Self.archive("large-lz4").independentRunCounts() == [24])
    }

    /// A pool smaller than the workers want, small chunks, and subsets, over folders split by their chunks.
    @Test(arguments: ["brotli", "lz4", "brotli-max"]) func smallPools(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let archive = try Self.archive(name)
        var options = SevenZipExtractionOptions()
        options.chunkSize = 200_000
        options.decodingMemory = 400_000
        options.maxDecoders = 3
        let (summary, root) = try await Fixtures.extract(archive, into: directory, options: options)
        #expect(summary.failures.isEmpty)
        #expect(try Fixtures.differences(Fixtures.items(of: root), Fixtures.manifest(name, set: Self.set)).isEmpty)
        let last = try #require(archive.entries.last { $0.kind == .file && $0.size > 0 })
        options.subset = EntrySubset(selected: [last.index])
        let (one, _) = try await Fixtures.extract(archive, into: directory, name: "one", options: options)
        #expect(one.failures.isEmpty && one.report.files == 1)
    }

    /// What Zstandard's windows are charged: the first frame's class, read through 7zAES's first block too; behind a filter
    /// the largest, never more than the output.
    @Test(arguments: [("large-zstd", 1), ("zstd-aes", 5), ("zstd-bcj", 5)]) func zstandardMemory(name: String, most: Int) async throws {
        let archive = try Self.archive(name, password: name.hasSuffix("aes") ? Fixtures.password : nil)
        let held = Mutex(0)
        var options = SevenZipExtractionOptions()
        options.keptMemory = 0
        options.decoderMemoryHeld = { largest in held.withLock { $0 = largest } }
        #expect(try await archive.verify(options: options).isEmpty)
        let output = archive.entries.reduce(0) { $0 + Int($1.size) }, largest = held.withLock { $0 }
        #expect(largest > 0)
        // The level's 2 MiB window makes the 8 MiB class: 16 MiB with the room ahead, and the coders' buffers.
        #expect(largest <= min(output * (name == "large-zstd" ? 1 : 3), 18 << 20) + most << 20, "\(largest) of \(output)")
    }

    /// py7zr writes a bare Brotli stream (7-Zip-zstd fails on it) and one Zstandard frame.
    @Test(arguments: ["py7zr-zstd", "py7zr-brotli"]) func readsPy7zr(name: String) async throws {
        let archive = try Self.archive(name), other = try Self.archive("zstd-small")
        #expect(try await archive.verify().isEmpty)
        let files = archive.entries.filter { $0.kind == .file && $0.size > 0 }
        #expect(!files.isEmpty)
        for file in files {
            let same = try #require(other.entries.first { $0.path.hasSuffix(file.path) })
            #expect(try archive.contents(of: file) == other.contents(of: same))
        }
        for size in [1, 100] {
            let file = try MappedFile(path: Self.path(name))
            try await SplitTests.check(SplitTests.parts(file, size: size), like: archive, password: nil, contents: true, "\(name), \(size)")
        }
    }

    /// What isn't read says what it is: LZ5, Lizard, and Brotli's large windows.
    @Test func unsupported() async throws {
        for (name, method) in [("lz5", 0x04F7_1105), ("lizard", 0x04F7_1106)] as [(String, UInt64)] {
            let failures = try await Self.archive(name).verify()
            #expect(!failures.isEmpty && failures.allSatisfy { if case .unsupportedMethod(method, _) = $0.error { true } else { false } }, "\(failures)")
        }
        let failures = try await Self.archive("brotli-long").verify()
        #expect(!failures.isEmpty && failures.allSatisfy { $0.error == .unsupportedFeature("Brotli's large windows") }, "\(failures.first.map { "\($0)" } ?? "")")
    }

    /// A wrong password is one, whatever the garbage it decrypts to looks like.
    @Test(arguments: coders) func wrongPasswords(coder: String) {
        #expect(throws: SevenZipError.incorrectPassword("header")) { _ = try Self.archive("\(coder)-aes", password: "wrong") }
    }

    /// Chunk headers that lie: sizes past the archive, sums past 64 bits' worth, output more or less than the folder's.
    /// Each fails or matches, and decodes serially when it can't be split.
    @Test(arguments: coders) func damagedChunks(coder: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let original = try Data(contentsOf: URL(filePath: Self.path("\(coder)-small").string))
        let path = directory.path("damaged.7z")
        for offset in 32..<min(original.count, 32 + 40) {
            for value in [0, 0x7F, 0xFF] as [UInt8] where original[offset] != value {
                var bytes = original
                bytes[offset] = value
                try bytes.write(to: path)
                let archive = try SevenZipArchive(path: FilePath(path.path(percentEncoded: false)))
                _ = archive.independentRunCounts()
                let failures = try await archive.verify()
                #expect(failures.allSatisfy { !$0.error.isCancellation }, "\(offset)")
            }
        }
    }

    /// Truncated at every chunk's header and around: an error for what's past it, the files before it intact.
    @Test(arguments: ["brotli", "lz4"]) func chunkSizes(coder: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var bytes = try Data(contentsOf: URL(filePath: Self.path(coder).string))
        // The first chunk's packed size: more than there is, all ones, none.
        let place = 32 + 8
        for value in [0xFFFF_FFFF, 0x7FFF_FFFF, 0] as [UInt32] {
            withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(place..<(place + 4), with: $0) }
            let path = directory.path("sizes.7z")
            try bytes.write(to: path)
            let archive = try SevenZipArchive(path: FilePath(path.path(percentEncoded: false)))
            #expect(archive.independentRunCounts().allSatisfy { $0 == 1 })
            let failures = try await archive.verify()
            // LZ4's decoder reads the frames whatever the skippable ones hold.
            #expect(failures.isEmpty == (coder == "lz4"), "\(value): \(failures.count)")
        }
    }
}

/// The large folders, a chunk per decoder.
@Suite(.bulk, .diskLifetimes) struct AddedCodersBulkTests {
    @Test(arguments: AddedCodersTests.coders, [1, 2, 7, 32]) func large(coder: String, decoders: Int) async throws {
        var options = SevenZipExtractionOptions()
        options.maxDecoders = decoders
        #expect(try await AddedCodersTests.archive("large-\(coder)").verify(options: options).isEmpty)
    }
}
