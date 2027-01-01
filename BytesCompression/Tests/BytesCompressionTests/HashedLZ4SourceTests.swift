import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

/// `.lz4` files of linked blocks decoded with their content checksums on a task of their own (`HashedLZ4Source`), against
/// `StreamBlockSource` decoding the same files on one task: the same bytes, blocks, and failures.
@Suite(.ownThreads(timeLimit: .minutes(1)), .enabled(if: ParallelStreamSourceTests.lz4Available, "lz4 isn't installed"))
struct HashedLZ4SourceTests {
    typealias Sources = ParallelStreamSourceTests

    static let text = Sources.text

    static func linked(_ data: [UInt8], _ options: [String] = []) -> [UInt8] {
        Sources.lz4(data, ["-BD", "--single-thread"] + options)
    }

    static func hashed(
        _ stream: [UInt8], blockSize: Int = 65536, extraBuffers: Int = 2, carryCapacity: Int = 0, inputCapacity: Int? = nil, failingOffset: Int = -1
    ) -> HashedLZ4Source<MemoryStage>? {
        HashedLZ4Source(
            stage: Sources.stage(stream, failingOffset: failingOffset), file: 0..<stream.count, blockSize: blockSize, decoders: 2, extraBuffers: extraBuffers,
            carryCapacity: carryCapacity, minimumSize: 0, inputCapacity: inputCapacity
        )
    }

    /// Frames of every kind one after the other (the first of linked blocks, with a checksum), and what they decode to.
    static let concatenated: (stream: [UInt8], expected: [UInt8]) = {
        let text = Self.text
        var stream: [UInt8] = []
        var start = 0
        func add(_ count: Int, _ frame: ([UInt8]) -> [UInt8]) {
            stream += frame(Array(text[start..<(start + count)]))
            start += count
        }
        add(200_000) { linked($0, ["-B4", "--content-size"]) }
        // A legacy frame after one that states its size (which isn't the legacy frame's).
        add(210_000) { Sources.lz4($0, ["-l"]) }
        add(150_000) { linked($0, ["-B4", "--no-frame-crc"]) }
        add(0) { linked($0, ["-B4"]) }
        stream += Sources.skippable(77)
        add(65536) { linked($0, ["-B5", "-BX", "-9"]) }
        add(100_001) { Sources.lz4($0, ["-B4", "-BI"]) }
        for size in 0..<40 { add(size) { linked($0, ["-B4"]) } }
        add(130_000) { linked($0, ["-B6"]) }
        return (stream, Array(text[..<start]))
    }()

    /// Both sources on `stream`: the same bytes in the same blocks, or the same error with a prefix of `whole` handed out.
    static func agree(_ stream: [UInt8], whole: [UInt8], blockSize: Int, inputCapacity: Int? = nil, _ name: String) async {
        let reference = await Sources.drained(Sources.serial(stream, .lz4Frame, blockSize: blockSize))
        guard let source = hashed(stream, blockSize: blockSize, inputCapacity: inputCapacity) else {
            Issue.record("\(name): not decoded so")
            return
        }
        let result = await Sources.drained(source)
        switch (result.failure, reference.failure) {
        case (nil, nil):
            #expect(result.bytes == reference.bytes && result.sizes == reference.sizes, "\(name)")
            #expect(source.consumedInput.load(ordering: .relaxed) == stream.count, "\(name)")
        case let (.engine(.decoding(found, _, .stream)), .engine(.decoding(expected, _, .stream))):
            #expect(found == expected, "\(name)")
            #expect(result.bytes.count <= whole.count && result.bytes == Array(whole[..<result.bytes.count]), "\(name): not a prefix")
            #expect(result.sizes.allSatisfy { $0 == blockSize }, "\(name)")
        default:
            Issue.record("\(name): \(String(describing: result.failure)) against \(String(describing: reference.failure))")
        }
    }

    /// Every kind of frame, at block sizes under the history, dividing the frames' blocks, and larger, read at once and in
    /// pieces that end anywhere.
    @Test(arguments: [1000, 4096, 65536, 100_000, 300_000, 1 << 20])
    func decodesLikeTheStream(blockSize: Int) async {
        let text = Self.text
        var cases = [("concatenated", Self.concatenated.stream, Self.concatenated.expected)]
        for options in [["-B4"], ["-B5", "-9"], ["-B4", "-BX", "--content-size"], ["-B6"], ["-B7"]] {
            cases.append((options.joined(separator: " "), Self.linked(text, options), text))
        }
        // Stored blocks, which matches in later ones reach.
        let random = SampleBytes.random(150_000, seed: 9)
        let mixed = Array(text[..<70000]) + random + Array(random[100_000...]) + Array(text[..<70000])
        cases.append(("stored blocks", Self.linked(mixed, ["-B4"]), mixed))
        for (name, stream, expected) in cases {
            for inputCapacity in [nil, 4099, 100_003] {
                await Self.agree(stream, whole: expected, blockSize: blockSize, inputCapacity: inputCapacity, "\(name), read by \(inputCapacity ?? 0)")
            }
        }
        let result = await Sources.drained(Self.hashed(Self.concatenated.stream, blockSize: blockSize)!)
        #expect(result.failure == nil && result.bytes == Self.concatenated.expected, "\(String(describing: result.failure))")
    }

    /// Cut at every byte of two small frames, and at places through the concatenation: the same error, or the same bytes.
    @Test func cutStreams() async {
        let data = Array(Self.text[..<300])
        let small = Self.linked(data, ["-B4", "--content-size", "-BX"]) + Self.linked(data, ["-B4"])
        for cut in 19..<small.count {
            await Self.agree(Array(small[..<cut]), whole: data + data, blockSize: 100, inputCapacity: cut % 3 == 0 ? 7 : nil, "small, cut at \(cut)")
        }
        let (stream, expected) = Self.concatenated
        for step in 1..<24 {
            let cut = stream.count * step / 24 + step
            await Self.agree(Array(stream[..<cut]), whole: expected, blockSize: 4096, "cut at \(cut)")
        }
        // Bytes after the last frame that aren't one.
        for extra in 1...5 {
            await Self.agree(small + [UInt8](repeating: 0x55, count: extra), whole: data + data, blockSize: 100, "\(extra) bytes after")
        }
    }

    /// Every byte of a small stream damaged: what the stream's decoder says, or the same bytes.
    @Test func damagedStreams() async {
        let data = Array(Self.text[..<260])
        let stream = Self.linked(data, ["-B4"]) + Self.linked(data, ["-B4", "--content-size"])
        // (0x01 and 0x10 make lengths one more or less: a frame that states its size then has both that and its checksum wrong.)
        for change: UInt8 in [0x41, 0x01, 0x10] {
            for index in 19..<stream.count {
                var damaged = stream
                damaged[index] ^= change
                let reference = await Sources.drained(Sources.serial(damaged, .lz4Frame, blockSize: 64))
                let result = await Sources.drained(Self.hashed(damaged, blockSize: 64)!)
                #expect((result.failure == nil) == (reference.failure == nil), "\(index)")
                if result.failure == nil { #expect(result.bytes == reference.bytes, "\(index)") }
                if case let .engine(.decoding(found, _, _)) = result.failure, case let .engine(.decoding(expected, _, _)) = reference.failure {
                    #expect(found == expected, "\(index)")
                }
            }
        }
    }

    /// A content checksum that's wrong fails the stream wherever its frame ends: inside a block, exactly at one's end (the
    /// checksum read with the block's last bytes, or after them), at the stream's end or before another frame. The block it
    /// ends in isn't handed out, the ones before it are.
    @Test func damagedChecksums() async {
        let blockSize = 65536
        for (count, name) in [(3 * blockSize, "at a block's end"), (3 * blockSize + 100, "inside a block"), (100, "in the first")] {
            let data = Array(Self.text[..<count])
            var frame = Self.linked(data, ["-B4"])
            frame[frame.count - 2] ^= 0x10
            for following in [[], Self.linked(data, ["-B4"])] {
                // With the checksum in the same read as what's before it, and in the next.
                for inputCapacity in [nil, frame.count - 4] {
                    let result = await Sources.drained(Self.hashed(frame + following, blockSize: blockSize, inputCapacity: inputCapacity)!)
                    guard case .engine(.decoding(.checksumMismatch, _, .stream)) = result.failure else {
                        Issue.record("\(name): \(String(describing: result.failure))")
                        continue
                    }
                    #expect(result.bytes == Array(data[..<result.bytes.count]), "\(name)")
                    #expect(result.sizes.count == count / blockSize || (count % blockSize == 0 && result.sizes.count == count / blockSize - 1), "\(name)")
                }
            }
        }
    }

    /// Thousands of small frames, many in each block: every one's checksum compared (the last one's damaged, once).
    @Test func smallFrames() async {
        let pieces = (0..<20).map { Array(Self.text[($0 * 50)..<($0 * 51)]) }
        let frames = pieces.map { Self.linked($0, ["-B4"]) }
        var stream: [UInt8] = [], expected: [UInt8] = []
        for index in 0..<3000 {
            stream += frames[index % 20]
            expected += pieces[index % 20]
        }
        let result = await Sources.drained(Self.hashed(stream, blockSize: 4096)!)
        #expect(result.failure == nil && result.bytes == expected, "\(String(describing: result.failure))")
        stream[stream.count - 1] ^= 1
        await Self.agree(stream, whole: expected, blockSize: 4096, "the last damaged")
    }

    /// The fewest buffers, a trickling consumer, and a carry region larger than the history.
    @Test(arguments: [0, 100_000]) func fewestBuffers(carryCapacity: Int) async {
        let (stream, expected) = Self.concatenated
        for blockSize in [9999, 65536] {
            let source = Self.hashed(stream, blockSize: blockSize, extraBuffers: 0, carryCapacity: carryCapacity)!
            #expect(source.pool.carryCapacity == max(carryCapacity, 65536))
            let result = await Sources.drained(source, yieldsPerBlock: 4)
            #expect(result.failure == nil && result.bytes == expected, "\(blockSize): \(String(describing: result.failure))")
        }
    }

    /// The consumer writing over the room before each block it's handed (what it carries into it): the history is the
    /// decoder's own copy by then.
    @Test func carriedInto() async {
        let source = Self.hashed(Self.concatenated.stream, blockSize: 70000, extraBuffers: 0)!
        let pool = source.pool
        var bytes: [UInt8] = []
        let failure: TestFailure? = await source.withDecoding { _ in
            do throws(TestFailure) {
                while let block = try await source.nextBlock() {
                    pool.withMutableBytes(block.buffer.index, at: -65536, count: 65536) { room in
                        for index in 0..<65536 { room.storeBytes(of: 0xEE, toByteOffset: index, as: UInt8.self) }
                    }
                    bytes.append(copying: pool.bytes(block.buffer.index, at: 0, count: block.rawSize))
                }
                return nil
            } catch {
                return error
            }
        }
        #expect(failure == nil && bytes == Self.concatenated.expected)
    }

    /// Cancelled after each of the first blocks, and before any: the cancellation, and every buffer back.
    @Test func cancelling() async {
        for stopAfter in [0, 1, 5, 40] {
            let source = Self.hashed(Self.concatenated.stream, blockSize: 3000, extraBuffers: 0)!
            let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
                await source.withDecoding { _ in
                    do throws(TestFailure) {
                        var taken = 0
                        if stopAfter == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                        while let block = try await source.nextBlock() {
                            _ = consume block
                            taken += 1
                            if taken == stopAfter { withUnsafeCurrentTask { $0?.cancel() } }
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
            }.value
            #expect(failure == .engine(.cancelled), "after \(stopAfter)")
            #expect(source.pool.buffersInUse == 0)
        }
    }

    /// A consumer that stops early, and a read that fails: every buffer back.
    @Test func stoppingAndFailing() async {
        let stream = Self.concatenated.stream
        let source = Self.hashed(stream, blockSize: 3000)!
        await source.withDecoding { _ in _ = try? await source.nextBlock() }
        #expect(source.pool.buffersInUse == 0)
        let result = await Sources.drained(Self.hashed(stream, blockSize: 3000, inputCapacity: 1000, failingOffset: 50_000)!)
        #expect(result.failure != nil)
        #expect(result.bytes == Array(Self.concatenated.expected[..<result.bytes.count]))
    }

    /// When it's chosen: linked blocks with a checksum, a file of some size, two tasks to use.
    @Test func chosen() {
        // Incompressible, so the file is as large as its content.
        let data = SampleBytes.random(600_000, seed: 3)
        func make(_ stream: [UInt8], decoders: Int = 4) -> any StreamingBlockSource<TestFailure> {
            ParallelStreamSource.make(stage: Sources.stage(stream), format: .lz4Frame, file: 0..<stream.count, blockSize: 65536, decoders: decoders, extraBuffers: 2)
        }
        #expect(make(Self.linked(data)) is HashedLZ4Source<MemoryStage>)
        #expect(make(Self.linked(data), decoders: 1) is StreamBlockSource<MemoryStage>)
        #expect(make(Self.linked(data, ["--no-frame-crc"])) is StreamBlockSource<MemoryStage>)
        #expect(make(Self.linked(Array(data[..<500_000]))) is StreamBlockSource<MemoryStage>)
        // One independent block: nothing to decode beside it.
        #expect(make(Sources.lz4(data, ["-B7", "-BI"])) is HashedLZ4Source<MemoryStage>)
        #expect(make(Sources.lz4(data, ["-B4", "-BI"])) is ParallelStreamSource<MemoryStage>)
    }
}
