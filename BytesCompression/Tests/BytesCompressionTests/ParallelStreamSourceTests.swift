import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import CLZMA
import CZstd
import Synchronization
import Testing

/// Multi-unit streams decoded in parallel (`ParallelStreamSource`): the same blocks as `StreamBlockSource` hands out
/// (the same bytes, full blocks but the last, the same failures, every buffer and slot back), for multi-block `.xz`
/// files, `.zst` files of several frames, and `.bz2` files' blocks found by scanning.
@Suite struct ParallelStreamSourceTests {
    // MARK: Fixtures

    static let text = SampleBytes.mixed(1_200_000, seed: 41)

    /// A `.bz2` file whose every block holds the block magic in its symbol map, at no block's start: bytes from 18
    /// values whose map is 0x3141 (ranges 2, 3, 7, 9, 15), then 0x5926 and 0x5359 (ranges 2 and 3).
    static let magicAlphabet: [UInt8] = [33, 35, 36, 39, 42, 45, 46, 49, 51, 54, 55, 57, 59, 60, 63, 112, 144, 255]
    /// No 4 equal bytes in a row: bzip2's run-length coding would add their count bytes to the map.
    static let magicText: [UInt8] = {
        var generator = SplitMix64(seed: 43)
        var bytes: [UInt8] = []
        while bytes.count < 450_000 {
            let byte = magicAlphabet[Int(generator.next() % UInt64(magicAlphabet.count))]
            if bytes.count >= 3, bytes.suffix(3).allSatisfy({ $0 == byte }) { continue }
            bytes.append(byte)
        }
        return bytes
    }()

    /// A skippable frame of `count` bytes.
    static func skippable(_ count: Int) -> [UInt8] {
        [0x50, 0x2A, 0x4D, 0x18] + (0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) } + [UInt8](repeating: 0xAB, count: count)
    }

    struct Fixture: Sendable, CustomTestStringConvertible {
        var name: String
        var stream: [UInt8]
        var format: DecompressionFormat
        var expected: [UInt8]
        var testDescription: String { name }
    }

    static let fixtures: [Fixture] = {
        let text = Self.text
        let half = text.count / 2
        var fixtures: [Fixture] = []
        for (name, check) in [("none", LZMA_CHECK_NONE), ("CRC-32", LZMA_CHECK_CRC32), ("CRC-64", LZMA_CHECK_CRC64), ("SHA-256", LZMA_CHECK_SHA256)] {
            fixtures.append(Fixture(name: "xz \(name)", stream: xzCompressBlocks(text, preset: 1, blockSize: 100_000, check: check), format: .xz(), expected: text))
        }
        // Two streams, padding between and after, different check types and block sizes.
        let streams = xzCompressBlocks(Array(text[..<half]), preset: 1, blockSize: 70_000, check: LZMA_CHECK_CRC32) + [0, 0, 0, 0]
            + xzCompressBlocks(Array(text[half...]), preset: 2, blockSize: 130_000, check: LZMA_CHECK_CRC64) + [UInt8](repeating: 0, count: 8)
        fixtures.append(Fixture(name: "xz streams", stream: streams, format: .xz(), expected: text))

        // Frames of several sizes (one empty), skippable frames between them, and a frame too large for a slot
        // (decoded in order by the emitter).
        var frames: [UInt8] = []
        var start = 0
        for (index, size) in [60_000, 90_000, 0, 50_000, 300_000].enumerated() {
            frames += (try? compressed(Array(text[start..<(start + size)]), .zstd(level: index % 2 == 0 ? 3 : 1))) ?? []
            if index == 1 { frames += skippable(100) }
            start += size
        }
        frames += skippable(0)
        // Past a slot's 1 MiB.
        let large = (try? compressed(Array(text[start...]) + text, .zstd(level: 1))) ?? []
        fixtures.append(Fixture(name: "zstd frames", stream: frames + large, format: .zstd(), expected: text + text))

        fixtures.append(Fixture(name: "bzip2 blocks", stream: bzip2Compress(text, level: 1), format: .bzip2, expected: text))
        // pbzip2's shape: a stream per piece, levels differing.
        let pieces = bzip2Compress(Array(text[..<250_000]), level: 1) + bzip2Compress(Array(text[250_000..<700_000]), level: 3)
            + bzip2Compress(Array(text[700_000...]), level: 2)
        fixtures.append(Fixture(name: "bzip2 streams", stream: pieces, format: .bzip2, expected: text))
        fixtures.append(Fixture(name: "bzip2 false magic", stream: bzip2Compress(magicText, level: 1), format: .bzip2, expected: magicText))
        // Runs: each block's 100,000 bytes expand 50 times.
        let zeros = [UInt8](repeating: 0, count: 6_000_000) + Array(text[..<100_000])
        fixtures.append(Fixture(name: "bzip2 runs", stream: bzip2Compress(zeros, level: 1), format: .bzip2, expected: zeros))
        return fixtures
    }()

    // MARK: Helpers

    /// What a source handed out: its bytes, its blocks' sizes, and its failure.
    struct Drained {
        var bytes: [UInt8] = []
        var sizes: [Int] = []
        var failure: TestFailure?
    }

    static func stage(_ stream: [UInt8], failingOffset: Int = -1, mapped: Bool = false) -> MemoryStage {
        MemoryStage(bytes: stream, blocks: [], failingOffset: failingOffset, mapped: mapped)
    }

    static func parallel(
        _ stream: [UInt8], _ format: DecompressionFormat, blockSize: Int = 65_536, decoders: Int = 4, extraBuffers: Int = 2, failingOffset: Int = -1,
        mapped: Bool = false
    ) -> ParallelStreamSource<MemoryStage>? {
        ParallelStreamSource.parallel(
            stage: stage(stream, failingOffset: failingOffset, mapped: mapped), format: format, file: 0..<stream.count, blockSize: blockSize,
            decoders: decoders, extraBuffers: extraBuffers, smallUnits: true
        )
    }

    static func serial(_ stream: [UInt8], _ format: DecompressionFormat, blockSize: Int = 65_536, failingOffset: Int = -1) -> StreamBlockSource<MemoryStage> {
        StreamBlockSource(stage: stage(stream, failingOffset: failingOffset), format: format, file: 0..<stream.count, blockSize: blockSize, extraBuffers: 2)
    }

    /// Takes every block, as a consumer does, checking offsets and that every buffer (and slot) comes back.
    static func drained<Source: StreamingBlockSource>(_ source: Source) async -> Drained where Source.Failure == TestFailure {
        var drained = Drained()
        let failure: TestFailure? = await source.withDecoding { _ in
            do throws(TestFailure) {
                while let block = try await source.nextBlock() {
                    #expect(block.rawOffset == drained.bytes.count)
                    #expect(block.index == drained.sizes.count)
                    drained.sizes.append(block.rawSize)
                    drained.bytes.append(copying: source.pool.bytes(block.buffer.index, at: 0, count: block.rawSize))
                    _ = consume block
                }
                return nil
            } catch {
                return error
            }
        }
        drained.failure = failure
        #expect(source.pool.buffersInUse == 0)
        if let parallel = source as? ParallelStreamSource<MemoryStage> { #expect(parallel.slotsInUse == 0) }
        return drained
    }

    /// The parallel source's outcome against the serial one's: both decode it (to the same bytes), or both fail (the
    /// parallel one's bytes a prefix of `whole`, the undamaged stream's).
    static func agree(_ stream: [UInt8], _ format: DecompressionFormat, whole: [UInt8], blockSize: Int = 65_536, _ name: String) async {
        let reference = await drained(serial(stream, format, blockSize: blockSize))
        guard let source = parallel(stream, format, blockSize: blockSize) else { return } // Nothing to compare: in order.
        let parallel = await drained(source)
        #expect((parallel.failure == nil) == (reference.failure == nil), "\(name): \(String(describing: parallel.failure)) against \(String(describing: reference.failure))")
        if parallel.failure == nil {
            #expect(parallel.bytes == reference.bytes, "\(name)")
        } else {
            #expect(parallel.bytes.count <= whole.count && parallel.bytes[...] == whole[..<parallel.bytes.count], "\(name): not a prefix")
            if case let .engine(.decoding(_, _, kind)) = parallel.failure { #expect(kind == .stream, "\(name)") }
        }
    }

    /// Where the fixture's units start (each read by the parallel source; the first two not read by its analysis
    /// past the stream's first bytes).
    static func unitOffsets(_ fixture: Fixture) -> [Int] {
        let stream = fixture.stream
        switch fixture.format {
        case .xz:
            let read: (Int, Int, inout [UInt8]) -> Bool = { offset, count, buffer in
                buffer = Array(stream[offset..<(offset + count)])
                return true
            }
            return (XZBlockIndex.locate(fileSize: stream.count, read: read) ?? []).map(\.offset)
        case .zstd:
            let read: (Int, Int, inout [UInt8]) -> Bool = { offset, count, buffer in
                guard offset + count <= stream.count else { return false }
                buffer = Array(stream[offset..<(offset + count)])
                return true
            }
            return (ZstdFrameIndex.locate(fileSize: stream.count, maximumFrameSize: .max, read: read) ?? []).map(\.offset)
        default:
            var offsets: [Int] = []
            var bit = 0
            while let found = BZip2BlockScan.next(in: stream.span.bytes, fromBit: bit) {
                offsets.append(found >> 3)
                bit = found + 1
            }
            return offsets
        }
    }

    // MARK: Decoding

    /// Every fixture, read and mapped, at block sizes that do and don't divide the units: the stream's bytes, in full
    /// blocks but the last, all the input counted.
    @Test(arguments: fixtures, [4_096, 65_536, 300_000])
    func decodesLikeTheStream(fixture: Fixture, blockSize: Int) async throws {
        for mapped in [false, true] {
            let source = try #require(Self.parallel(fixture.stream, fixture.format, blockSize: blockSize, mapped: mapped), "\(fixture.name)")
            let result = await Self.drained(source)
            #expect(result.failure == nil, "\(fixture.name): \(String(describing: result.failure))")
            #expect(result.bytes == fixture.expected, "\(fixture.name) mapped: \(mapped)")
            #expect(result.sizes.dropLast().allSatisfy { $0 == blockSize }, "\(fixture.name)")
            #expect(source.consumedInput.load(ordering: .relaxed) == fixture.stream.count, "\(fixture.name)")
            // Only the zstd fixture's last frame is too large for a slot.
            #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == (fixture.name.contains("zstd") ? 1 : 0), "\(fixture.name)")
        }
    }

    /// The factory chooses the parallel source only for streams of independent units, and decoding in order otherwise.
    @Test func chooses() throws {
        func make(_ stream: [UInt8], _ format: DecompressionFormat, decoders: Int = 4) -> any StreamingBlockSource<TestFailure> {
            ParallelStreamSource.make(stage: Self.stage(stream), format: format, file: 0..<stream.count, blockSize: 65_536, decoders: decoders, extraBuffers: 2)
        }
        let text = Self.text
        let blocks = xzCompressBlocks(text, preset: 1, blockSize: 100_000)
        #expect(make(blocks, .xz()) is ParallelStreamSource<MemoryStage>)
        #expect(make(blocks, .xz(), decoders: 1) is StreamBlockSource<MemoryStage>)
        #expect(make(xzCompress(text, preset: 1), .xz()) is StreamBlockSource<MemoryStage>) // One block.
        let frames = try compressed(Array(text[..<500_000]), .zstd(level: 1)) + compressed(Array(text[500_000...]), .zstd(level: 1))
        #expect(make(frames, .zstd()) is ParallelStreamSource<MemoryStage>)
        #expect(try make(compressed(text, .zstd(level: 1)), .zstd()) is StreamBlockSource<MemoryStage>) // One frame.
        #expect(try make(compressed(text, .deflate(.gzip, level: 1)), .deflate(.gzip)) is StreamBlockSource<MemoryStage>)
        // Under 1 MiB of bzip2, and a budget too small for two decoders.
        #expect(make(bzip2Compress(Array(text[..<300_000]), level: 1), .bzip2) is StreamBlockSource<MemoryStage>)
        let small = ParallelStreamSource.make(
            stage: Self.stage(blocks), format: .xz(), file: 0..<blocks.count, blockSize: 65_536, decoders: 4, extraBuffers: 2, budget: 600_000
        )
        #expect(small is StreamBlockSource<MemoryStage>)
        // A damaged index: decoded in order (which reports it).
        var damaged = blocks
        damaged[damaged.count - 20] ^= 0x01
        #expect(make(damaged, .xz()) is StreamBlockSource<MemoryStage>)
    }

    /// An empty stream has no blocks, through the factory.
    @Test func emptyStreamHasNoBlocks() async throws {
        for (stream, format) in try [(compressed([], .zstd(level: 3)), DecompressionFormat.zstd()), (xzCompress([], preset: 1), .xz())] {
            let source = ParallelStreamSource.make(stage: Self.stage(stream), format: format, file: 0..<stream.count, blockSize: 4_096, decoders: 4, extraBuffers: 2)
            #expect(try await drain(source).isEmpty)
        }
    }

    /// bzip2's block magic inside a block (in its symbol map) is matched, decoded, and dropped: never accepted.
    @Test(.timeLimit(.minutes(1))) func falseMatchesAreDropped() async throws {
        let stream = bzip2Compress(Self.magicText, level: 1)
        var matches = 0, bit = 0
        while let found = BZip2BlockScan.next(in: stream.span.bytes, fromBit: bit) {
            matches += 1
            bit = found + 1
        }
        let blocks = (Self.magicText.count + 99_980) / 99_981
        #expect(matches == 2 * blocks, "a false match in every block: \(matches) matches, \(blocks) blocks")
        let result = try await Self.drained(#require(Self.parallel(stream, .bzip2)))
        #expect(result.failure == nil && result.bytes == Self.magicText)
        // Past the waste budget (none here), the rest is decoded in order by the emitter; decoders waiting for a slot
        // (every one held by a match in the ring) end.
        for decoders in [2, 4] {
            let inOrder = try #require(Self.parallel(stream, .bzip2, blockSize: 4_096, decoders: decoders, extraBuffers: 0))
            inOrder.wasteBudget = 0
            let ordered = await Self.drained(inOrder)
            #expect(ordered.failure == nil && ordered.bytes == Self.magicText)
            #expect(inOrder.unitsDecodedInOrder.load(ordering: .relaxed) == blocks - 1)
        }
    }

    /// The scan finds the magic at every bit offset, across the scanner's 16-byte steps and the end.
    @Test func scanFindsEveryShift() {
        for shift in 0..<8 {
            for start in [0, 5, 15, 16, 17, 40] {
                var bytes = [UInt8](repeating: 0xFF, count: start + 30)
                // The magic at bit `8 * start + shift`, written bit by bit.
                for index in 0..<48 {
                    let set = (UInt64(0x3141_5926_5359) >> UInt64(47 - index)) & 1 == 1
                    let at = 8 * start + shift + index
                    if !set { bytes[at >> 3] &= ~(0x80 >> UInt8(at & 7)) }
                }
                #expect(BZip2BlockScan.next(in: bytes.span.bytes, fromBit: 0) == 8 * start + shift, "shift \(shift) at \(start)")
                let cut = Array(bytes.prefix(start + 6 + (shift > 0 ? 1 : 0)))
                #expect(BZip2BlockScan.next(in: cut.span.bytes, fromBit: 0) == 8 * start + shift, "at the end: shift \(shift) at \(start)")
                let short = Array(cut.dropLast())
                #expect(BZip2BlockScan.next(in: short.span.bytes, fromBit: 0) == nil)
            }
        }
    }

    /// The waste budget counts what a false match's decoder read: as far as a block can reach (here, the rest of the
    /// file) once its first try, cut at the next match, failed. (It counted the cut: about a block a match, so the first
    /// false match's read of the whole file passed a budget of half of it unnoticed.)
    @Test(.timeLimit(.minutes(1))) func wasteCountsTheExtendedRead() async throws {
        let stream = bzip2Compress(Self.magicText, level: 1)
        let blocks = (Self.magicText.count + 99_980) / 99_981
        let source = try #require(Self.parallel(stream, .bzip2, blockSize: 4_096))
        source.wasteBudget = stream.count / 2
        let result = await Self.drained(source)
        #expect(result.failure == nil && result.bytes == Self.magicText)
        // Past the budget at the first false match (in the first block): every later block decoded in order.
        #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == blocks - 1)
    }

    /// Trailing bytes after a `.bz2` stream that don't start another are ignored (the stream is whole), as decoding in
    /// order ignores them.
    @Test func trailingBytesAfterBZip2() async throws {
        let stream = bzip2Compress(Self.text, level: 1) + SampleBytes.random(5_000, seed: 44)
        let result = try await Self.drained(#require(Self.parallel(stream, .bzip2)))
        #expect(result.failure == nil && result.bytes == Self.text)
        await Self.agree(stream, .bzip2, whole: Self.text, "trailing")
    }

    /// Magics straddling the scan's chunks are found: chunks of a few hundred bytes, read and mapped.
    @Test func smallScanChunks() async throws {
        let stream = bzip2Compress(Self.magicText, level: 1)
        for chunk in [64, 333, 4_096] {
            for mapped in [false, true] {
                let source = try #require(Self.parallel(stream, .bzip2, mapped: mapped))
                source.scanChunk = chunk
                let result = await Self.drained(source)
                #expect(result.failure == nil && result.bytes == Self.magicText, "chunk \(chunk)")
                // Every block a decoder's: the scan found every magic.
                #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == 0, "chunk \(chunk)")
            }
        }
    }

    /// Frames larger than the slots (sized from the first two frames) are decoded in order by the emitter, all through
    /// one streaming decoder made once (each made its own: its buffers, 2.5 MB, per frame).
    /// The zstd walk's header window: frames of tiny blocks (each refill read 64 KiB ahead, headers straddling its end
    /// at many offsets), of blocks around the 8 KiB switch, and of large ones (a 4 KiB read per header), decoded as in
    /// order; and the stream cut at and around both read sizes and just before its end. The frames state their sizes
    /// (one of tiny blocks that doesn't is bounded by 128 KiB a block: decoded in order, never walked).
    @Test func zstdHeaderWindow() async throws {
        let text = Array(Self.text[..<600_000])
        var stream: [UInt8] = []
        for (index, flush) in [.max, 37, 1_000, 7_000, 9_000, 30_000].enumerated() {
            stream += zstdCompressStreaming(Array(text[(index * 100_000)..<((index + 1) * 100_000)]), level: 1, flushEvery: flush, pledged: true)
        }
        // Every frame through the walk and a slot (none decoded in order by the emitter).
        let source = try #require(Self.parallel(stream, .zstd()))
        _ = await Self.drained(source)
        #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == 0)
        await Self.agree(stream, .zstd(), whole: text, "whole")
        for cut in [4_095, 4_096, 4_097, 65_535, 65_536, 65_537, 200_000, stream.count - 3, stream.count - 1] {
            await Self.agree(Array(stream[..<cut]), .zstd(), whole: text, "cut at \(cut)")
        }
        // Runs of tiny blocks across several 64 KiB reads, shifted a byte at a time (a skippable frame first): block
        // headers ending each read at every offset, split by its end or just inside it.
        let tiny = zstdCompressStreaming(Array(text[..<150_000]), level: 1, flushEvery: 37, pledged: true)
            + zstdCompressStreaming(Array(text[150_000..<300_000]), level: 1, flushEvery: 37, pledged: true)
        for shift in 0..<48 {
            let shifted = Self.skippable(shift) + tiny
            let source = try #require(Self.parallel(shifted, .zstd()), "\(shift)")
            let result = await Self.drained(source)
            #expect(result.failure == nil && result.bytes == Array(text[..<300_000]), "\(shift)")
            #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == 0, "\(shift)")
        }
    }

    @Test func largerLaterFramesShareTheInlineDecoder() async throws {
        let small = SampleBytes.text(100_000, seed: 46)
        var stream = zstdCompress(small, level: 1) + zstdCompress(small, level: 1)
        var expected = small + small
        for index in 0..<3 {
            let large = SampleBytes.text(1_200_000, seed: 47 + UInt64(index))
            stream += zstdCompress(large, level: 1)
            expected += large
        }
        let source = try #require(Self.parallel(stream, .zstd()))
        let result = await Self.drained(source)
        #expect(result.failure == nil && result.bytes == expected)
        #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == 3)
        #expect(source.inlineDecodersMade.load(ordering: .relaxed) == 1)
    }

    // MARK: Failures

    /// A frame whose matches reach further back than its window (its descriptor patched from 1 MiB to 128 KiB, its
    /// matches 300,000 bytes back) fails in parallel as in order: decoders decoded frames one-shot, with the whole frame
    /// as history, and took it.
    @Test func matchesPastTheWindowFailBothWays() async throws {
        let random = SampleBytes.random(300_000, seed: 48)
        // In pieces, so the frame states no size: its window is its descriptor's.
        var patched = zstdCompressStreaming(random + random, level: 3, flushEvery: 1 << 17, parameters: [(ZSTD_c_windowLog, 20)])
        try #require(patched[4] & 0x20 == 0)
        patched[5] = 7 << 3
        let first = Array(Self.text[..<100_000])
        let other = zstdCompress(first, level: 1)
        let cases = [(other + patched, first + random + random), (patched + other, random + random + first), (other + other + patched, first + first + random + random)]
        for (stream, whole) in cases {
            try #require(Self.parallel(stream, .zstd()) != nil)
            await Self.agree(stream, .zstd(), whole: whole, "window")
            let result = try await Self.drained(#require(Self.parallel(stream, .zstd())))
            guard case let .engine(.decoding(error, _, _)) = result.failure else {
                Issue.record("\(String(describing: result.failure))")
                continue
            }
            #expect(error == .invalidValue)
        }
    }

    /// The format's size hint bounds every frame's window, in parallel as in order: a stream decoding to more than its
    /// hint, its matches reaching further back than the hint, fails both ways (a frame decoded into a slot, and one too
    /// large for a slot, decoded in order by the emitter); with an honest hint, both decode.
    @Test func sizeHintBoundsWindowsBothWays() async throws {
        let first = Array(Self.text[..<100_000])
        let other = zstdCompress(first, level: 1)
        // Matches 300,000 bytes back (a frame for a slot); 700,000 back in 1.4 MB (too large for a 1 MiB slot).
        let short = SampleBytes.random(300_000, seed: 49), long = SampleBytes.random(700_000, seed: 50)
        // In pieces, so the frames state no size: their windows are their descriptors'.
        let slotted = zstdCompressStreaming(short + short, level: 3, flushEvery: 1 << 17, parameters: [(ZSTD_c_windowLog, 20)])
        let inline = zstdCompressStreaming(long + long, level: 3, flushEvery: 1 << 17, parameters: [(ZSTD_c_windowLog, 21)])
        for (stream, expected, inOrder) in [(other + slotted, first + short + short, 0), (other + other + inline, first + first + long + long, 1)] {
            for hint in [200_000, expected.count] {
                let format = DecompressionFormat.zstd(sizeHint: hint)
                let source = try #require(Self.parallel(stream, format))
                let result = await Self.drained(source)
                #expect((result.failure == nil) == (hint == expected.count), "hint \(hint): \(String(describing: result.failure))")
                if hint == expected.count {
                    #expect(result.bytes == expected)
                    #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == inOrder)
                }
                await Self.agree(stream, format, whole: expected, "hint \(hint)")
            }
        }
    }

    /// A stream's combined CRC that doesn't match its blocks' fails, as decoding in order fails.
    @Test func damagedCombinedCRC() async throws {
        var stream = bzip2Compress(Self.text, level: 1)
        // The end marker's CRC: the 32 bits before the last byte's padding (the stream ends within 5 bytes of it).
        stream[stream.count - 3] ^= 0x01
        let result = try await Self.drained(#require(Self.parallel(stream, .bzip2)))
        guard case let .engine(.decoding(error, _, _)) = result.failure else {
            Issue.record("\(String(describing: result.failure))")
            return
        }
        #expect(error == .checksumMismatch)
        await Self.agree(stream, .bzip2, whole: Self.text, "combined CRC")
    }

    /// A block whose stored CRC doesn't match its bytes fails before any of them are handed out (decoding in order fails
    /// too, after handing them out).
    @Test func damagedBlockCRC() async throws {
        var stream = bzip2Compress(Self.text, level: 1)
        let found = BZip2BlockScan.next(in: stream.span.bytes, fromBit: 33)
        let second = try #require(found)
        // A bit of the block's CRC, the 32 bits after its magic.
        let bit = second + 48 + 9
        stream[bit >> 3] ^= 0x80 >> UInt8(bit & 7)
        let result = try await Self.drained(#require(Self.parallel(stream, .bzip2, blockSize: 4_096)))
        guard case let .engine(.decoding(error, _, _)) = result.failure else {
            Issue.record("\(String(describing: result.failure))")
            return
        }
        #expect(error == .checksumMismatch)
        // The first block's bytes, and none of the second's.
        var decoder = BZip2BlockDecoder()
        let first = try decoder.decodeBlock(stream.span.bytes, atBit: 32)
        var room = [UInt8](repeating: 0, count: BZip2BlockDecoder.maximumExpandedSize(first.length))
        let firstSize: Int? = room.withUnsafeMutableBytes { output in
            do throws(BytesError) {
                return try unsafe decoder.expand(first, into: output)
            } catch {
                return nil
            }
        }
        #expect(result.bytes.count <= (firstSize ?? 0) && result.bytes[...] == Self.text[..<result.bytes.count])
        await Self.agree(stream, .bzip2, whole: Self.text, "block CRC")
    }

    /// A block larger than its stream's level allows fails (`BZh1` over blocks of 900,000), as decoding in order fails.
    @Test func blocksPastTheLevelFail() async throws {
        var stream = bzip2Compress(Self.text, level: 9)
        stream[3] = 0x31
        let result = try await Self.drained(#require(Self.parallel(stream, .bzip2)))
        guard case let .engine(.decoding(error, _, _)) = result.failure else {
            Issue.record("\(String(describing: result.failure))")
            return
        }
        #expect(error == .invalidValue)
        #expect(result.bytes.isEmpty)
        await Self.agree(stream, .bzip2, whole: Self.text, "level")
    }

    /// Streams cut at many places: both sources fail, or both decode the same (a cut between streams or frames).
    @Test(arguments: fixtures)
    func cutStreams(fixture: Fixture) async {
        let count = fixture.stream.count
        for step in 1..<12 {
            let cut = count * step / 12 + step
            await Self.agree(Array(fixture.stream.prefix(cut)), fixture.format, whole: fixture.expected, "\(fixture.name) cut at \(cut)")
        }
    }

    /// A damaged byte at places through each stream: both sources fail (or, where a byte is ignored, both decode).
    @Test(arguments: fixtures)
    func damagedStreams(fixture: Fixture) async {
        let count = fixture.stream.count
        for step in 1..<12 {
            var damaged = fixture.stream
            let at = count * step / 12
            damaged[at] ^= 0x55
            await Self.agree(damaged, fixture.format, whole: fixture.expected, "\(fixture.name) damaged at \(at)")
        }
    }

    /// A read that fails is the stage's error: at a later unit's start (read by a decoder, by the zstd walk, or by the
    /// bzip2 chain), handed out after every block before it.
    @Test(arguments: fixtures)
    func readFailures(fixture: Fixture) async throws {
        let offsets = Self.unitOffsets(fixture)
        try #require(offsets.count >= 2, "\(fixture.name)")
        // The last match of the false-magic stream is false (no block's): a read failing there isn't the stream's.
        let last = offsets[offsets.count - (fixture.name.contains("false") ? 2 : 1)]
        // Zstandard's first two frames are read when the source is made.
        for offset in [offsets[min(2, offsets.count - 1)], last] {
            let source = try #require(Self.parallel(fixture.stream, fixture.format, failingOffset: offset), "\(fixture.name)")
            let result = await Self.drained(source)
            #expect(result.failure == .read(offset), "\(fixture.name)")
            #expect(result.bytes[...] == fixture.expected[..<result.bytes.count], "\(fixture.name)")
        }
    }

    // MARK: Pools and cancellation

    /// The smallest pools and fewest decoders finish.
    @Test(.timeLimit(.minutes(1)), arguments: fixtures)
    func tinyPoolsFinish(fixture: Fixture) async throws {
        let source = try #require(Self.parallel(fixture.stream, fixture.format, blockSize: 4_096, decoders: 2, extraBuffers: 0))
        let result = await Self.drained(source)
        #expect(result.failure == nil && result.bytes == fixture.expected, "\(fixture.name)")
    }

    /// Cancelling the consumer's task stops the decoders and throws the cancellation failure, every buffer and slot
    /// back.
    @Test(.timeLimit(.minutes(1)), arguments: fixtures)
    func cancellationStopsIt(fixture: Fixture) async throws {
        let source = try #require(Self.parallel(fixture.stream, fixture.format, blockSize: 4_096))
        let failure: TestFailure? = await Task {
            await source.withDecoding { _ in
                do throws(TestFailure) {
                    var taken = 0
                    while let block = try await source.nextBlock() {
                        _ = consume block
                        taken += 1
                        if taken == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                    return nil
                } catch {
                    return error
                }
            }
        }.value
        #expect(failure == .engine(.cancelled), "\(fixture.name)")
        #expect(source.pool.buffersInUse == 0)
        #expect(source.slotsInUse == 0)
    }

    /// A consumer that stops early (it read what it needed) ends the decoders with every buffer and slot back.
    @Test(.timeLimit(.minutes(1)), arguments: fixtures)
    func consumerStoppingEarly(fixture: Fixture) async throws {
        let source = try #require(Self.parallel(fixture.stream, fixture.format, blockSize: 4_096))
        let taken: Int = await source.withDecoding { _ in
            var taken = 0
            while taken < 2, let block = try? await source.nextBlock() {
                _ = consume block
                taken += 1
            }
            return taken
        }
        #expect(taken == 2)
        #expect(source.pool.buffersInUse == 0)
        #expect(source.slotsInUse == 0)
    }
}

/// The sweeps: larger streams, many cuts and damaged bytes, decoder counts.
@Suite(.bulk) struct ParallelStreamSourceBulkTests {
    static let text = SampleBytes.mixed(6_000_000, seed: 45)

    static let fixtures: [ParallelStreamSourceTests.Fixture] = {
        let text = Self.text
        var frames: [UInt8] = []
        var start = 0
        while start < text.count {
            let end = min(text.count, start + 700_000 + start % 300_000)
            frames += (try? compressed(Array(text[start..<end]), .zstd(level: 1))) ?? []
            start = end
        }
        return [
            .init(name: "xz", stream: xzCompressBlocks(text, preset: 3, blockSize: 500_000, check: LZMA_CHECK_CRC64), format: .xz(), expected: text),
            .init(name: "zstd", stream: frames, format: .zstd(), expected: text),
            .init(name: "bzip2", stream: bzip2Compress(text, level: 9), format: .bzip2, expected: text),
        ]
    }()

    @Test(arguments: fixtures)
    func everyDecoderCount(fixture: ParallelStreamSourceTests.Fixture) async throws {
        for decoders in 2...8 {
            for blockSize in [1 << 20, 100_003] {
                let source = try #require(ParallelStreamSourceTests.parallel(fixture.stream, fixture.format, blockSize: blockSize, decoders: decoders))
                let result = await ParallelStreamSourceTests.drained(source)
                #expect(result.failure == nil && result.bytes == fixture.expected, "\(fixture.name) with \(decoders)")
            }
        }
    }

    @Test(arguments: fixtures)
    func manyCutsAndDamagedBytes(fixture: ParallelStreamSourceTests.Fixture) async {
        let count = fixture.stream.count
        for step in 1..<60 {
            let at = count * step / 60 + step % 7
            await ParallelStreamSourceTests.agree(Array(fixture.stream.prefix(at)), fixture.format, whole: fixture.expected, "\(fixture.name) cut at \(at)")
            var damaged = fixture.stream
            damaged[at] ^= 0x10
            await ParallelStreamSourceTests.agree(damaged, fixture.format, whole: fixture.expected, "\(fixture.name) damaged at \(at)")
        }
    }
}
