import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import CLZMA
import Synchronization
import Testing

/// `.xz` blocks and lzip members decoded by several tasks and handed out in no order (`UnorderedStreamSource`): the stream's bytes, each once; the failure that decoding in
/// order reports; every buffer back, however it ends.
@Suite(.ownThreads(timeLimit: .minutes(3))) struct UnorderedStreamSourceTests {
    typealias Source = UnorderedStreamSource<MemoryStage>
    typealias Fixture = ParallelStreamSourceTests.Fixture

    static let fixtures = ParallelStreamSourceTests.fixtures.filter { $0.name.hasPrefix("xz") || $0.name.hasPrefix("lzip") }

    static func source(
        _ stream: [UInt8], _ format: DecompressionFormat, decoders: Int = 4, piece: Int = 65_536, blockSize: Int = 65_536, read: Int = 70_000, budget: Int = 1 << 30, failingOffset: Int = -1,
        evenIfSlower: Bool = true, beforePiece: (@Sendable (Int, Int) async -> Void)? = nil
    ) -> Source? {
        var sizes = Source.Sizes()
        sizes.piece = piece
        sizes.read = read
        return Source.make(
            stage: ParallelStreamSourceTests.stage(stream, failingOffset: failingOffset), format: format, file: 0..<stream.count, decoders: decoders, budget: budget, blockSize: blockSize,
            evenIfSlower: evenIfSlower, sizes: sizes, beforePiece: beforePiece
        )
    }

    /// Takes every piece, puts it in its place, and checks that none overlap and that every buffer comes back. `nil` bytes where it failed.
    static func drained(_ source: Source) async -> Result<[UInt8], TestFailure> {
        var bytes = [UInt8](repeating: 0, count: source.size), given = [Bool](repeating: false, count: source.size)
        var total = 0
        let failure: TestFailure? = await source.withDecoding {
            do throws(TestFailure) {
                while let piece = try await source.nextPiece() {
                    #expect(piece.count > 0 && !given[piece.offset..<(piece.offset + piece.count)].contains(true), "\(piece.offset)")
                    for index in 0..<piece.count { given[piece.offset + index] = true }
                    bytes.replaceSubrange(piece.offset..<(piece.offset + piece.count), with: [UInt8](copying: source.bytes(of: piece)))
                    total += piece.count
                    source.release(piece)
                }
                return nil
            } catch {
                return error
            }
        }
        #expect(source.buffersInUse == 0)
        #expect(source.peakBuffersInUse <= source.decoderCount + max(2, source.decoderCount / 8))
        #expect(source.bytesTaken == total)
        if let failure { return .failure(failure) }
        #expect(total == source.size)
        return .success(bytes)
    }

    /// Takes every piece and only counts its bytes: for streams of megabytes.
    static func counted(_ source: Source) async -> Result<Int, TestFailure> {
        await source.withDecoding {
            var count = 0
            do throws(TestFailure) {
                while let piece = try await source.nextPiece() {
                    count += piece.count
                    source.release(piece)
                }
                return .success(count)
            } catch {
                return .failure(error)
            }
        }
    }

    /// Every count of decoders, pieces smaller and larger than units, reads that cut chunks.
    @Test(arguments: fixtures, [2, 3, 8, 40]) func decodesEverything(fixture: Fixture, decoders: Int) async throws {
        for piece in [1_000, 65_536, 1 << 20] {
            let source = try #require(Self.source(fixture.stream, fixture.format, decoders: decoders, piece: piece))
            #expect(source.size == fixture.expected.count)
            #expect(await Self.drained(source) == .success(fixture.expected), "\(piece)")
        }
    }

    /// Chosen only for several units, with room for two decoders.
    @Test func chooses() {
        let fixture = Self.fixtures[0]
        let one = xzCompress(fixture.expected, preset: 1)
        #expect(Self.source(one, .xz()) == nil)
        #expect(Self.source(fixture.stream, .xz(), decoders: 1) == nil)
        #expect(Self.source(Array(fixture.stream.dropLast()), .xz()) == nil)
        #expect(Self.source(fixture.stream, .zstd()) == nil)
        #expect(Self.source(fixture.stream + [1, 2, 3, 4], .xz()) == nil)
        // A decoder takes its block's 100,000 bytes (in multiples of 64) and its read buffer, and it and two more a piece each.
        let each = 100_032 + 70_000 + 65_536, spare = 2 * 65_536
        #expect(Self.source(fixture.stream, .xz(), budget: 2 * each + spare - 1) == nil)
        #expect(Self.source(fixture.stream, .xz(), budget: 2 * each + spare)?.decoderCount == 2)
        #expect(Self.source(fixture.stream, .xz(), budget: 4 * each + spare - 1)?.decoderCount == 3)
        #expect(Self.source(fixture.stream, .xz(), decoders: 100)?.decoderCount == 12)
        // Blocks of 100,000 bytes start pieces of 50,000, and of 25,000, not of 65,536: in order then, if each of four decoders (and two slots more) can hold one.
        for (piece, budget, isChosen) in [(50_000, 1 << 30, true), (25_000, 1 << 30, true), (65_536, 1 << 30, false), (200_000, 1 << 30, false), (30_000, 600_000, false), (30_000, 599_999, true)] {
            let source = Self.source(fixture.stream, .xz(), piece: piece, budget: budget, evenIfSlower: false)
            #expect((source != nil) == isChosen, "\(piece), \(budget)")
        }
    }

    /// What decoding in order reports, whichever fails first: of units damaged, the first in the file; here each is, and every two.
    @Test(arguments: fixtures) func damagedUnits(fixture: Fixture) async throws {
        let offsets = ParallelStreamSourceTests.unitOffsets(fixture)
        // (A unit of the file's last bytes that holds nothing has nothing to damage here.)
        let damagedAt = offsets.map { $0 + 200 }.filter { $0 < fixture.stream.count }
        for (index, first) in damagedAt.enumerated() {
            for second in [nil] + damagedAt[(index + 1)...].map(Optional.some) {
                var damaged = fixture.stream
                damaged[first] ^= 0x55
                if let second { damaged[second] ^= 0x55 }
                let source = try #require(Self.source(damaged, fixture.format))
                let result = await Self.drained(source)
                let serial = ParallelStreamSourceTests.parallel(damaged, fixture.format)
                let inOrder = try await ParallelStreamSourceTests.drained(#require(serial))
                if fixture.format == .lzip {
                    // (Which decoding in order then decides: `CompressedFile`.)
                    #expect(result.isFailure == (inOrder.failure != nil), "\(first), \(second ?? -1)")
                } else {
                    #expect(result == inOrder.failure.map(Result.failure) ?? .success(inOrder.bytes), "\(first), \(second ?? -1)")
                }
            }
        }
    }

    /// Units that decode to more or less than the index says, and end before or after it says.
    @Test func wrongTrailers() async throws {
        let (stream, members, _) = ParallelStreamSourceTests.lzipMembers([150_000, 100_000, 120_000])
        func setting(_ size: Int, at offset: Int) -> [UInt8] {
            var copy = stream
            copy.replaceSubrange((stream.count - 20 + offset)..<(stream.count - 12 + offset), with: little(size, 8))
            return copy
        }
        // A data size one more, one less, and none; a member size that spans two; trailing bytes that look like a trailer.
        let last = members[2].count
        for (name, changed) in [
            ("more", setting(120_001, at: 4)), ("less", setting(119_999, at: 4)), ("none", setting(0, at: 4)), ("two members", setting(members[1].count + last, at: 12)),
            ("trailing", stream + [1, 2, 3, 4] + little(120_000, 8) + little(last + 20, 8)),
        ] {
            let source = try #require(Self.source(changed, .lzip), "\(name)")
            #expect(await Self.drained(source).isFailure, "\(name)")
        }
    }

    /// A read that fails: of a unit's header, and there's no source; of the rest of a unit, the stage's error.
    @Test func readFailures() async throws {
        for fixture in Self.fixtures {
            for offset in ParallelStreamSourceTests.unitOffsets(fixture).dropFirst().prefix(3) {
                #expect(Self.source(fixture.stream, fixture.format, failingOffset: offset) == nil)
            }
        }
        // Blocks larger than a read.
        let random = SampleBytes.random(600_000, seed: 3)
        let stream = xzCompressBlocks(random, preset: 0, blockSize: 200_000)
        let blocks = try XZBlockStreamingTests.blocks(stream)
        let second = blocks[1].location.offset + 70_000
        let failing = try #require(Self.source(stream, .xz(), read: 70_000, failingOffset: second))
        #expect(await Self.drained(failing) == .failure(.read(second)))
    }

    /// The first in the file is reported when it fails last: the others wait for it, and it for them.
    @Test(.ownThreads(timeLimit: .minutes(1))) func earlierUnitFailsLater() async throws {
        let fixture = Self.fixtures[1]
        let blocks = try XZBlockStreamingTests.blocks(fixture.stream)
        var damaged = fixture.stream
        for index in [1, 3] { damaged[blocks[index].location.offset + 5_000] ^= 0x10 }
        let failed = AsyncStream.makeStream(of: Void.self)
        // Block 1 waits at its start until block 3 has begun its last piece or failed (it's claimed after it, by another of the four).
        let source = try #require(Self.source(damaged, .xz(), piece: 10_000, blockSize: 10_000) { unit, offset in
            if unit == 3 { failed.continuation.yield() }
            if unit == 1, offset == 100_000 { for await _ in failed.stream { break } }
        })
        // Its own error, whatever that is: damaged data, or a wrong checksum.
        let bytes = Array(damaged[blocks[1].location.offset..<(blocks[1].location.offset + blocks[1].location.storedSize)])
        guard case let .failure(expected) = XZBlockStreamingTests.whole(bytes, as: blocks[1].location) else {
            Issue.record("damage that isn't any")
            return
        }
        #expect(await Self.drained(source) == .failure(.engine(.decoding(expected, block: 10, kind: .stream))))
    }

    /// One `.xz` stream of `blocks`, whose index says of each what `records` do.
    static func xz(_ blocks: [[UInt8]], records: [(unpadded: Int, uncompressed: Int)], check: UInt8) -> [UInt8] {
        func number(_ value: Int) -> [UInt8] {
            var value = value, bytes: [UInt8] = []
            while value >= 0x80 {
                bytes.append(UInt8(value & 0x7F) | 0x80)
                value >>= 7
            }
            return bytes + [UInt8(value)]
        }
        func checked(_ bytes: [UInt8]) -> [UInt8] { little(CRC32.checksum(bytes.span.bytes), 4) }
        let flags: [UInt8] = [0, check]
        var index: [UInt8] = [0] + number(records.count)
        for record in records { index += number(record.unpadded) + number(record.uncompressed) }
        index += [UInt8](repeating: 0, count: -index.count & 3)
        index += checked(index)
        let footer = little(index.count / 4 - 1, 4) + flags
        return [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0] + flags + checked(flags) + blocks.flatMap(\.self) + index + checked(footer) + footer + [0x59, 0x5A]
    }

    /// Sizes that the stored bytes can't decode to aren't believed: no source, and decoding in order says what's wrong. What does compress so well is taken.
    @Test func claimedSizes() async throws {
        let zeros = [UInt8](repeating: 0, count: 4 << 20)
        let (location, bytes) = try #require(XZBlockStreamingTests.blocks(xzCompress(zeros, preset: 6)).first)
        let blocks = [[UInt8]](repeating: bytes, count: 3)
        for claimed in [1 << 60, 1 << 40, bytes.count * LZMADecoder.maximumExpansion + 1] {
            for index in 0..<3 {
                var records = [(unpadded: Int, uncompressed: Int)](repeating: (location.unpaddedSize, zeros.count), count: 3)
                records[index].uncompressed = claimed
                #expect(Self.source(Self.xz(blocks, records: records, check: 4), .xz()) == nil, "\(claimed), \(index)")
            }
        }
        let intact = Self.xz(blocks, records: [(unpadded: Int, uncompressed: Int)](repeating: (location.unpaddedSize, zeros.count), count: 3), check: 4)
        #expect(try await Self.counted(#require(Self.source(intact, .xz(), piece: 1 << 20))) == .success(3 * zeros.count))
        // The same of a member's trailer.
        let member = Lzip.member(zeros)
        for claimed in [1 << 60, 1 << 40, member.count * LZMADecoder.maximumExpansion + 1] {
            var changed = member
            changed.replaceSubrange((changed.count - 16)..<(changed.count - 8), with: little(claimed, 8))
            #expect(Self.source(changed + member, .lzip) == nil, "\(claimed)")
        }
        #expect(try await Self.counted(#require(Self.source(member + member, .lzip, piece: 1 << 20))) == .success(2 * zeros.count))
    }

    /// No decoder's window is larger than what the budget counts for it: of members that decode to more than their trailers say, and of blocks with dictionaries of several sizes, in
    /// both orders.
    @Test func windowsWithinTheBudget() async throws {
        let zeros = [UInt8](repeating: 0, count: 13 << 20)
        // A dictionary of 8 MiB.
        var member = Lzip.member(zeros, dictionaryByte: 23, preset: 0)
        member.replaceSubrange((member.count - 16)..<(member.count - 8), with: little(100_000, 8))
        let lying = try #require(Self.source(member + member + member, .lzip, decoders: 2))
        #expect(await Self.counted(lying).isFailure)
        #expect(lying.windowSize <= 100_063 && lying.largestWindowMade <= lying.windowSize, "\(lying.largestWindowMade)")

        // Blocks (streams of one each) with dictionaries of 8 MiB, which take 12, and a small one with a dictionary of 64, whose room is 16; and blocks that take 7, then 12 for
        // their size alone, where twice the 7 would be more.
        let large = xzCompress(zeros, options: lzmaOptions(preset: 0, dictionary: 8 << 20)), small = xzCompress(Array(zeros[..<100_000]), options: lzmaOptions(preset: 0, dictionary: 64 << 20))
        let medium = xzCompress(Array(zeros[..<(7 << 20)]), options: lzmaOptions(preset: 0, dictionary: 4 << 20))
        let shallow = xzCompress(Array(zeros[..<(12 << 20)]), options: lzmaOptions(preset: 0, dictionary: 64 << 20))
        for (name, stream) in [
            ("small first", small + large + large + large), ("small last", large + large + small), ("growing", medium + medium + shallow + shallow + large + large),
        ] {
            let source = try #require(Self.source(stream, .xz(), decoders: 2, piece: 1 << 20))
            #expect(await Self.counted(source) == .success(source.size), "\(name)")
            #expect(source.windowSize == 12 << 20 && source.largestWindowMade <= source.windowSize, "\(name): \(source.largestWindowMade)")
        }
    }

    /// A failure names the block, of the size that decoding in order fills, that the unit starts in, whatever the pieces' size.
    @Test(arguments: [1_000, 300_000]) func failuresNameBlocks(piece: Int) async throws {
        let fixture = Self.fixtures[1]
        let block = try XZBlockStreamingTests.blocks(fixture.stream)[5].location
        var damaged = fixture.stream
        damaged[block.offset + 200] ^= 0x55
        let inOrder = try await ParallelStreamSourceTests.drained(#require(ParallelStreamSourceTests.parallel(damaged, .xz(), blockSize: 4_096)))
        #expect(try await Self.drained(#require(Self.source(damaged, .xz(), piece: piece, blockSize: 4_096))) == inOrder.failure.map(Result.failure))
    }

    /// After `stop()` there's no end to report, only that it was stopped: what was taken isn't all of the stream.
    @Test(.ownThreads(timeLimit: .minutes(1))) func stoppedIsNotTheEnd() async throws {
        let fixture = Self.fixtures[1]
        for limit in [0, 1, 3] {
            let source = try #require(Self.source(fixture.stream, .xz()))
            let failure: TestFailure? = await source.withDecoding {
                do throws(TestFailure) {
                    for _ in 0..<limit {
                        guard let piece = try await source.nextPiece() else { return nil }
                        source.release(piece)
                    }
                    source.stop()
                    while let piece = try await source.nextPiece() { source.release(piece) }
                    return nil
                } catch {
                    return error
                }
            }
            #expect(failure == .engine(.cancelled), "\(limit)")
            #expect(source.buffersInUse == 0)
        }
    }

    /// A consumer that stops, at each of the first pieces.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: fixtures) func stopping(fixture: Fixture) async throws {
        for limit in [0, 1, 5] {
            let source = try #require(Self.source(fixture.stream, fixture.format, piece: 4_096))
            let taken: Int = await source.withDecoding {
                var taken = 0
                while taken < limit, let piece = try? await source.nextPiece() {
                    source.release(piece)
                    taken += 1
                }
                return taken
            }
            #expect(taken == limit && source.buffersInUse == 0)
        }
    }

    /// Cancelled before it starts and at a few pieces.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: fixtures) func cancelling(fixture: Fixture) async throws {
        for limit in [0, 1, 7] {
            let source = try #require(Self.source(fixture.stream, fixture.format, piece: 4_096))
            let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
                if limit == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                return await source.withDecoding {
                    do throws(TestFailure) {
                        var taken = 0
                        while let piece = try await source.nextPiece() {
                            source.release(piece)
                            taken += 1
                            if taken == limit { withUnsafeCurrentTask { $0?.cancel() } }
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
            }.value
            #expect(failure == .engine(.cancelled), "\(limit)")
            #expect(source.buffersInUse == 0)
        }
    }
}

private extension Result {
    var isFailure: Bool { if case .failure = self { true } else { false } }
}
