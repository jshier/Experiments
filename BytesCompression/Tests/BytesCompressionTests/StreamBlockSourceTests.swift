import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

/// One compressed stream decoded in order into a pool's blocks (`StreamBlockSource`): what NativeAEA's cpio and tar
/// walkers read from a `.cpgz` or `.tar.gz`. Every block but the last is full; the bytes are the stream's; failures,
/// reads, and cancellation end it with every buffer back.
@Suite struct StreamBlockSourceTests {
    /// Several of the decoder's 1 MiB chunks, so chunk ends fall inside blocks.
    static let text = SampleBytes.mixed(3_000_000, seed: 21)

    /// A source over `stream` (all of it the stage's input).
    static func source(_ stream: [UInt8], _ format: DecompressionFormat, blockSize: Int, failingOffset: Int = -1) -> StreamBlockSource<MemoryStage> {
        StreamBlockSource(
            stage: MemoryStage(bytes: stream, blocks: [], failingOffset: failingOffset), format: format, file: 0..<stream.count,
            blockSize: blockSize, extraBuffers: 2
        )
    }

    /// gzip (one member, and two: the second continues the stream), Zstandard, and bzip2, at block sizes that do and
    /// don't divide the output: the bytes come back whole, in full blocks but the last, and the compressed bytes are
    /// all counted.
    @Test(arguments: [50_000, 65_536, 300_000, 1 << 20])
    func decodesStreamsIntoFullBlocks(blockSize: Int) async throws {
        let half = Self.text.count / 2
        let gzip = try compressed(Self.text, .deflate(.gzip, level: 6))
        let members = try compressed(Array(Self.text[..<half]), .deflate(.gzip, level: 1))
            + compressed(Array(Self.text[half...]), .deflate(.gzip, level: 9))
        let zstd = try compressed(Self.text, .zstd(level: 3))
        let bzip2 = bzip2Compress(Self.text, level: 9)
        for (name, stream, format) in [
            ("gzip", gzip, DecompressionFormat.deflate(.gzip)), ("gzip members", members, .deflate(.gzip)), ("zstd", zstd, .zstd()),
            ("bzip2", bzip2, .bzip2),
        ] {
            let source = Self.source(stream, format, blockSize: blockSize)
            let pool = source.pool
            var sizes: [Int] = []
            let joined: [UInt8] = await source.withDecoding { _ in
                do throws(TestFailure) {
                    var joined: [UInt8] = []
                    while let block = try await source.nextBlock() {
                        #expect(block.rawOffset == joined.count, "\(name)")
                        sizes.append(block.rawSize)
                        let bytes = pool.bytes(block.buffer.index, at: 0, count: block.rawSize)
                        joined.append(copying: bytes)
                    }
                    return joined
                } catch {
                    Issue.record("\(name): \(error)")
                    return []
                }
            }
            #expect(joined == Self.text, "\(name)")
            #expect(sizes.dropLast().allSatisfy { $0 == blockSize }, "\(name): \(sizes)")
            #expect(source.consumedInput.load(ordering: .relaxed) == stream.count, "\(name)")
            #expect(source.pool.buffersInUse == 0, "\(name)")
        }
    }

    /// An empty stream (a gzip member of nothing) has no blocks.
    @Test func emptyStreamHasNoBlocks() async throws {
        let stream = try compressed([], .deflate(.gzip, level: 6))
        #expect(try await drain(Self.source(stream, .deflate(.gzip), blockSize: 4_096)).isEmpty)
    }

    /// A stream that doesn't decode fails as the stream's (naming the block it was filling), a read that fails is the
    /// stage's error, and a stream cut short fails; every buffer comes back.
    @Test func failuresReachTheConsumer() async throws {
        var damaged = try compressed(Self.text, .deflate(.gzip, level: 6))
        damaged[damaged.count / 2] ^= 0xFF
        damaged[damaged.count / 2 + 1] ^= 0xFF
        let corrupt = Self.source(damaged, .deflate(.gzip), blockSize: 50_000)
        await #expect {
            _ = try await drain(corrupt)
        } throws: { error in
            guard case let .engine(.decoding(_, _, kind)) = error as? TestFailure else { return false }
            return kind == .stream
        }
        #expect(corrupt.pool.buffersInUse == 0)

        let stream = try compressed(Self.text, .zstd(level: 3))
        let unreadable = Self.source(stream, .zstd(), blockSize: 50_000, failingOffset: 0)
        await #expect(throws: TestFailure.read(0)) { _ = try await drain(unreadable) }
        #expect(unreadable.pool.buffersInUse == 0)

        let cut = Array(stream.prefix(stream.count - 10))
        let short = Self.source(cut, .zstd(), blockSize: 50_000)
        await #expect(throws: TestFailure.self) { _ = try await drain(short) }
        #expect(short.pool.buffersInUse == 0)
    }

    /// Cancelling the consumer's task stops the decoding and throws the cancellation failure, with every buffer back.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancellationStopsIt() async throws {
        let big = SampleBytes.mixed(4_000_000, seed: 22)
        let source = try Self.source(compressed(big, .deflate(.gzip, level: 1)), .deflate(.gzip), blockSize: 65_536)
        let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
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
        #expect(failure == .engine(.cancelled))
        #expect(source.pool.buffersInUse == 0)
    }
}
