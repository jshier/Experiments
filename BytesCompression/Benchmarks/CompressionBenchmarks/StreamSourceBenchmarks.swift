import Benchmark
import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTestSupport
import CBZip2
import CLZMA
import Synchronization

// MARK: - Streams decoded in parallel

/// The failure type of the benchmarks' stage.
enum StreamBenchmarkFailure: BlockDecodingFailure {
    case engine(BlockDecodingError)
    init(_ error: BlockDecodingError) { self = .engine(error) }
}

/// A compressed stream in memory, read as a file is (a copy per read).
struct MemoryFileStage: BlockReadingStage {
    typealias Failure = StreamBenchmarkFailure
    let bytes: [UInt8]

    @unsafe
    func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(StreamBenchmarkFailure) {
        // Within the array (the sources read only their stream's range), into the engine's destination.
        bytes.withUnsafeBytes { unsafe destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[offset..<(offset + destination.count)])) }
    }
}

final class StreamSourceFixture: @unchecked Sendable { // Made by one benchmark's setup, read by its iterations.
    let original: [UInt8]
    let compressed: [UInt8]
    let format: DecompressionFormat

    init(original: [UInt8], compressed: [UInt8], format: DecompressionFormat) {
        self.original = original
        self.compressed = compressed
        self.format = format
    }

    /// The source NativeAEA makes for a compressed file: 1 MiB blocks, 8 extra, the consumer holding two; in parallel,
    /// `decoders` decoders.
    func source(parallel: Bool, decoders: Int = allCores) -> any StreamingBlockSource<StreamBenchmarkFailure> {
        let stage = MemoryFileStage(bytes: compressed)
        let file = 0..<compressed.count
        guard parallel else {
            return StreamBlockSource(stage: stage, format: format, file: file, blockSize: 1 << 20, extraBuffers: 8, consumerBuffers: 2)
        }
        return ParallelStreamSource.make(stage: stage, format: format, file: file, blockSize: 1 << 20, decoders: decoders, extraBuffers: 8, consumerBuffers: 2)
    }

    /// Takes every block, as a consumer does; returns the bytes handed out (and their sum, folded, when `checked`).
    func decode(parallel: Bool, decoders: Int = allCores, checked: Bool = false) async -> (count: Int, matches: Bool) {
        let source = source(parallel: parallel, decoders: decoders)
        return await Self.drain(source, original: checked ? original : nil)
    }

    /// Takes every piece of an `.xz` stream as it comes (`UnorderedStreamSource`), as ``decode(parallel:decoders:checked:)`` takes its blocks in order.
    func decodePieces(decoders: Int = allCores, checked: Bool = false) async -> (count: Int, matches: Bool) {
        guard let source = UnorderedStreamSource.make(
            stage: MemoryFileStage(bytes: compressed), format: format, file: 0..<compressed.count, decoders: decoders, budget: 2 << 30, evenIfSlower: true
        ) else { return (0, false) }
        let original = original
        return await source.withDecoding {
            var count = 0
            var matches = true
            while let piece = try? await source.nextPiece() {
                if checked {
                    let bytes = source.bytes(of: piece), expected = original.span.bytes
                    matches = matches && bytes.bytesEqual(expected.extracting(piece.offset..<(piece.offset + piece.count)))
                }
                count += piece.count
                source.release(piece)
            }
            return (count, matches)
        }
    }

    static func drain(_ source: some StreamingBlockSource<StreamBenchmarkFailure>, original: [UInt8]?) async -> (count: Int, matches: Bool) {
        let pool = source.pool
        return await source.withDecoding { _ in
            var count = 0
            var matches = true
            while let block = try? await source.nextBlock() {
                if let original {
                    matches = matches && Self.equal(pool, block.buffer.index, block.rawOffset, block.rawSize, original)
                }
                count += block.rawSize
            }
            return (count, matches)
        }
    }

    /// Whether `count` bytes of buffer `index` are `original`'s at `offset`.
    static func equal(_ pool: BlockBufferPool, _ index: Int, _ offset: Int, _ count: Int, _ original: [UInt8]) -> Bool {
        guard offset + count <= original.count else { return false }
        let bytes = pool.bytes(index, at: 0, count: count)
        return bytes.bytesEqual(original.span.bytes.extracting(offset..<(offset + count)))
    }
}

enum StreamSourceFixtures {
    /// Mixed text and random bytes, `megabytes` MiB.
    static func content(_ megabytes: Int) -> [UInt8] {
        SampleBytes.mixed(megabytes << 20, seed: 51)
    }

    /// liblzma's multithreaded encoder on one thread: `.xz` blocks of `blockSize` bytes (as `xz -T0` writes them).
    static func xzBlocks(_ data: [UInt8], preset: UInt32, blockSize: UInt64) -> [UInt8] {
        var stream = lzma_stream()
        var options = lzma_mt()
        options.threads = 1
        options.block_size = blockSize
        options.preset = preset
        options.check = LZMA_CHECK_CRC64
        precondition(lzma_stream_encoder_mt(&stream, &options) == LZMA_OK)
        defer { lzma_end(&stream) }
        var output = [UInt8](repeating: 0, count: lzma_stream_buffer_bound(data.count))
        let status = data.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { out in
                stream.next_in = input.baseAddress
                stream.avail_in = input.count
                stream.next_out = out.baseAddress
                stream.avail_out = out.count
                return lzma_code(&stream, LZMA_FINISH)
            }
        }
        precondition(status == LZMA_STREAM_END)
        return Array(output[..<(output.count - stream.avail_out)])
    }

    /// Zstandard frames of `frameSize` bytes, as pzstd writes them (without its skippable frames).
    static func zstdFrames(_ data: [UInt8], frameSize: Int) -> [UInt8] {
        var output: [UInt8] = []
        var start = 0
        while start < data.count {
            let end = min(data.count, start + frameSize)
            var compressor = try! Compressor(for: .zstd(level: 3))
            var frame = [UInt8](repeating: 0, count: (end - start) * 2 + 4096)
            let count = try! frame.withOutputRawSpan { span throws(BytesError) -> Int in
                try compressor.compressAll(data.span.bytes.extracting(start..<end), into: &span)
                return span.byteCount
            }
            output += frame[..<count]
            start = end
        }
        return output
    }

    static func fixture(_ format: String, megabytes: Int) -> StreamSourceFixture {
        let original = content(megabytes)
        switch format {
        // Units small enough that both sizes have one for every decoder (decoders, each with its buffers, are what
        // allocates: the counts are flat only at equal decoder counts).
        case "xz": return StreamSourceFixture(original: original, compressed: xzBlocks(original, preset: 3, blockSize: 512 << 10), format: .xz())
        case "zstd": return StreamSourceFixture(original: original, compressed: zstdFrames(original, frameSize: 512 << 10), format: .zstd())
        // `lz4 -B5`: one frame of independent 256 KiB blocks with a content checksum, decoded in runs of two blocks.
        case "lz4":
            let compressed = StreamedFormatFixtures.lz4Frame(original, ["-B5"], key: "stream-source-mixed51-\(megabytes)MiB")
            return StreamSourceFixture(original: original, compressed: compressed, format: .lz4Frame)
        // `lz4`'s default from 1.12 on: one frame of 256 KiB blocks that refer to the one before, with a content checksum.
        // Decoded in order, its reading and hashing on tasks beside it (`HashedLZ4Source`).
        case "lz4 linked":
            let compressed = StreamedFormatFixtures.lz4Frame(original, ["-B5", "-BD", "--single-thread"], key: "stream-source-mixed51-\(megabytes)MiB")
            return StreamSourceFixture(original: original, compressed: compressed, format: .lz4Frame)
        // A streaming writer's shape: 4 KiB blocks in a frame whose header says 4 MiB (`lz4 -B4096`'s blocks, its
        // header's block size made 4 MiB and its checksum byte to match), decoded in runs of 4 MiB by what each block
        // can decode to, not one block a run by the header's maximum.
        case "lz4 4 KiB blocks":
            var compressed = StreamedFormatFixtures.lz4Frame(original, ["-B4096"], key: "stream-source-mixed51-\(megabytes)MiB")
            precondition(compressed[4] & 0x0C == 0x04, "a 2-byte descriptor")
            compressed[5] = 0x70
            compressed[6] = UInt8(truncatingIfNeeded: XXHash32.hash(compressed.span.bytes.extracting(4..<6)) >> 8)
            return StreamSourceFixture(original: original, compressed: compressed, format: .lz4Frame)
        default: return StreamSourceFixture(original: original, compressed: BZip2Fixtures.compress(original, level: 9), format: .bzip2)
        }
    }

    /// The formats benchmarked: `.lz4` where Homebrew's (or the distribution's) `lz4` makes the fixture.
    static var formats: [String] {
        ["xz", "zstd", "bzip2"] + (ExternalTool.locate("lz4") != nil ? ["lz4"] : [])
    }
}

/// One compressed stream into NativeAEA's 1 MiB blocks: multi-block `.xz` (`-3`, 512 KiB blocks: `xz -T0`'s shape at
/// a smaller size), Zstandard in 512 KiB frames (pzstd's shape), `bzip2 -9` (one stream, its blocks found by scanning),
/// and `lz4 -B5` (one frame of 256 KiB blocks), each decoded in parallel (`ParallelStreamSource`, every core) and in
/// order (`StreamBlockSource`), at 8 and 32 MiB, and at the smallest size each decodes in parallel through `make`
/// (``StreamSourceFixtures/smallMegabytes(_:)``: a few units, where decoders a stream doesn't need showed); and, at
/// 32 MiB, `.lz4` of 4 KiB blocks in a frame of 4 MiB ones, and at both of 256 KiB blocks that refer to the one before. Setup checks every block against the input.
func registerStreamSourceBenchmarks() {
    let small = ExternalTool.locate("lz4") != nil ? [("lz4 4 KiB blocks", [32]), ("lz4 linked", [8, 32])] : []
    for (format, sizes) in StreamSourceFixtures.formats.map({ ($0, [StreamSourceFixtures.smallMegabytes($0), 8, 32]) }) + small {
        for megabytes in sizes {
            let fixture = Lazy { StreamSourceFixtures.fixture(format, megabytes: megabytes) }
            for parallel in [true, false] {
                let name = "Stream source \(format) \(megabytes) MiB: \(parallel ? "parallel" : "in order")"
                Benchmark(name, configuration: StreamSourceFixtures.timing(megabytes: megabytes)) { (benchmark: Benchmark) async in
                    let fixture = fixture.value
                    for _ in benchmark.scaledIterations {
                        await blackHole(fixture.decode(parallel: parallel))
                    }
                } setup: {
                    let fixture = fixture.value
                    if parallel {
                        precondition(!(fixture.source(parallel: true) is StreamBlockSource<MemoryFileStage>), "\(name): not decoded in parallel")
                    }
                    let (count, matches) = await fixture.decode(parallel: parallel, checked: true)
                    precondition(count == fixture.original.count && matches, "\(name): wrong result")
                }
            }
        }
    }
}

/// The same `.xz` stream's blocks handed out as they're decoded, in no order (`UnorderedStreamSource`), beside `Stream source xz 32 MiB`'s two rows. (What it's for is blocks of
/// 24 to 192 MiB and a file to write them to: RESULTS.md, 2027-01-01.)
func registerUnorderedSourceBenchmarks() {
    let fixture = Lazy { StreamSourceFixtures.fixture("xz", megabytes: 32) }
    Benchmark("Stream source xz 32 MiB: pieces", configuration: StreamSourceFixtures.timing(megabytes: 32)) { (benchmark: Benchmark) async in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations {
            await blackHole(fixture.decodePieces())
        }
    } setup: {
        let fixture = fixture.value
        let (count, matches) = await fixture.decodePieces(checked: true)
        precondition(count == fixture.original.count && matches, "pieces: wrong result")
    }
    // As the sources in order: the same mallocs for 16 blocks as for 64, a piece each, so none for a piece or a block.
    let decoders = 10
    for megabytes in [8, 32] {
        let fixture = Lazy { StreamSourceFixtures.fixture("xz", megabytes: megabytes) }
        Benchmark("Allocations:Stream_xz_pieces_\(megabytes)MiB", configuration: StreamSourceFixtures.allocations) { (benchmark: Benchmark) async in
            let fixture = fixture.value
            for _ in benchmark.scaledIterations {
                await blackHole(fixture.decodePieces(decoders: decoders))
            }
        } setup: {
            let fixture = fixture.value
            let (count, matches) = await fixture.decodePieces(decoders: decoders, checked: true)
            precondition(count == fixture.original.count && matches, "pieces: wrong result")
        }
    }
}

/// The parallel sources' mallocs, flat in the stream's size (nothing per unit or block): thresholds in `Thresholds/`
/// (the same count at 8 and 32 MiB, within a few for the task runtime). Ten decoders on every Mac, not one per core: each
/// decoder's buffers and state are mallocs, so the count followed the core count (thresholds made on a 10-core M1 Max
/// failed on the 32-core M3 Ultra, ~136 against ~300; 2026-12-05).
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:Stream_.*'
func registerStreamSourceAllocationBenchmarks() {
    let decoders = 10
    for format in StreamSourceFixtures.formats {
        for megabytes in [8, 32] {
            let fixture = Lazy { StreamSourceFixtures.fixture(format, megabytes: megabytes) }
            let name = "Allocations:Stream_\(format)_parallel_\(megabytes)MiB"
            Benchmark(name, configuration: StreamSourceFixtures.allocations) { (benchmark: Benchmark) async in
                let fixture = fixture.value
                for _ in benchmark.scaledIterations {
                    await blackHole(fixture.decode(parallel: true, decoders: decoders))
                }
            } setup: {
                let fixture = fixture.value
                let (count, matches) = await fixture.decode(parallel: true, decoders: decoders, checked: true)
                precondition(count == fixture.original.count && matches, "\(name): wrong result")
            }
        }
    }
    // Linked blocks: three tasks, whatever the cores and the size.
    if ExternalTool.locate("lz4") != nil {
        for megabytes in [8, 32] {
            let fixture = Lazy { StreamSourceFixtures.fixture("lz4 linked", megabytes: megabytes) }
            let name = "Allocations:Stream_lz4_linked_\(megabytes)MiB"
            Benchmark(name, configuration: StreamSourceFixtures.allocations) { (benchmark: Benchmark) async in
                let fixture = fixture.value
                for _ in benchmark.scaledIterations {
                    await blackHole(fixture.decode(parallel: true, decoders: decoders))
                }
            } setup: {
                let fixture = fixture.value
                precondition(!(fixture.source(parallel: true) is StreamBlockSource<MemoryFileStage>), "\(name): decoded on one task")
                let (count, matches) = await fixture.decode(parallel: true, decoders: decoders, checked: true)
                precondition(count == fixture.original.count && matches, "\(name): wrong result")
            }
        }
    }
    // Streams of a few units (2–5) with every core asked for, as NativeAEA asks: a decoder starts per unit queued, so
    // the count follows the units on any Mac of 5 cores or more (before, each decoder not needed was ~6 mallocs:
    // RESULTS.md, "#4 second pass").
    for format in StreamSourceFixtures.formats where format != "xz" {
        let megabytes = StreamSourceFixtures.smallMegabytes(format)
        let fixture = Lazy { StreamSourceFixtures.fixture(format, megabytes: megabytes) }
        let name = "Allocations:Stream_\(format)_parallel_\(megabytes)MiB"
        Benchmark(name, configuration: StreamSourceFixtures.allocations) { (benchmark: Benchmark) async in
            let fixture = fixture.value
            for _ in benchmark.scaledIterations {
                await blackHole(fixture.decode(parallel: true))
            }
        } setup: {
            let fixture = fixture.value
            // In parallel, not `make`'s fallback for a stream it won't split (a smaller fixture would measure that).
            precondition(fixture.source(parallel: true) is ParallelStreamSource<MemoryFileStage>, "\(name): not decoded in parallel")
            let (count, matches) = await fixture.decode(parallel: true, checked: true)
            precondition(count == fixture.original.count && matches, "\(name): wrong result")
        }
    }
}

extension StreamSourceFixtures {
    /// 8 MiB rows take 5–150 ms, 32 MiB ones 20–600 ms: as many samples as fit in a second, at most 20. System calls and
    /// context switches: every thread's, the reads and the hand-offs between units.
    /// The small rows (``smallMegabytes(_:)``) take 0.2–4 ms in parallel and up to about 11 ms in order (bzip2's 4 MiB):
    /// up to 100 samples.
    static func timing(megabytes: Int) -> Benchmark.Configuration {
        .init(
            metrics: [.wallClock, .instructions, .cycles, .throughput, .cpuTotal, .syscalls, .contextSwitches],
            warmupIterations: 0,
            scalingFactor: .one,
            maxDuration: .seconds(1),
            maxIterations: megabytes > 8 ? 5 : megabytes > 4 ? 20 : 100
        )
    }

    /// The smallest stream of the format that `make` decodes in parallel, in MiB of content: 1 (2 units: `.xz` blocks,
    /// Zstandard frames, `.lz4` runs), or 4 for bzip2 (`make` scans only files of 1 MiB or more: 4 MiB is 1.3 MB, 5 blocks).
    static func smallMegabytes(_ format: String) -> Int {
        format == "bzip2" ? 4 : 1
    }

    /// Mallocs per decode (counted in every thread): the thresholds come from `benchmark thresholds update`. Within 6:
    /// decoders make their state on their first unit, so the count depends on how many of the 10 took one. (It was 16,
    /// which would have passed the regressions found on 2026-12-21.)
    static var allocations: Benchmark.Configuration {
        .init(
            metrics: [.mallocCountTotal], warmupIterations: 1, maxIterations: 5,
            thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 6])]
        )
    }
}
