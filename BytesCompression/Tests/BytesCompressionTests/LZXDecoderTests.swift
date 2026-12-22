import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import CabinetTestArchives
import Testing

/// LZX against streams written symbol by symbol (`LZXTestStream`), whose every case here 7-Zip and cabextract decode to the
/// same bytes (NativeCab's tests check that where the tools are installed).
@Suite struct LZXDecoderTests {
    typealias Stream = LZXTestStream
    typealias Item = LZXTestStream.Item

    /// `stream`'s frames decoded, as a folder for a window of `windowBits`.
    static func decode(_ stream: Stream, windowBits: Int) throws(BytesError) -> [UInt8] {
        var stream = stream
        return try CabinetSamples.decode(TestCabinet.Folder(type: 3 | windowBits << 8, frames: stream.finish()))
    }

    /// What `items` decode to after `history`.
    static func expand(_ items: [Item], after history: [UInt8] = []) -> [UInt8] {
        var data = history
        for item in items {
            switch item {
            case let .literal(byte): data.append(byte)
            case let .match(length, offset):
                for _ in 0..<length {
                    data.append(data[data.count - offset])
                }
            }
        }
        return data
    }

    static func checkWindow(_ windowBits: Int, count: Int) throws {
        let data = CabinetSamples.data(count + windowBits, reach: 1 << windowBits, seed: UInt64(windowBits))
        var decoder = CabinetDecoder()
        for kinds: [Stream.BlockKind] in [[.verbatim], [.aligned], [.verbatim, .uncompressed, .aligned]] {
            let folder = TestCabinet.Folder.lzx(data, windowBits: windowBits, blockSize: kinds.count == 3 ? 9001 : 60000, kinds: kinds)
            #expect(try CabinetSamples.decode(folder, with: &decoder, outputBlocks: kinds.count) == data)
        }
    }

    @Test(arguments: 15...21) func windows(_ windowBits: Int) throws {
        try Self.checkWindow(windowBits, count: 100_000)
    }

    /// Codes of every length to 16 bits, past each lookup's width.
    @Test func longCodes() throws {
        let data = CabinetSamples.data(70000, seed: 9)
        for kind in [Stream.BlockKind.verbatim, .aligned] {
            var stream = Stream(windowBits: 16)
            stream.skewsCodes = true
            stream.encode(data, windowBits: 16, blockSize: 20000, kinds: [kind])
            #expect(try Self.decode(stream, windowBits: 16) == data)
        }
    }

    /// Every length, the shortest offsets (overlapping copies), repeated offsets in each place, and offsets at the window's end.
    @Test func matches() throws {
        var random = SplitMix64(seed: 3)
        let start = (0..<300).map { _ in Item.literal(UInt8(truncatingIfNeeded: random.next())) }
        for kind in [Stream.BlockKind.verbatim, .aligned] {
            for avoidsRepeats in [false, true] {
                var items = start
                for offset in 1...20 {
                    for length in [2, 3, 7, 8, 9, 10, 15, 16, 17, 31, 33, 257] {
                        items.append(.match(length: length, offset: offset))
                        items.append(.literal(UInt8(truncatingIfNeeded: random.next())))
                    }
                }
                // The three last offsets, used again in every order.
                for offset in [100, 200, 300, 200, 100, 300, 300, 100, 200] {
                    items.append(.match(length: 5, offset: offset))
                }
                let data = Self.expand(items)
                #expect(data.count < Stream.frameSize)
                var stream = Stream(windowBits: 15)
                stream.avoidsRepeats = avoidsRepeats
                stream.block(kind, items)
                #expect(try Self.decode(stream, windowBits: 15) == data)
            }
        }
        for length in 2...257 {
            let items = start + [.match(length: length, offset: 300), .literal(1)]
            var stream = Stream(windowBits: 15)
            stream.block(.verbatim, items)
            #expect(try Self.decode(stream, windowBits: 15) == Self.expand(items))
        }
    }

    /// Offsets up to the window less 3, the farthest there are, from every place around the ring's wrap: sources that start past
    /// the ring's end, run over it, and end at it.
    @Test func farthestOffsets() throws {
        let frame = Stream.frameSize
        let first = CabinetSamples.data(3 * frame, reach: 40, seed: 5)
        var stream = Stream(windowBits: 15)
        stream.uncompressed(first)
        // The ring is 64 KiB: these two frames are its second and first.
        var data = first
        for _ in 0..<2 {
            var items: [Item] = [], count = 0
            for step in 0..<120 {
                let length = [2, 3, 17, 100, 257][step % 5]
                items.append(.match(length: length, offset: 32765 - [0, 1, 5, 40][step % 4]))
                items.append(.literal(UInt8(step)))
                count += length + 1
            }
            while count < frame {
                let length = frame - count == 258 ? 256 : min(257, frame - count)
                items.append(length < 2 ? .literal(7) : .match(length: length, offset: 32765))
                count += max(length, 1)
            }
            data = Self.expand(items, after: data)
            stream.block(.verbatim, items)
        }
        #expect(try Self.decode(stream, windowBits: 15) == data)
    }

    /// Uncompressed runs over frames' ends at both parities: the bitstream goes on at an odd byte, a pad byte is the next
    /// frame's first, and a run starts where the bits are at a word's end already.
    @Test func uncompressedRuns() throws {
        let layouts = [
            [1001, 40000, 58999], [32768, 1000, 66232], [32767, 1, 40001, 27231], [1000, 31768, 7, 67225], [65535, 34465], [1, 1, 1, 1, 99996],
            [32769, 3, 32764, 34464], [100_000],
        ]
        for (index, sizes) in layouts.enumerated() {
            for padsNextFrame in [true, false] {
                for first in [Stream.BlockKind.uncompressed, .verbatim] {
                    let data = CabinetSamples.data(100_000, seed: UInt64(index))
                    var stream = Stream(windowBits: 16)
                    var at = 0
                    for (block, size) in sizes.enumerated() {
                        let part = data[at..<(at + size)]
                        if (block % 2 == 0) == (first == .uncompressed) {
                            stream.uncompressed(part, recent: [1, 2, 3], padsNextFrame: padsNextFrame)
                        } else {
                            stream.block(block % 3 == 0 ? .verbatim : .aligned, part.map { .literal($0) })
                        }
                        at += size
                    }
                    #expect(try Self.decode(stream, windowBits: 16) == data, "\(sizes), \(padsNextFrame), \(first)")
                }
            }
        }
    }

    /// Bits that end at a word's end before an uncompressed block: a whole word of padding follows, not none.
    @Test func paddingOfAWholeWord() throws {
        for literals in 1...40 {
            let items = (0..<literals).map { Item.literal(UInt8($0 % 3)) }
            var stream = Stream(windowBits: 15)
            stream.block(.verbatim, items)
            stream.uncompressed([9, 8, 7], recent: [1, 1, 1])
            stream.block(.verbatim, items)
            #expect(try Self.decode(stream, windowBits: 15) == Self.expand(items) + [9, 8, 7] + Self.expand(items))
        }
    }

    /// An uncompressed block's three offsets are the next block's.
    @Test func offsetsFromUncompressedBlocks() throws {
        let start = Array("abcdefghijklmnopqrstuvwxyz".utf8)
        var stream = Stream(windowBits: 15)
        stream.uncompressed(start, recent: [26, 13, 5])
        let items: [Item] = [.match(length: 4, offset: 13), .match(length: 4, offset: 5), .match(length: 4, offset: 26)]
        stream.block(.verbatim, items)
        #expect(try Self.decode(stream, windowBits: 15) == Self.expand(items, after: start))
        // One no match could have: 0, and past the window. Decoding fails only where it's used.
        for bad in [0, 1 << 20, 0xFFFF_FFFF] {
            var stream = Stream(windowBits: 15)
            stream.uncompressed(start, recent: [bad, 1, 1])
            stream.block(.verbatim, [.match(length: 2, offset: 1)])
            #expect(try Self.decode(stream, windowBits: 15) == start + Array("zz".utf8))
            stream = Stream(windowBits: 15)
            stream.uncompressed(start, recent: [bad, 1, 1])
            stream.block(.verbatim, [.match(length: 2, offset: bad)])
            #expect(throws: BytesError.invalidValue) { _ = try Self.decode(stream, windowBits: 15) }
        }
    }

    /// The window is as far as a match reaches, though the ring keeps a frame more: only an uncompressed block's offsets could ask for that
    /// (7-Zip and cabextract refuse them too).
    @Test func offsetsPastTheWindow() throws {
        let start = CabinetSamples.data(3 * Stream.frameSize, seed: 31)
        for (offset, isRead) in [(32765, true), (32769, false), (40000, false), (65531, false)] {
            for place in 0..<3 {
                var recent = [1, 1, 1]
                recent[place] = offset
                var stream = Stream(windowBits: 15)
                stream.uncompressed(start + start[..<100], recent: recent)
                // Past the frame's start, where what's been decoded since would let the offset through.
                let filler = (0..<32000).map { Item.literal(UInt8(truncatingIfNeeded: $0)) }
                stream.block(.verbatim, filler + [.match(length: 5, offset: offset)])
                if isRead {
                    #expect(try Self.decode(stream, windowBits: 15) == Self.expand(filler + [.match(length: 5, offset: offset)], after: start + start[..<100]))
                } else {
                    #expect(throws: BytesError.invalidValue) { _ = try Self.decode(stream, windowBits: 15) }
                }
            }
        }
    }

    /// Calls at every distance from a frame's end, in whole and short frames; targets below 0, past the size, and at its edges.
    @Test func calls() throws {
        for size in [1, 40000, 200_000, 12_000_000, Int(Int32.max)] {
            let data = CabinetSamples.data(70000, calls: true, seed: UInt64(size))
            #expect(try CabinetSamples.decode(.lzx(data, windowBits: 15, translationSize: size)) == data)
        }
        for count in [1, 9, 10, 11, 12, 16, 20, 32768, 32768 + 11, 40000] {
            for fromEnd in 1...16 where fromEnd <= count {
                var data = [UInt8](repeating: 0x90, count: count)
                let at = count - fromEnd
                data[at] = 0xE8
                if at + 1 < count { data[at + 1] = 0x44 }
                #expect(try CabinetSamples.decode(.lzx(data, windowBits: 15, translationSize: 100_000)) == data)
            }
        }
        // An E8 in another's address isn't one; matches copy calls as the encoder left them, absolute.
        let run = [UInt8](repeating: 0xE8, count: 40000)
        #expect(try CabinetSamples.decode(.lzx(run, windowBits: 15, translationSize: 5000)) == run)
    }

    /// No symbols at all but one, and an empty length code, as Microsoft's encoder writes.
    @Test func smallCodes() throws {
        for items: [Item] in [[.literal(0)], [.literal(255), .literal(255)], [.literal(3), .match(length: 257, offset: 1)]] {
            for kind in [Stream.BlockKind.verbatim, .aligned] {
                var stream = Stream(windowBits: 21)
                stream.block(kind, items)
                #expect(try Self.decode(stream, windowBits: 21) == Self.expand(items))
            }
        }
    }

    @Test func badMatches() {
        let cases: [(items: [Item], count: Int)] = [
            ([.literal(1), .match(length: 3, offset: 2)], 4), // Before the start.
            ([.literal(1), .match(length: 3, offset: 32000)], 4),
        ]
        for (items, _) in cases {
            var stream = Stream(windowBits: 15)
            stream.block(.verbatim, items)
            #expect(throws: BytesError.invalidValue) { _ = try Self.decode(stream, windowBits: 15) }
        }
        // Past the frame's (here, the stream's) end.
        var stream = Stream(windowBits: 15)
        stream.block(.verbatim, [.literal(1), .match(length: 10, offset: 1)])
        let frame = stream.finish()[0]
        #expect(throws: BytesError.invalidValue) {
            _ = try CabinetSamples.decode(TestCabinet.Folder(type: 3 | 15 << 8, blocks: [.init(frame.packed, count: 7)]))
        }
    }

    /// Cut anywhere, a frame throws; the next stream decodes as if nothing had happened.
    @Test func truncated() throws {
        let data = CabinetSamples.data(3000, seed: 12)
        var decoder = CabinetDecoder()
        for kinds: [Stream.BlockKind] in [[.verbatim], [.aligned], [.uncompressed]] {
            let folder = TestCabinet.Folder.lzx(data, windowBits: 15, blockSize: 900, kinds: kinds)
            let packed = folder.blocks[0].packed
            for cut in stride(from: 0, to: packed.count - 2, by: 7) {
                var short = folder
                short.blocks[0].packed = Array(packed[..<cut])
                #expect(throws: BytesError.self) { _ = try CabinetSamples.decode(short, with: &decoder) }
            }
            #expect(try CabinetSamples.decode(folder, with: &decoder) == data)
        }
    }

    @Test func limitsAndStates() throws {
        #expect(throws: BytesError.invalidValue) { _ = try LZXParameters(windowBits: 14) }
        #expect(throws: BytesError.invalidValue) { _ = try LZXParameters(windowBits: 22) }
        var decoder = LZXDecoder(maximumWindowSize: 1 << 16)
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 100, alignment: 16)
        defer { room.deallocate() }
        var output = OutputRawSpan(buffer: room, initializedCount: 0)
        let empty: [UInt8] = []
        #expect(throws: BytesError.invalidValue) { try decoder.reset() }
        #expect(throws: BytesError.limitExceeded) { try decoder.reset(LZXParameters(windowBits: 17)) }
        #expect(throws: BytesError.invalidValue) { try decoder.decompress(empty.span.bytes, byteCount: 1, into: &output) }
        try decoder.reset(LZXParameters(windowBits: 16))
        #expect(throws: BytesError.insufficientCapacity) { try decoder.decompress(empty.span.bytes, byteCount: 101, into: &output) }
        #expect(throws: BytesError.insufficientData) { try decoder.decompress(empty.span.bytes, byteCount: 1, into: &output) }
        // The error stays until the next reset.
        var stream = Stream(windowBits: 16)
        stream.block(.verbatim, [.literal(5)])
        let packed = stream.finish()[0].packed
        #expect(throws: BytesError.insufficientData) { try decoder.decompress(packed.span.bytes, byteCount: 1, into: &output) }
        try decoder.reset()
        try decoder.decompress(packed.span.bytes, byteCount: 1, into: &output)
        // A short frame was the last.
        #expect(throws: BytesError.invalidValue) { try decoder.decompress(packed.span.bytes, byteCount: 1, into: &output) }
        decoder.releaseMemory()
        #expect(throws: BytesError.invalidValue) { try decoder.reset() }
        #expect(output.finalize(for: room) == 1)
        #expect(room[0] == 5)
    }

    /// Bytes changed anywhere: an error or other bytes, never a trap or a write past the output (the helper checks).
    static func corrupt(_ folder: TestCabinet.Folder, steps: Int, seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var decoder = CabinetDecoder()
        for _ in 0..<steps {
            var bad = folder
            let block = Int(random.next() % UInt64(bad.blocks.count))
            for _ in 0..<(1 + random.next() % 3) {
                let at = Int(random.next() % UInt64(bad.blocks[block].packed.count))
                // Half of them near the start, where the codes are.
                bad.blocks[block].packed[random.next() % 2 == 0 ? at : at % 200] = UInt8(truncatingIfNeeded: random.next())
            }
            _ = try? CabinetSamples.decode(bad, with: &decoder)
        }
    }

    @Test func corrupted() {
        let data = CabinetSamples.data(40000, calls: true, seed: 21)
        Self.corrupt(.lzx(data, windowBits: 15, translationSize: 9999, blockSize: 5000, kinds: [.verbatim, .aligned, .uncompressed]), steps: 300, seed: 1)
    }
}

@Suite(.bulk) struct LZXDecoderBulkTests {
    @Test(arguments: 15...21) func windows(_ windowBits: Int) throws {
        try LZXDecoderTests.checkWindow(windowBits, count: 5_000_000)
    }

    @Test(arguments: 0..<8 as Range<UInt64>) func corrupted(seed: UInt64) {
        let data = CabinetSamples.data(100_000, calls: true, seed: seed)
        LZXDecoderTests.corrupt(
            .lzx(data, windowBits: 15 + Int(seed % 7), translationSize: 9999, blockSize: 5000, kinds: [.verbatim, .aligned, .uncompressed]),
            steps: 20000, seed: seed
        )
    }
}
