import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Testing

/// Apple's LZFSE and LZ4 frames decoded a block at a time (`compression_tool`'s `.lzfse` and `.lz4`, Compression's
/// stream and buffer output): every block kind, blocks too large for a chunk (a run's 23 MB LZFSE block), matches into
/// earlier blocks, the streaming limits, and input a byte at a time.
@Suite struct AppleFrameStreamTests {
    enum Family: String, CaseIterable, CustomTestStringConvertible {
        case lzfse, lz4
        var testDescription: String { rawValue }
        var format: DecompressionFormat { self == .lzfse ? .lzfse : .lz4(framed: true) }
        var algorithm: AppleCompression.Algorithm { self == .lzfse ? .lzfse : .lz4 }
    }

    static let sizes = [0, 1, 3_000, 4_095, 4_096, 65_535, 65_536, 65_537, 1_048_575, 1_048_577, 3_000_001]

    /// Compression's buffer API's streams at sizes around its blocks' and the chunks' edges.
    @Test(.appleReference("Compression"), arguments: Family.allCases)
    func compressionStreams(_ family: Family) throws {
        for size in Self.sizes {
            for (name, data) in [("text", SampleBytes.text(size, seed: UInt64(size))), ("mixed", StreamedSamples.mixed(size, seed: 1))] {
                let stream = appleEncode(data, family.algorithm)
                try StreamedDecoding.checkAll(stream, family.format, expected: data, "\(family) \(name) \(size)")
            }
        }
    }

    /// `compression_tool`'s streams (its stream API's blocks): text, random bytes (stored LZ4 blocks), and a run.
    @Test(.enabled(if: ReferenceTools.compressionTool != nil, "compression_tool isn't installed"), arguments: Family.allCases)
    func compressionToolStreams(_ family: Family) throws {
        for (name, data) in [
            ("text", SampleBytes.text(2_500_001, seed: 2)), ("random", SampleBytes.random(700_001, seed: 3)),
            ("mixed", StreamedSamples.mixed(1_300_001, seed: 4)),
        ] {
            let stream = try ReferenceTools.appleEncode(data, family.rawValue)
            try StreamedDecoding.checkAll(stream, family.format, expected: data, "\(family) \(name)")
        }
    }

    /// A run makes LZFSE blocks of 23 MB (10,000 matches of 2,359 bytes): larger than any chunk, decoded apart and
    /// delivered over several.
    @Test(.enabled(if: ReferenceTools.compressionTool != nil, "compression_tool isn't installed"))
    func blocksLargerThanAChunk() throws {
        let data = StreamedSamples.zeros(30_000_000) + SampleBytes.text(100_000, seed: 5)
        let stream = try ReferenceTools.appleEncode(data, "lzfse")
        #expect(try StreamedDecoding.staged(stream, .lzfse) == data)
        #expect(try StreamedDecoding.borrowed(stream, .lzfse) == data)
        #expect(try StreamedDecoding.transformed(stream, .lzfse, step: 1_000_000, room: 300_001) == data)
    }

    /// Matches reaching into earlier blocks, up to LZFSE's 262,139 bytes and LZ4's 65,535 back: a random stretch
    /// repeated after more than a block.
    @Test(.appleReference("Compression"), arguments: Family.allCases)
    func matchesIntoEarlierBlocks(_ family: Family) throws {
        let distance = family == .lzfse ? 250_000 : 60_000
        let stretch = SampleBytes.random(distance, seed: 6)
        let data = SampleBytes.text(1_000_000, seed: 7) + stretch + stretch + stretch + SampleBytes.text(500_000, seed: 8)
        let stream = appleEncode(data, family.algorithm)
        try StreamedDecoding.checkAll(stream, family.format, expected: data, "\(family)")
    }

    /// `bv41` blocks larger than a chunk that reach into earlier blocks (Compression writes 64 KiB blocks, which always
    /// fit one): an `lz4 -BD` frame's 4 MiB dependent blocks, rewrapped as Apple's, decoded apart after the history.
    @Test(.enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed"))
    func largeLZ4BlocksIntoEarlierBlocks() throws {
        let data = SampleBytes.periodic(13_000_007, period: 30_011, seed: 18)
        let frame = try ReferenceTools.lz4Frame(data, ["-B7", "-BD", "--single-thread", "--no-frame-crc"])
        #expect(frame[4] & 0x28 == 0, "no content size, dependent blocks")
        var stream: [UInt8] = []
        var position = 7, decoded = 0
        while true {
            let size = Int(frame[position]) | Int(frame[position + 1]) << 8 | Int(frame[position + 2]) << 16 | Int(frame[position + 3]) << 24
            if size == 0 { break }
            let block = frame[(position + 4)..<(position + 4 + size)]
            let blockSize = min(4 << 20, data.count - decoded)
            #expect(size & 0x8000_0000 == 0 && size <= AppleFrameStreamTests.maximumEncoded, "a compressed block within the limit")
            stream += Array("bv41".utf8) + Self.le32(blockSize) + Self.le32(size) + block
            decoded += blockSize
            position += 4 + size
        }
        stream += Array("bv4$".utf8)
        try StreamedDecoding.checkAll(stream, .lz4(framed: true), expected: data, "rewrapped")
    }

    static let maximumEncoded = 256 << 10

    /// Long matches at every offset under 16 (runs of every period, written as a 16-byte pattern stored every multiple
    /// of the period), of every length to 300, through LZ4 (raw and framed), LZFSE, and LZVN.
    @Test(.appleReference("Compression")) func runsOfEveryShortPeriod() throws {
        var data: [UInt8] = []
        for period in 1...15 {
            for length in [17, 18, 31, 32, 33, 47, 100, 255, 300] {
                let unit = SampleBytes.random(period, seed: UInt64(period * 1_000 + length))
                data += (0..<(period + length)).map { unit[$0 % period] }
                data += SampleBytes.random(23, seed: UInt64(length)) // a literal run between matches
            }
        }
        for (algorithm, format) in [(AppleCompression.Algorithm.lz4, DecompressionFormat.lz4(framed: true)), (.lzfse, .lzfse)] {
            let stream = appleEncode(data, algorithm)
            try StreamedDecoding.checkAll(stream, format, expected: data, "\(format)")
        }
        let raw = appleEncode(data, .lz4Raw)
        var decompressor = try Decompressor(for: .lz4(framed: false))
        var output: [UInt8] = []
        try output.append(writingUpTo: data.count) { (span: inout OutputRawSpan) throws(BytesError) in
            _ = try decompressor.decompressAll(raw.span.bytes, into: &span, decodedSize: data.count)
        }
        #expect(output == data)
        #expect(try lzvnDecode(lzvnReferenceEncode(data), capacity: data.count).get() == data)
    }

    /// `bvx1` blocks (the plain header) and stored blocks among `bvx2` and `bvxn` ones, in one stream.
    @Test(.appleReference("Compression")) func everyLZFSEBlockKind() throws {
        let text = SampleBytes.text(200_000, seed: 9)
        let blocks = lzfseBlocks(appleEncode(text, .lzfse))
        let small = SampleBytes.text(2_000, seed: 10)
        let lzvn = lzfseBlocks(appleEncode(small, .lzfse))
        #expect(lzvn.first?.magic == "bvxn")
        let raw = SampleBytes.random(70_000, seed: 11)
        let stored = Array("bvx-".utf8) + Self.le32(raw.count) + raw
        var stream: [UInt8] = []
        var expected: [UInt8] = []
        // Each piece decodes on its own: blocks of separate streams can't reach into each other.
        for (index, block) in blocks.dropLast().enumerated() {
            stream += index.isMultiple(of: 2) ? lzfseBlockAsV1(block.bytes) : Array(block.bytes)
        }
        expected += text
        stream += stored
        expected += raw
        stream += lzvn.dropLast().flatMap(\.bytes)
        expected += small
        stream += Array("bvx$".utf8)
        try StreamedDecoding.checkAll(stream, .lzfse, expected: expected, "every kind")
    }

    /// Stored LZ4 blocks (`bv4-`) larger than a chunk.
    @Test func largeStoredBlocks() throws {
        let raw = SampleBytes.random(2_500_000, seed: 12)
        let stream = Array("bv4-".utf8) + Self.le32(raw.count) + raw + Array("bv4$".utf8)
        try StreamedDecoding.checkAll(stream, .lz4(framed: true), expected: raw, "stored")
    }

    /// A byte at a time through staged input and `transform`, and output a byte at a time.
    @Test(.appleReference("Compression"), .timeLimit(.minutes(1)), arguments: Family.allCases)
    func tricklesAByteAtATime(_ family: Family) throws {
        let data = StreamedSamples.mixed(150_000, seed: 13)
        let stream = appleEncode(data, family.algorithm)
        #expect(try StreamedDecoding.staged(stream, family.format, step: 1) == data)
        #expect(try StreamedDecoding.transformed(stream, family.format, step: 1, room: 4_096) == data)
        #expect(try StreamedDecoding.transformed(stream, family.format, step: 20_000, room: 1) == data)
    }

    /// Every cut of a small stream is too short.
    @Test(.appleReference("Compression"), arguments: Family.allCases)
    func everyCutIsTooShort(_ family: Family) {
        let data = StreamedSamples.mixed(6_000, seed: 14)
        let stream = appleEncode(data, family.algorithm)
        for cut in 0..<stream.count {
            #expect(throws: BytesError.insufficientData, "cut \(cut)") { _ = try StreamedDecoding.staged(Array(stream.prefix(cut)), family.format) }
        }
    }

    /// The stream ends at its end block, as Compression's does: bytes after it are left (a second stream too).
    @Test(.appleReference("Compression"), arguments: Family.allCases)
    func endsAtTheEndBlock(_ family: Family) throws {
        let data = SampleBytes.text(100_000, seed: 15)
        let stream = appleEncode(data, family.algorithm)
        var chunks = ChunkedDecompressor()
        // Staged in two pieces, the first 10 bytes past the end: those are left.
        #expect(try StreamEndTests.decodeStaged(&chunks, stream + stream, family.format, cuts: [stream.count + 10]) == data)
        #expect(unsafe chunks.pendingInput.count == 10)
        var decompressor = try Decompressor(for: family.format)
        var output: [UInt8] = []
        let progress = try output.append(writingUpTo: data.count) { (span: inout OutputRawSpan) throws(BytesError) in
            try decompressor.decompress((stream + [1, 2, 3]).span.bytes, into: &span)
        }
        #expect(progress.status == .finished && progress.consumed == stream.count)
        // A local first: `#expect` can't read a noncopyable value's property.
        let finished = decompressor.isFinished
        #expect(finished)
    }

    /// Blocks streaming refuses: LZ4 and LZVN blocks over 256 KiB compressed or 24 MiB decoded (a limit), an LZFSE
    /// block larger than its counts allow, and an unknown block.
    @Test(.appleReference("Compression")) func streamingLimits() {
        let tooLong = Array("bv41".utf8) + Self.le32(1_000) + Self.le32((256 << 10) + 1)
        #expect(throws: BytesError.limitExceeded) { _ = try StreamedDecoding.staged(tooLong, .lz4(framed: true)) }
        let tooLarge = Array("bvxn".utf8) + Self.le32((24 << 20) + 1) + Self.le32(100)
        #expect(throws: BytesError.limitExceeded) { _ = try StreamedDecoding.staged(tooLarge, .lzfse) }
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(Array("bvx?".utf8), .lzfse) }
        // A `bv4` block in an LZFSE stream, and a `bvx` block in an LZ4 one.
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(Array("bv4$".utf8), .lzfse) }
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(Array("bvx$".utf8), .lz4(framed: true)) }
        // A `bvx2` block whose lmd payload claims a megabyte.
        var block = Array(lzfseBlocks(appleEncode(SampleBytes.text(50_000, seed: 16), .lzfse))[0].bytes)
        block[23] |= 0x0F // v1's bits 56–59, the top of its bits 40–59: the lmd payload size
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(block + Array("bvx$".utf8), .lzfse) }
    }

    /// An LZFSE header can't claim more output than its literals and matches make, streaming or whole.
    @Test(.appleReference("Compression")) func decodedSizeBoundedByCounts() {
        var block = Array(lzfseBlocks(appleEncode(SampleBytes.text(50_000, seed: 17), .lzfse))[0].bytes)
        // The decoded size, at bytes 4–7: past 40,000 + 10,000 × 2,359.
        block.replaceSubrange(4..<8, with: Self.le32(23_630_005))
        let stream = block + Array("bvx$".utf8)
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(stream, .lzfse) }
        // Refused for its header, not for want of room (which a caller would answer with more).
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.whole(stream, .lzfse, capacity: 1 << 20) }
    }

    static func le32(_ value: Int) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
}

/// Large streams and every cut.
@Suite(.bulk) struct AppleFrameStreamBulkTests {
    @Test(.enabled(if: ReferenceTools.compressionTool != nil, "compression_tool isn't installed"), arguments: AppleFrameStreamTests.Family.allCases)
    func largeStreams(_ family: AppleFrameStreamTests.Family) throws {
        let data = StreamedSamples.mixed(40_000_003, seed: 31) + SampleBytes.text(7_000_001, seed: 32)
        let stream = try ReferenceTools.appleEncode(data, family.rawValue)
        try StreamedDecoding.checkAll(stream, family.format, expected: data, "\(family)")
        #expect(try StreamedDecoding.staged(stream, family.format, step: 77_777) == data)
    }

    /// Every size from 0 to 400 bytes, and every cut of a stream of several blocks.
    @Test(.appleReference("Compression"), arguments: AppleFrameStreamTests.Family.allCases)
    func everySmallSizeAndCut(_ family: AppleFrameStreamTests.Family) throws {
        for size in 0...400 {
            let data = SampleBytes.mixed(size, seed: UInt64(size))
            #expect(try StreamedDecoding.staged(appleEncode(data, family.algorithm), family.format) == data, "\(size)")
        }
        let data = StreamedSamples.mixed(300_000, seed: 33)
        let stream = appleEncode(data, family.algorithm)
        var chunks = ChunkedDecompressor()
        for cut in stride(from: 0, through: stream.count, by: 7) {
            let output = try StreamEndTests.decodeStaged(&chunks, stream, family.format, cuts: [cut])
            guard output == data else {
                Issue.record("\(family): cut at \(cut) of \(stream.count)")
                return
            }
        }
    }
}
