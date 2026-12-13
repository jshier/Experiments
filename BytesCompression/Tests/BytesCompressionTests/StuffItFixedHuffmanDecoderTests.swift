import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Streams for StuffIt's method 6, written here: PackBits per block of at most 32,767 bytes, each block stored or coded
/// with the fixed code by its PackBits bytes' frequency ranks, most significant bit first, filler after the codes.
enum StuffItFixedHuffmanWriter {
    /// The fixed code of `rank`: its length and value (the table again, written from its ranges, not the decoder's).
    static func code(rank: Int) -> (length: Int, value: Int) {
        let groups: [(length: Int, first: Int, count: Int)] = [
            (3, 0, 1), (4, 2, 1), (5, 6, 4), (6, 20, 12), (7, 64, 32), (8, 192, 16), (9, 416, 49), (10, 930, 2), (9, 466, 2),
            (10, 936, 40), (11, 1952, 95), (13, 8188, 2),
        ]
        var rank = rank
        for group in groups {
            if rank < group.count { return (group.length, group.first + rank) }
            rank -= group.count
        }
        preconditionFailure("rank past 255")
    }

    /// Apple's PackBits: runs of 3 or more (up to 128) as runs, the rest literals of up to 128.
    static func packBits(_ data: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        var literal: [UInt8] = []
        func flush() {
            for start in stride(from: 0, to: literal.count, by: 128) {
                let piece = literal[start..<min(start + 128, literal.count)]
                out.append(UInt8(piece.count - 1))
                out += piece
            }
            literal = []
        }
        var index = data.startIndex
        while index < data.endIndex {
            var end = index
            while end < data.endIndex && data[end] == data[index] && end - index < 128 { end += 1 }
            if end - index >= 3 {
                flush()
                out += [UInt8(257 - (end - index)), data[index]]
                index = end
            } else {
                literal.append(data[index])
                index += 1
            }
        }
        flush()
        return out
    }

    static func bigEndian32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }

    /// One block of `data`: stored, or coded with `filler` bytes after the codes. Also the byte where its codes end.
    static func block(_ data: ArraySlice<UInt8>, stored: Bool, filler: Int = 3) -> (bytes: [UInt8], codesEnd: Int) {
        let packed = packBits(data)
        if stored { return (bigEndian32(-(packed.count + 4)) + packed, packed.count + 4) }
        var counts = [Int](repeating: 0, count: 256)
        for byte in packed { counts[Int(byte)] += 1 }
        let values = (0..<256).filter { counts[$0] > 0 }.sorted { counts[$0] != counts[$1] ? counts[$0] > counts[$1] : $0 < $1 }
        var rank = [Int](repeating: 0, count: 256)
        for (index, value) in values.enumerated() { rank[value] = index }
        var bits: [Bool] = []
        for byte in packed {
            let (length, value) = code(rank: rank[Int(byte)])
            for shift in stride(from: length - 1, through: 0, by: -1) { bits.append(value >> shift & 1 == 1) }
        }
        var codes = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (index, bit) in bits.enumerated() where bit { codes[index / 8] |= 0x80 >> UInt8(index % 8) }
        let header = [UInt8(packed.count >> 8 & 0xFF), UInt8(packed.count & 0xFF), UInt8(values.count >> 8), UInt8(values.count & 0xFF)]
        let body = [UInt8(packed.count >> 24 & 0xFF), UInt8(packed.count >> 16 & 0xFF)] + header + values.map { UInt8($0) } + codes
        let size = 4 + body.count + filler
        return (bigEndian32(size) + body + [UInt8](repeating: 0xA5, count: filler), 4 + body.count)
    }

    /// `data` in blocks of `blockSize`, those whose indexes are in `stored` stored.
    static func stream(_ data: [UInt8], blockSize: Int = 32767, stored: Set<Int> = []) -> [UInt8] {
        stride(from: 0, to: data.count, by: blockSize).enumerated().flatMap { index, start in
            block(data[start..<min(start + blockSize, data.count)], stored: stored.contains(index)).bytes
        }
    }
}

@Suite struct StuffItFixedHuffmanDecoderTests {
    /// Text-like bytes with runs (seed 0x5113_0006), and every byte value: all 256 ranks.
    static let data: [UInt8] = {
        var rng = SplitMix64(seed: 0x5113_0006)
        var data: [UInt8] = Array(0...255)
        let words = ["the ", "fixed ", "Huffman ", "StuffIt ", "code\r", "of ", "a "].map { Array($0.utf8) }
        while data.count < 80000 {
            switch rng.next() % 8 {
            case 0: data += [UInt8](repeating: UInt8(truncatingIfNeeded: rng.next()), count: Int(rng.next() % 300) + 2)
            case 1: data.append(UInt8(truncatingIfNeeded: rng.next()))
            default: data += words[Int(rng.next() % UInt64(words.count))]
            }
        }
        return data
    }()

    /// Three blocks, the second stored.
    static let stream = StuffItFixedHuffmanWriter.stream(data, stored: [1])

    static func decode(_ stream: [UInt8], size: Int, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true) throws(BytesError) -> [UInt8] {
        var decoder = StuffItFixedHuffmanDecoder()
        decoder.reset(decodedSize: size)
        return try stuffItClassicDecode(stream, chunk: chunk, room: room, finishes: finishes, with: &decoder)
    }

    @Test func wholeAndChunked() throws {
        for (chunk, room) in [(Int.max, 1 << 16), (1, 7), (7, 1000), (1000, 1), (300, 129)] {
            #expect(try Self.decode(Self.stream, size: Self.data.count, chunk: chunk, room: room) == Self.data)
            #expect(try Self.decode(Self.stream, size: Self.data.count, chunk: chunk, room: room, finishes: false) == Self.data)
        }
        // Without a size, the input's end between blocks ends it.
        #expect(try Self.decode(Self.stream, size: .max) == Self.data)
        #expect(try Self.decode(Self.stream, size: .max, chunk: 5, room: 77) == Self.data)
    }

    /// Small blocks: runs and literals cut across block ends, every kind of block in a row, one byte value per block.
    @Test func smallBlocks() throws {
        let data = Array(Self.data.prefix(5000))
        for blockSize in [1, 2, 3, 7, 130, 1000] {
            let stream = StuffItFixedHuffmanWriter.stream(data, blockSize: blockSize, stored: Set(stride(from: 0, to: 6000, by: 3)))
            #expect(try Self.decode(stream, size: data.count) == data, "blocks of \(blockSize)")
            #expect(try Self.decode(stream, size: data.count, chunk: 1, room: 3) == data, "blocks of \(blockSize)")
        }
        #expect(try Self.decode([], size: 0) == [])
    }

    /// Through ``Decompressor`` as method 6.
    @Test func decompressor() throws {
        #expect(StuffItCoding(method: 6) == .fixedHuffman)
        var decompressor = Decompressor()
        for decodedSize in [Self.data.count, nil] {
            try decompressor.reset(for: .stuffIt(.fixedHuffman, decodedSize: decodedSize))
            let decoded = try decompressor.decompressAll(Self.stream.span.bytes, maximumSize: Self.data.count, decodedSize: decodedSize)
            #expect(decoded == Self.data)
        }
    }

    /// Every cut of a two-block stream: cut before the last code it throws; after it (in the filler), the size ends it.
    @Test func truncated() throws {
        let data = Array(Self.data.prefix(3000))
        let first = StuffItFixedHuffmanWriter.block(data[..<1500], stored: false)
        let second = StuffItFixedHuffmanWriter.block(data[1500...], stored: false, filler: 40)
        let stream = first.bytes + second.bytes
        let codesEnd = first.bytes.count + second.codesEnd
        for cut in 0..<stream.count {
            let piece = Array(stream[..<cut])
            for (chunk, finishes) in [(Int.max, true), (13, false)] {
                if cut < codesEnd {
                    #expect(throws: BytesError.insufficientData) { _ = try Self.decode(piece, size: data.count, chunk: chunk, finishes: finishes) }
                } else {
                    #expect(try Self.decode(piece, size: data.count, chunk: chunk, finishes: finishes) == data)
                }
            }
        }
    }

    @Test func malformed() throws {
        let valid = StuffItFixedHuffmanWriter.block(Array("abcabcabc".utf8)[...], stored: false, filler: 0).bytes
        var cases: [[UInt8]] = [
            [0, 0, 0, 0], // a size of 0
            [0xFF, 0xFF, 0xFF, 0xFE], // a stored size of 2
            [0, 0, 0, 10, 0, 0, 0, 1, 0, 0], // no byte values
            [0, 0, 0, 20, 0, 0, 0, 1, 1, 1] + [UInt8](repeating: 0, count: 257), // 257 byte values
            [0, 0, 0, 11, 0, 0, 0, 1, 0, 2, 0x41, 0x42], // a size short of its values
            // Code 8190 (no code), and rank 2's code with 2 values.
            [0, 0, 0, 14, 0, 0, 0, 1, 0, 2, 0x00, 0x41, 0xFF, 0xF0],
            [0, 0, 0, 13, 0, 0, 0, 1, 0, 2, 0x00, 0x41, 0x30],
        ]
        // Codes past their block: a block a byte short.
        var short = valid
        short[3] -= 1
        cases.append(Array(short.dropLast()))
        for stream in cases {
            #expect(throws: BytesError.invalidValue, "\(stream.prefix(12))") { _ = try Self.decode(stream, size: 100) }
            #expect(throws: BytesError.invalidValue, "\(stream.prefix(12))") { _ = try Self.decode(stream, size: 100, chunk: 1, finishes: false) }
        }
        #expect(try Self.decode(valid, size: 9) == Array("abcabcabc".utf8))
    }

    /// A call that throws in a later block's codes has rebuilt the lookup for that block: the next call, given the
    /// first block's codes again, throws too (rather than decoding them with the wrong table), until a reset.
    @Test func latches() throws {
        var rng = SplitMix64(seed: 3)
        let first = (0..<3000).map { _ in UInt8(65 + rng.next() % 6) }
        // The same number of values as the first block, other ones: its table decodes the first block's codes silently wrong.
        let second = (0..<3000).map { _ in UInt8(97 + rng.next() % 6) }
        let one = StuffItFixedHuffmanWriter.block(first[...], stored: false)
        var two = StuffItFixedHuffmanWriter.block(second[...], stored: false)
        // Block 2's first codes: 8191, no code.
        let codes = 10 + (Int(two.bytes[8]) << 8 | Int(two.bytes[9]))
        two.bytes.replaceSubrange(codes..<(codes + 8), with: repeatElement(0xFF, count: 8))
        let stream = one.bytes + two.bytes
        var decoder = StuffItFixedHuffmanDecoder()
        decoder.reset(decodedSize: first.count + second.count)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 16)
        defer { buffer.deallocate() }
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress = try stream.span.bytes.extracting(..<(one.codesEnd / 2)).withUnsafeBytes { input throws(BytesError) in
            try decoder.decompress(RawSpan(_unsafeBytes: input), into: &span)
        }
        _ = span.finalize(for: buffer)
        let rest = Array(stream[progress.consumed...])
        let errors = errorsOfCalls([rest, Array(stream[progress.consumed..<one.codesEnd])], with: &decoder)
        #expect(errors == [.invalidValue, .invalidValue])
        decoder.reset(decodedSize: first.count)
        let again = try stuffItClassicDecode(one.bytes, with: &decoder)
        #expect(again == first)
    }

    @Test(.timeLimit(.minutes(1))) func randomInput() {
        var decoder = StuffItFixedHuffmanDecoder()
        stuffItCheckRandomStreams(seed: 0x5113_0106, with: &decoder) { $0.reset(decodedSize: $1) }
    }

    /// StuffIt-Go's three method-6 forks (two coded, one with a stored block), checked by CRC and against the same
    /// forks stored with method 0, whole and trickled.
    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffItClassicCorpus.forks(method: 6, in: ["StuffIt-Go/v1-fhf-faster.sit"])
        let stored = try StuffItClassicCorpus.forks(method: 0, in: ["StuffIt-Go/v1-nocompression.sit"]).filter { $0.fork.size > 0 }
        #expect(forks.count == 3)
        #expect(forks.map(\.fork.size) == stored.map(\.fork.size))
        var decoder = StuffItFixedHuffmanDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder) { $0.reset(decodedSize: $1.size) }
        StuffItClassicCorpus.check(forks, chunk: 1, room: 7, finishes: false, with: &decoder) { $0.reset(decodedSize: $1.size) }
        for (fork, plain) in zip(forks, stored) {
            decoder.reset(decodedSize: fork.fork.size)
            #expect(try stuffItClassicDecode(fork.packed, with: &decoder) == plain.packed, "\(fork.name)")
        }
    }
}
