import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Testing

// LZ4Encoder: its blocks read sequence by sequence against the format's rules, and decoded by Bytes', Compression's, and the `lz4` tool's decoders. (liblz4's block
// functions decode them in the benchmarks' setup.)

@Suite struct LZ4EncoderTests {
    /// Encodes `data` with `capacity` bytes of room in a larger buffer, checking that nothing past the room is written.
    static func encode(_ data: [UInt8], _ framing: LZ4Encoder.Framing, capacity: Int? = nil, encoder: inout LZ4Encoder) -> Result<[UInt8], BytesError> {
        let capacity = capacity ?? LZ4Encoder.maximumCompressedSize(forByteCount: data.count, framing: framing)
        var buffer = [UInt8](repeating: 0xA5, count: capacity + 64)
        let result: Result<Int, BytesError> = buffer.withUnsafeMutableBytes { bytes in
            let room = UnsafeMutableRawBufferPointer(rebasing: bytes[..<capacity])
            var output = OutputRawSpan(buffer: room, initializedCount: 0)
            do throws(BytesError) {
                try encoder.compressAll(data.span.bytes, into: &output, framing: framing)
                return .success(output.finalize(for: room))
            } catch {
                return .failure(error)
            }
        }
        #expect(buffer[capacity...].allSatisfy { $0 == 0xA5 }, "\(data.count) bytes, room for \(capacity): written past it")
        return result.map { Array(buffer[..<$0]) }
    }

    /// What's wrong with a raw block that decodes to `size` bytes, by the format's rules for encoders: the last 5 bytes are literals, the last match starts 12 bytes
    /// before the end at the latest, and offsets reach from 1 back to the start. Each block of a linked stream has `history` bytes before it.
    static func problem(_ block: ArraySlice<UInt8>, size: Int, history: Int = 0) -> String? {
        var at = block.startIndex, position = 0
        func length(_ code: Int) -> Int? {
            guard code == 15 else { return code }
            var total = 15
            while at < block.endIndex {
                let byte = Int(block[at])
                at += 1
                total += byte
                if byte != 255 { return total }
            }
            return nil
        }
        while at < block.endIndex {
            let token = Int(block[at])
            at += 1
            guard let literals = length(token >> 4), literals <= block.endIndex - at else { return "literals past the end" }
            at += literals
            position += literals
            if at == block.endIndex {
                if token & 15 != 0 { return "a match length in the last token" }
                if position != size { return "\(position) bytes, not \(size)" }
                return literals >= min(5, size) ? nil : "\(literals) last literals"
            }
            guard block.endIndex - at >= 2 else { return "an offset past the end" }
            let offset = Int(block[at]) | Int(block[at + 1]) << 8
            at += 2
            guard offset >= 1, offset <= position + history else { return "offset \(offset) at \(position)" }
            guard position + 12 <= size else { return "a match at \(position) of \(size)" }
            guard let match = length(token & 15) else { return "a match length past the end" }
            position += match + 4
        }
        return "no last literals"
    }

    /// Encodes `data` in every framing, and decodes it with every decoder there is for it.
    static func check(_ data: [UInt8], encoder: inout LZ4Encoder, _ name: @autoclosure () -> String) throws {
        let raw = try encode(data, .raw, encoder: &encoder).get()
        #expect(problem(raw[...], size: data.count) == nil, "\(name()): \(problem(raw[...], size: data.count) ?? "")")
        #expect(lz4DecodeRaw(raw, decodedSize: data.count) == .success(data), "\(name()): raw")

        let apple = try encode(data, .apple, encoder: &encoder).get()
        #expect(lz4DecodeFramed(apple, capacity: data.count) == .success(data), "\(name()): bv41")
        var rest = apple[...], decoded = 0
        while rest.count > 4 {
            let header = try rest.withUnsafeBytes { try AppleBlock(Array($0.prefix(12))) }
            if header.isCompressed {
                #expect(header.payload < header.decoded - 4, "\(name()): a block longer than stored")
                let found = problem(rest.dropFirst(12).prefix(header.payload), size: header.decoded, history: decoded)
                #expect(found == nil, "\(name()): \(found ?? "")")
            }
            #expect(header.decoded == min(data.count - decoded, 1 << 16), "\(name()): a block of \(header.decoded)")
            decoded += header.decoded
            rest = rest.dropFirst(header.size)
        }
        #expect(Array(rest) == Array("bv4$".utf8) && decoded == data.count, "\(name()): the end")

        let frame = try encode(data, .frame, encoder: &encoder).get()
        #expect(try StreamedDecoding.whole(frame, .lz4Frame, capacity: data.count) == data, "\(name()): .lz4")

        if AppleCompression.isAvailable, !data.isEmpty {
            #expect(AppleCompression.decode(raw, capacity: data.count, .lz4Raw) == data, "\(name()): raw, Compression")
            #expect(AppleCompression.decode(apple, capacity: data.count + 1, .lz4) == data, "\(name()): bv41, Compression")
        }
    }

    /// A `bv41` or `bv4-` block's header.
    struct AppleBlock {
        var isCompressed: Bool
        var decoded: Int
        var payload: Int
        var size: Int { (isCompressed ? 12 : 8) + payload }

        init(_ bytes: [UInt8]) throws {
            func word(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
            isCompressed = bytes.starts(with: Array("bv41".utf8))
            try #require(isCompressed || bytes.starts(with: Array("bv4-".utf8)))
            decoded = word(4)
            payload = isCompressed ? word(8) : decoded
        }
    }

    static let sizes = Array(0...90) + [255, 256, 270, 271, 272, 525, 1000, 4095, 4096, 4097, 16_383, 16_384, 16_385, 32_767, 32_768, 32_769, 65_535, 65_536, 65_537,
                                        65_560, 131_071, 131_072, 131_073, 200_000]

    @Test("Every size's edges, in every framing, by every decoder", arguments: 0..<7)
    func sizes(kind: Int) throws {
        var encoder = LZ4Encoder()
        for size in Self.sizes {
            // The LZBITMAP tests' kinds (one byte, short periods, text, …), a mix, and random bytes, which don't compress.
            let data = kind < 5 ? LZBitmapDecoderTests.content(kind, size: size) : kind == 5 ? LZSamples.mixed(size, seed: UInt64(size)) : LZSamples.random(size, seed: UInt64(size))
            try Self.check(data, encoder: &encoder, "kind \(kind), \(size) bytes")
        }
    }

    @Test("Repeats from every distance around the farthest a match reaches, where the table's 16 bits come round")
    func distances() throws {
        var encoder = LZ4Encoder()
        for distance in [1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 255, 4096, 65_534, 65_535, 65_536, 65_537, 131_072] {
            let pattern = LZSamples.random(distance, seed: UInt64(distance))
            var data: [UInt8] = []
            while data.count < max(3 * distance, 1000) { data += pattern }
            for index in stride(from: 13, to: data.count, by: 997) { data[index] ^= 0x5A }
            try Self.check(data, encoder: &encoder, "distance \(distance)")
            let raw = try Self.encode(data, .raw, encoder: &encoder).get()
            #expect((raw.count < data.count * 3 / 4) == (distance <= 65_535), "distance \(distance): \(raw.count) of \(data.count) bytes")
        }
    }

    /// Runs, copies, and literals of every length in every mix, for one encoder; 4,000 inputs in LZ4EncoderBulkTests.
    @Test("Runs and copies")
    func runs() throws { try Self.checkRuns(inputs: 150) }

    static func checkRuns(inputs: Int) throws {
        var generator = SplitMix64(seed: 4)
        var encoder = LZ4Encoder()
        for input in 0..<inputs {
            let size = Int.random(in: input % 8 == 0 ? 60_000...140_000 : 1...9000, using: &generator)
            var data: [UInt8] = []
            data.reserveCapacity(size + 2000)
            while data.count < size {
                let count = Int.random(in: 1...(Int.random(in: 0..<12, using: &generator) == 0 ? 600 : 24), using: &generator)
                switch Int.random(in: 0..<4, using: &generator) {
                case 0: data += repeatElement(UInt8.random(in: 0...3, using: &generator), count: count)
                case 1 where data.count > 64, 2 where data.count > 64:
                    let distance = Int.random(in: 1...min(data.count, 66_000), using: &generator)
                    for _ in 0..<count { data.append(data[data.count - distance]) }
                default: for _ in 0..<count { data.append(UInt8.random(in: 0...255, using: &generator)) }
                }
            }
            data.removeLast(data.count - size)
            try check(data, encoder: &encoder, "input \(input), \(size) bytes")
        }
    }

    @Test("Succeeds with exactly the room it needs, and with any more, writing the same; fails with less", arguments: [LZ4Encoder.Framing.raw, .apple, .frame])
    func capacities(framing: LZ4Encoder.Framing) throws {
        var encoder = LZ4Encoder()
        let inputs = [[], [7], LZSamples.random(11, seed: 1), LZSamples.random(300, seed: 2), LZSamples.mixed(700, seed: 3), [UInt8](repeating: 9, count: 2000),
                      LZBitmapDecoderTests.content(3, size: 900), LZSamples.random(40, seed: 5) + [UInt8](repeating: 1, count: 600) + LZSamples.random(40, seed: 6)]
        for data in inputs {
            let whole = try Self.encode(data, framing, encoder: &encoder).get()
            #expect(whole.count <= LZ4Encoder.maximumCompressedSize(forByteCount: data.count, framing: framing))
            for capacity in 0...(whole.count + 50) {
                let result = Self.encode(data, framing, capacity: capacity, encoder: &encoder)
                #expect(result == (capacity < whole.count ? .failure(.insufficientCapacity) : .success(whole)), "\(data.count) bytes in \(capacity) of \(whole.count)")
            }
        }
    }

    /// What a `decmpfs` chunk of types 15 and 16 takes: 64 KiB, its stream at most 65,548 bytes (stored), and any that's smaller than the chunk one block.
    @Test("A 64 KiB chunk: one block, or stored when it doesn't shrink")
    func chunks() throws {
        var encoder = LZ4Encoder()
        let random = LZSamples.random(1 << 16, seed: 8)
        let stored = try Self.encode(random, .apple, encoder: &encoder).get()
        #expect(stored.count == 65_548 && stored.count == LZ4Encoder.maximumCompressedSize(forByteCount: 1 << 16, framing: .apple))
        #expect(stored.starts(with: Array("bv4-".utf8)))
        let text = LZSamples.mixed(1 << 16, seed: 9)
        let encoded = try Self.encode(text, .apple, encoder: &encoder).get()
        #expect(encoded.count < text.count && encoded.starts(with: Array("bv41".utf8)))
        #expect(encoded.suffix(4).elementsEqual(Array("bv4$".utf8)))
        // With less room than the chunk, as a writer that stores it raw otherwise would give: the same bytes or none.
        #expect(Self.encode(text, .apple, capacity: text.count - 1, encoder: &encoder) == .success(encoded))
        #expect(Self.encode(random, .apple, capacity: random.count, encoder: &encoder) == .failure(.insufficientCapacity))
    }

    @Test("The lz4 tool reads the frames", .enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed (brew install lz4)"))
    func frames() throws { try Self.checkFrames([0, 1, 13, 1000, 65_536, 65_537, 300_000, 1_100_000]) }

    static func checkFrames(_ sizes: [Int]) throws {
        var encoder = LZ4Encoder()
        for size in sizes {
            for data in [LZSamples.mixed(size, seed: UInt64(size)), LZSamples.random(size, seed: UInt64(size))] {
                let frame = try encode(data, .frame, encoder: &encoder).get()
                #expect(try ReferenceTools.lz4Decode(frame) == data, "\(size) bytes")
                #expect(try StreamedDecoding.whole(frame, .lz4Frame, capacity: size) == data, "\(size) bytes")
            }
        }
    }
}

@Suite(.bulk) struct LZ4EncoderBulkTests {
    @Test func runs() throws { try LZ4EncoderTests.checkRuns(inputs: 4000) }

    /// Frames of several blocks of 4 MiB.
    @Test(.enabled(if: ReferenceTools.lz4 != nil, "lz4 isn't installed"))
    func frames() throws { try LZ4EncoderTests.checkFrames([4 << 20, 4 << 20 + 1, 9_000_001]) }

    @Test("The corpus, as 64 KiB chunks and whole")
    func corpus() throws {
        var encoder = LZ4Encoder()
        for (name, bytes) in samples() {
            try LZ4EncoderTests.check(bytes, encoder: &encoder, name)
            for start in stride(from: 0, to: bytes.count, by: 1 << 16) {
                try LZ4EncoderTests.check(Array(bytes[start..<min(start + 1 << 16, bytes.count)]), encoder: &encoder, "\(name) at \(start)")
            }
        }
    }
}
