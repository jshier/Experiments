import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Testing

/// The LZ4 frame format against the `lz4` tool: its options (block sizes, dependent blocks, block and content
/// checksums, content sizes, the legacy frame), frames concatenated and skipped, damage to every checksum, and streams
/// that arrive a byte at a time.
@Suite(.enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed (brew install lz4)"))
struct LZ4FrameDecoderTests {
    /// The tool's options, each a different kind of frame.
    /// (`-BD` alone compresses on several threads, whose 4 MiB blocks don't reach into each other; `--single-thread`
    /// makes them reach back, through the window a block larger than a chunk is decoded in.)
    static let options: [[String]] = [
        [], ["-BD"], ["-BD", "--single-thread"], ["--no-frame-crc"], ["-B4"], ["-B5"], ["-B6"], ["-B7"], ["--content-size"],
        ["-BX"], ["-B4", "-BD", "-BX", "--content-size"], ["-12"], ["-B4", "-BD", "--no-frame-crc"], ["-B6", "-BD", "--single-thread"],
        ["-l"], ["-B1000"], ["-B5", "-BD"], // The last is the default since lz4 1.12.
    ]

    static let samples: [(String, [UInt8])] = [
        ("text", SampleBytes.text(1_300_003, seed: 1)), ("random", SampleBytes.random(300_001, seed: 2)),
        ("zeros", StreamedSamples.zeros(2_100_000)), ("mixed", StreamedSamples.mixed(900_001, seed: 3)),
    ]

    @Test(arguments: Self.options)
    func toolOptions(_ options: [String]) throws {
        for (name, data) in Self.samples {
            let stream = try ReferenceTools.lz4Frame(data, options)
            try StreamedDecoding.checkAll(stream, .lz4Frame, expected: data, "\(options) \(name)")
        }
    }

    /// Sizes around blocks' edges, with each block size.
    @Test(arguments: ["-B4", "-B5", "-BD"])
    func edgeSizes(_ option: String) throws {
        for size in [0, 1, 15, 16, 17, 65_535, 65_536, 65_537, 262_143, 262_144, 262_145] {
            let data = SampleBytes.mixed(size, seed: UInt64(size))
            let stream = try ReferenceTools.lz4Frame(data, [option, "--content-size"])
            #expect(try StreamedDecoding.staged(stream, .lz4Frame) == data, "\(option) \(size)")
            #expect(try StreamedDecoding.whole(stream, .lz4Frame, capacity: size) == data, "\(option) \(size)")
        }
    }

    /// Frames one after another (`cat a.lz4 b.lz4`, as `lz4 -d` decodes them), a legacy frame among them, and
    /// skippable frames before, between, and after.
    @Test func concatenatedAndSkippableFrames() throws {
        let a = SampleBytes.text(200_000, seed: 4), b = SampleBytes.mixed(150_000, seed: 5), c = SampleBytes.text(70_000, seed: 6)
        let skippable: [UInt8] = [0x5A, 0x2A, 0x4D, 0x18, 5, 0, 0, 0, 1, 2, 3, 4, 5]
        let emptySkippable: [UInt8] = [0x50, 0x2A, 0x4D, 0x18, 0, 0, 0, 0]
        // The legacy frame first: `lz4 -d` refuses one after a standard frame ("frameType_unknown", its frame decoder
        // not knowing the legacy magic), though it reads standard frames after a legacy one. This decoder takes both.
        let stream = try skippable + ReferenceTools.lz4Frame(b, ["-l"]) + ReferenceTools.lz4Frame(a, ["-BD"]) + emptySkippable
            + ReferenceTools.lz4Frame(c, ["-BX", "--content-size"]) + skippable
        try StreamedDecoding.checkAll(stream, .lz4Frame, expected: b + a + c, "concatenated")
        #expect(try ReferenceTools.lz4Decode(stream) == b + a + c)
        let legacyAfter = try ReferenceTools.lz4Frame(a) + ReferenceTools.lz4Frame(b, ["-l"])
        #expect(try StreamedDecoding.staged(legacyAfter, .lz4Frame) == a + b)
        // Detected past the skippable frame.
        #expect(DecompressionFormat(detecting: stream.span.bytes) == .lz4Frame)
        // A skippable frame alone is a stream of nothing.
        #expect(try StreamedDecoding.staged(skippable, .lz4Frame) == [])
    }

    /// A byte at a time through staged input and `transform`, and output a byte at a time: no quadratic rescans.
    @Test(.timeLimit(.minutes(1))) func tricklesAByteAtATime() throws {
        let data = SampleBytes.text(120_000, seed: 7)
        for options in [["-B4", "-BD", "-BX"], ["-l"]] {
            let stream = try ReferenceTools.lz4Frame(data, options)
            #expect(try StreamedDecoding.staged(stream, .lz4Frame, step: 1) == data, "\(options)")
            #expect(try StreamedDecoding.transformed(stream, .lz4Frame, step: 1, room: 4_096) == data, "\(options)")
            #expect(try StreamedDecoding.transformed(stream, .lz4Frame, step: 10_000, room: 1) == data, "\(options)")
        }
    }

    /// Every cut of a small stream is too short, except where a frame ends.
    @Test func everyCutIsTooShort() throws {
        let data = SampleBytes.mixed(5_000, seed: 8)
        let frame = try ReferenceTools.lz4Frame(data, ["-B4", "-BX", "--content-size"])
        for cut in 0..<frame.count {
            #expect(throws: BytesError.insufficientData, "cut \(cut)") { _ = try StreamedDecoding.staged(Array(frame.prefix(cut)), .lz4Frame) }
        }
        // A legacy frame ends with any block, or before the first (its magic alone is an empty stream, as `lz4 -d` reads
        // it); cuts inside its block are too short.
        let legacy = try ReferenceTools.lz4Frame(data, ["-l"])
        for cut in 0..<legacy.count {
            let piece = Array(legacy.prefix(cut))
            if cut == 4 {
                #expect(try StreamedDecoding.staged(piece, .lz4Frame) == [])
            } else {
                #expect(throws: BytesError.insufficientData, "legacy cut \(cut)") { _ = try StreamedDecoding.staged(piece, .lz4Frame) }
            }
        }
    }

    /// Damage to each checksum, refused as a checksum mismatch: the descriptor's byte, a block's, and the content's.
    @Test func damagedChecksums() throws {
        let data = SampleBytes.text(300_000, seed: 9)
        var stream = try ReferenceTools.lz4Frame(data, ["-B4", "-BX"])
        // The descriptor's checksum byte (magic, FLG, BD, HC).
        stream[6] ^= 1
        #expect(throws: BytesError.checksumMismatch) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        stream[6] ^= 1
        // The first block's checksum, after its size and bytes.
        let firstSize = Int(stream[7]) | Int(stream[8]) << 8 | Int(stream[9]) << 16 | Int(stream[10] & 0x7F) << 24
        stream[11 + firstSize] ^= 0x80
        #expect(throws: BytesError.checksumMismatch) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        stream[11 + firstSize] ^= 0x80
        // The content checksum, the last 4 bytes.
        stream[stream.count - 2] ^= 4
        #expect(throws: BytesError.checksumMismatch) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        #expect(throws: BytesError.checksumMismatch) { _ = try StreamedDecoding.whole(stream, .lz4Frame, capacity: data.count) }
        stream[stream.count - 2] ^= 4
        #expect(try StreamedDecoding.staged(stream, .lz4Frame) == data)
        // A stored block's checksum.
        let random = SampleBytes.random(100_000, seed: 10)
        var stored = try ReferenceTools.lz4Frame(random, ["-B4", "-BX"])
        #expect(stored[10] & 0x80 != 0, "the first block is stored")
        stored[11 + 65_536] ^= 1
        #expect(throws: BytesError.checksumMismatch) { _ = try StreamedDecoding.staged(stored, .lz4Frame) }
    }

    /// Descriptors the decoder refuses, each with its checksum byte made right: a dictionary ID, the reserved bits, a
    /// version other than 1, an undefined block size; and a content size the content doesn't match.
    @Test func refusedDescriptors() throws {
        let data = SampleBytes.text(10_000, seed: 11)
        let stream = try ReferenceTools.lz4Frame(data, ["-B4", "--content-size"])
        let cases: [(String, BytesError, (inout [UInt8]) -> Void)] = [
            ("reserved FLG bit", .unsupported, { $0[4] |= 0x02 }),
            ("version 2", .unsupported, { $0[4] = $0[4] & 0x3F | 0x80 }),
            ("reserved BD bit", .unsupported, { $0[5] |= 0x01 }),
            ("block size 3", .unsupported, { $0[5] = 0x30 }),
            ("content size + 1", .mismatch, { $0[6] &+= 1 }),
            ("content size − 1", .mismatch, { $0[6] &-= 1 }),
        ]
        for (name, error, change) in cases {
            var damaged = stream
            change(&damaged)
            Self.fixDescriptorChecksum(&damaged)
            #expect(throws: error, "\(name)") { _ = try StreamedDecoding.staged(damaged, .lz4Frame) }
            #expect(throws: error, "\(name), whole") { _ = try StreamedDecoding.whole(damaged, .lz4Frame, capacity: data.count + 10) }
        }
        // A dictionary ID: 4 bytes after the content size.
        var dictionary = Array(stream.prefix(14)) + [1, 2, 3, 4, 0] + stream.dropFirst(15)
        dictionary[4] |= 0x01
        Self.fixDescriptorChecksum(&dictionary)
        #expect(throws: BytesError.unsupported) { _ = try StreamedDecoding.staged(dictionary, .lz4Frame) }
    }

    /// A dependent frame marked independent: its matches into earlier blocks are refused, not read from outside the
    /// block.
    @Test func dependentBlocksMarkedIndependent() throws {
        let data = SampleBytes.text(400_000, seed: 12)
        var stream = try ReferenceTools.lz4Frame(data, ["-B4", "-BD", "--no-frame-crc"])
        #expect(stream[4] & 0x20 == 0)
        stream[4] |= 0x20
        Self.fixDescriptorChecksum(&stream)
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.whole(stream, .lz4Frame, capacity: data.count) }
    }

    /// What follows a frame must be another: anything else is refused, as `lz4 -d` refuses it.
    @Test func trailingBytes() throws {
        let data = SampleBytes.text(20_000, seed: 13)
        let stream = try ReferenceTools.lz4Frame(data) + [0x55, 0x66, 0x77, 0x88, 0x99]
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        // A block larger than its frame's maximum.
        var large = try ReferenceTools.lz4Frame(data, ["-B4"])
        large[9] = 0x01 // 64 KiB + the first block's size
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged(large, .lz4Frame) }
    }

    /// A content size can't make the decoder reserve more than the blocks decode to: a frame claiming 2^62 bytes
    /// decodes its blocks and stops at the end mark (a mismatch), allocating nothing large.
    @Test func hostileContentSize() throws {
        let data = SampleBytes.text(10_000, seed: 14)
        var stream = try ReferenceTools.lz4Frame(data, ["-B4", "--content-size"])
        stream.replaceSubrange(6..<14, with: [0, 0, 0, 0, 0, 0, 0, 0x40])
        Self.fixDescriptorChecksum(&stream)
        #expect(throws: BytesError.mismatch) { _ = try StreamedDecoding.staged(stream, .lz4Frame) }
        var decompressor = try Decompressor(for: .lz4Frame)
        #expect(throws: BytesError.mismatch) { _ = try decompressor.decompressAll(stream.span.bytes, maximumSize: 1 << 30) }
    }

    /// A dependent (`-BD`) frame starts with no history, as libLZ4 starts every frame: its first block's match reaching
    /// back before the frame, into the previous frame's output, is refused (it was taken, through the caller's buffer and
    /// the window alike), as `lz4 -d` refuses it. The same match within the frame decodes.
    @Test func dependentFrameStartsWithNoHistory() throws {
        let first = SampleBytes.text(1_000, seed: 15)
        // A literal 'X', a 4-byte match `offset` back, then 5 literals.
        func stream(offset: UInt8, sizeCode: UInt8) -> [UInt8] {
            let block: [UInt8] = [0x10, 0x58, offset, 0, 0x50] + Array("ABCDE".utf8)
            return Self.frame(flags: 0x60, sizeCode: 4, blocks: [(first, true)]) + Self.frame(flags: 0x40, sizeCode: sizeCode, blocks: [(block, false)])
        }
        // 64 KiB blocks decode into the buffer; 4 MiB ones (larger than a chunk) into the window.
        for sizeCode: UInt8 in [4, 7] {
            let reaching = stream(offset: 100, sizeCode: sizeCode)
            #expect(throws: BytesError.invalidValue, "\(sizeCode)") { _ = try StreamedDecoding.staged(reaching, .lz4Frame) }
            #expect(throws: BytesError.invalidValue, "\(sizeCode)") { _ = try StreamedDecoding.whole(reaching, .lz4Frame, capacity: 4_096) }
            #expect(throws: BytesError.invalidValue, "\(sizeCode)") { _ = try StreamedDecoding.transformed(reaching, .lz4Frame, step: 4_096, room: 4_096) }
            #expect(throws: (any Error).self, "\(sizeCode)") { _ = try ReferenceTools.lz4Decode(reaching) }
            let within = stream(offset: 1, sizeCode: sizeCode)
            let expected = first + Array("XXXXXABCDE".utf8)
            try StreamedDecoding.checkAll(within, .lz4Frame, expected: expected, "within the frame, \(sizeCode)")
            #expect(try ReferenceTools.lz4Decode(within) == expected)
        }
    }

    /// A caller keeping more history than the format's least (`Decompressor.decompress(_:into:historyCount:)` asks for
    /// at least 64 KiB; this one keeps 256 KiB) still gets every block: a block that would fit an emptier buffer waits
    /// for one once, then decodes into the window. (It waited forever: the last block's 1,153,433 bytes fit after 64 KiB
    /// of history, never after 256 KiB.)
    @Test(.timeLimit(.minutes(1))) func callerKeepingMoreHistory() throws {
        let data = SampleBytes.text(4 << 20, seed: 16) + SampleBytes.text(1_153_433, seed: 17)
        let stream = try ReferenceTools.lz4Frame(data, ["-B7", "--content-size"])
        var decompressor = try Decompressor(for: .lz4Frame)
        let kept = 256 << 10
        var buffer = [UInt8](repeating: 0, count: kept + (1 << 20))
        var output: [UInt8] = []
        var consumed = 0, history = 0, idle = 0
        while true {
            let progress = try buffer.withUnsafeMutableBytes { raw throws(BytesError) -> TransformProgress in
                var span = unsafe MutableRawSpan(_unsafeBytes: raw)
                return try decompressor.decompress(stream.span.bytes.extracting(consumed...), into: &span, historyCount: history)
            }
            consumed += progress.consumed
            output += buffer[history..<(history + progress.produced)]
            idle = progress.produced == 0 && progress.consumed == 0 ? idle + 1 : 0
            try #require(idle <= 1, "two calls in a row did nothing, at \(output.count) of \(data.count) bytes")
            if progress.status == .finished { break }
            let end = history + progress.produced
            history = min(kept, end)
            buffer.replaceSubrange(0..<history, with: buffer[(end - history)..<end])
        }
        #expect(output == data)
    }

    /// An LZ4 frame of `blocks` (each its bytes, and whether they're stored), with the descriptor's `flags` (no
    /// checksums, no content size) and block size code, and its checksum byte.
    static func frame(flags: UInt8, sizeCode: UInt8, blocks: [([UInt8], Bool)]) -> [UInt8] {
        var frame: [UInt8] = [0x04, 0x22, 0x4D, 0x18, flags, sizeCode << 4, 0]
        Self.fixDescriptorChecksum(&frame)
        for (bytes, stored) in blocks {
            let size = UInt32(bytes.count) | (stored ? 0x8000_0000 : 0)
            frame += little(size, 4) + bytes
        }
        return frame + [0, 0, 0, 0]
    }

    /// The descriptor's checksum byte, made right after a change: the second byte of the XXH32 of FLG through the
    /// dictionary ID.
    static func fixDescriptorChecksum(_ stream: inout [UInt8]) {
        let flags = stream[4]
        let size = 2 + (flags & 0x08 != 0 ? 8 : 0) + (flags & 0x01 != 0 ? 4 : 0)
        let hash = XXHash32.hash(Array(stream[4..<(4 + size)]).span.bytes)
        stream[4 + size] = UInt8(truncatingIfNeeded: hash >> 8)
    }
}

/// XXH32 against its published values and the `lz4` tool's content checksums, whole and in pieces.
@Suite struct XXHash32Tests {
    @Test func knownValues() {
        let empty: [UInt8] = []
        #expect(XXHash32.hash(empty.span.bytes) == 0x02CC_5D05)
        let abc: [UInt8] = Array("abc".utf8)
        #expect(XXHash32.hash(abc.span.bytes) == 0x32D1_53FF)
        let sentence: [UInt8] = Array("Nobody inspects the spammish repetition".utf8)
        #expect(XXHash32.hash(sentence.span.bytes) == 0xE229_3B2F)
    }

    /// Every split of inputs up to 100 bytes, and pieces of larger ones, hash as the whole does.
    @Test func piecesHashAsTheWhole() {
        for count in 0...100 {
            let data = SampleBytes.random(count, seed: UInt64(count))
            let whole = XXHash32.hash(data.span.bytes, seed: 7)
            for split in 0...count {
                var hasher = XXHash32(seed: 7)
                hasher.update(data.span.bytes.extracting(0..<split))
                hasher.update(data.span.bytes.extracting(split...))
                #expect(hasher.digest == whole, "\(count) split at \(split)")
            }
        }
        let large = SampleBytes.text(100_003, seed: 1)
        var hasher = XXHash32()
        var start = 0
        for piece in [1, 15, 16, 17, 31, 1_000, 33_333] {
            hasher.update(large.span.bytes.extracting(start..<(start + piece)))
            start += piece
        }
        hasher.update(large.span.bytes.extracting(start...))
        #expect(hasher.digest == XXHash32.hash(large.span.bytes))
        // Copied and hashed in one pass, in pieces of every alignment: the same hash, and the bytes copied.
        var copier = XXHash32()
        var copy = [UInt8](repeating: 0, count: large.count)
        start = 0
        for piece in [7, 16, 1, 33, 4_096, 15, 50_001] {
            large.withUnsafeBytes { source in
                copy.withUnsafeMutableBytes { target in
                    unsafe copier.copyAndUpdate(from: source.baseAddress! + start, to: target.baseAddress! + start, count: piece)
                }
            }
            start += piece
        }
        large.withUnsafeBytes { source in
            copy.withUnsafeMutableBytes { target in
                unsafe copier.copyAndUpdate(from: source.baseAddress! + start, to: target.baseAddress! + start, count: large.count - start)
            }
        }
        #expect(copier.digest == XXHash32.hash(large.span.bytes))
        #expect(copy == large)
    }

    /// The content checksum the `lz4` tool writes is the XXH32 of the content.
    @Test(.enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed")) func lz4ContentChecksums() throws {
        for count in [0, 1, 15, 16, 17, 1_000_003] {
            let data = SampleBytes.mixed(count, seed: UInt64(count))
            let stream = try ReferenceTools.lz4Frame(data)
            let stored = UInt32(stream[stream.count - 4]) | UInt32(stream[stream.count - 3]) << 8
                | UInt32(stream[stream.count - 2]) << 16 | UInt32(stream[stream.count - 1]) << 24
            #expect(XXHash32.hash(data.span.bytes) == stored, "\(count)")
        }
    }
}

/// Large streams and every cut.
@Suite(.bulk, .enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed")) struct LZ4FrameDecoderBulkTests {
    /// Tens of megabytes with every option.
    @Test(arguments: LZ4FrameDecoderTests.options)
    func largeStreams(_ options: [String]) throws {
        let data = StreamedSamples.mixed(24_000_007, seed: 21) + SampleBytes.text(9_000_001, seed: 22)
        let stream = try ReferenceTools.lz4Frame(data, options)
        try StreamedDecoding.checkAll(stream, .lz4Frame, expected: data, "\(options)")
        #expect(try StreamedDecoding.staged(stream, .lz4Frame, step: 99_991) == data)
    }

    /// Every cut of two frames (one piece up to the cut, the rest after) decodes both.
    @Test func everyCutOfTwoFrames() throws {
        let a = SampleBytes.text(3_000, seed: 23), b = SampleBytes.mixed(2_000, seed: 24)
        let stream = try ReferenceTools.lz4Frame(a, ["-B4", "-BX", "--content-size"]) + ReferenceTools.lz4Frame(b, ["-BD"])
        var chunks = ChunkedDecompressor()
        for cut in 0...stream.count {
            let output = try StreamEndTests.decodeStaged(&chunks, stream, .lz4Frame, cuts: [cut])
            guard output == a + b else {
                Issue.record("cut at \(cut) of \(stream.count) gave \(output.count) bytes")
                return
            }
        }
    }

    /// Every size from 0 to 300 bytes.
    @Test func everySmallSize() throws {
        for size in 0...300 {
            let data = SampleBytes.mixed(size, seed: UInt64(size))
            let stream = try ReferenceTools.lz4Frame(data, ["-BX"])
            #expect(try StreamedDecoding.staged(stream, .lz4Frame) == data, "\(size)")
            #expect(try StreamedDecoding.whole(stream, .lz4Frame, capacity: size) == data, "\(size)")
        }
    }
}
