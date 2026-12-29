import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Testing

// Messages (RFC 7692) against zlib, which plays the other end: what either writes the other must read, with and without
// history between messages, in any pieces, and damaged messages must be refused when zlib refuses them.

/// The other end of a connection: zlib's streams, with what a WebSocket library does around them.
final class ZlibMessages {
    private var deflater = z_stream()
    private var inflater = z_stream()
    let keepsHistory: Bool

    init(windowBits: Int = 15, keepsHistory: Bool, level: Int32 = 6, strategy: Int32 = Z_DEFAULT_STRATEGY) {
        self.keepsHistory = keepsHistory
        // zlib's encoder takes no raw window of 8 bits; its decoder does.
        let bits = Int32(max(windowBits, 9))
        precondition(
            deflateInit2_(
                &deflater, level, Z_DEFLATED, -bits, 8, strategy, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
            ) == Z_OK
        )
        precondition(inflateInit2_(&inflater, -Int32(windowBits), ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
    }

    deinit {
        deflateEnd(&deflater)
        inflateEnd(&inflater)
    }

    /// A message, with an end of `flush`: `Z_SYNC_FLUSH` less its last four bytes, or `Z_FINISH` for a final block and the
    /// byte RFC 7692 has follow it (7.2.3.4).
    func compress(_ message: [UInt8], flush: Int32 = Z_SYNC_FLUSH) -> [UInt8] {
        // zlib refuses a second flush with nothing since the last.
        guard !message.isEmpty else { return [0x00] }
        var output = [UInt8](repeating: 0, count: message.count * 2 + 1000)
        var input = message
        let count = input.withUnsafeMutableBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                deflater.next_in = input.baseAddress
                deflater.avail_in = UInt32(input.count)
                deflater.next_out = output.baseAddress
                deflater.avail_out = UInt32(output.count)
                let result = deflate(&deflater, flush)
                precondition(result == (flush == Z_FINISH ? Z_STREAM_END : Z_OK) && deflater.avail_out > 0)
                return output.count - Int(deflater.avail_out)
            }
        }
        output.removeLast(output.count - count)
        if flush == Z_FINISH {
            output.append(0)
            deflateReset(&deflater)
        } else {
            precondition(output.suffix(4) == [0, 0, 0xFF, 0xFF])
            output.removeLast(4)
            if !keepsHistory { deflateReset(&deflater) }
        }
        return output
    }

    /// What a message decompresses to: `nil` if zlib finds it damaged or it ends within a block. (Without final blocks.)
    func decompress(_ message: [UInt8], capacity: Int) -> [UInt8]? {
        var input = message + [0, 0, 0xFF, 0xFF]
        var output = [UInt8](repeating: 0, count: capacity + 1)
        let count: Int? = input.withUnsafeMutableBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                inflater.next_in = input.baseAddress
                inflater.avail_in = UInt32(input.count)
                inflater.next_out = output.baseAddress
                inflater.avail_out = UInt32(output.count)
                let result = inflate(&inflater, Z_SYNC_FLUSH)
                // Whole: all used, right after a block (128 in `data_type`), at a byte's end.
                guard result == Z_OK, inflater.avail_in == 0, inflater.data_type & 0x87 == 0x80 else { return nil }
                return output.count - Int(inflater.avail_out)
            }
        }
        if count == nil || !keepsHistory { inflateReset(&inflater) }
        return count.map { Array(output[..<$0]) }
    }
}

extension DeflateMessageEncoder {
    /// A message in pieces that end at `cuts`.
    mutating func message(_ bytes: [UInt8], cuts: [Int] = [], flush: TransformFlush = .none) throws -> [UInt8] {
        var output: [UInt8] = []
        var start = 0
        for (index, end) in (cuts + [bytes.count]).enumerated() {
            let bound = Self.maximumCompressedByteCount(forByteCount: end - start)
            output += try [UInt8](unsafeUninitializedCapacity: bound) { buffer, count in
                var span = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                try compress(bytes.span.bytes.extracting(start..<end), into: &span, flush: index == cuts.count ? .finish : flush)
                count = span.finalize(for: UnsafeMutableRawBufferPointer(buffer))
            }
            start = end
        }
        return output
    }
}

extension DeflateMessageDecoder {
    /// A message shown `piece` bytes at a time, or in `pieces`, to rooms of `room`.
    mutating func message(_ bytes: [UInt8], piece: Int = .max, pieces: [Int] = [], room: Int = 1 << 16) throws -> [UInt8] {
        // Where each of `pieces` ends.
        let ends = pieces.reduce(into: []) { ends, count in ends.append((ends.last ?? 0) + count) }
        var output: [UInt8] = []
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: room, alignment: 1)
        defer { buffer.deallocate() }
        var start = 0
        while true {
            let end = ends.first { $0 > start } ?? (piece >= bytes.count - start ? bytes.count : start + piece)
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress = try decompress(bytes.span.bytes.extracting(start..<end), into: &span, flush: end == bytes.count ? .finish : .none)
            #expect(progress.produced == span.byteCount && progress.consumed <= end - start)
            let count = span.finalize(for: buffer)
            output.append(contentsOf: buffer[..<count])
            start += progress.consumed
            switch progress.status {
            case .finished:
                #expect(start == bytes.count)
                return output
            case .needsInput:
                #expect(start == end && end < bytes.count)
            case .needsOutput:
                #expect(count == room)
            }
        }
    }
}

enum MessageSamples {
    /// A JSON-like message of `count` bytes.
    static func json(_ count: Int, _ generator: inout SplitMix64) -> [UInt8] {
        let words = ["the", "market", "opened", "higher", "today", "after", "results", "from", "several", "companies"]
        var text: [UInt8] = []
        while text.count < count {
            let value = generator.next()
            text += Array("{\"type\":\"\(words[Int(value % 10)])\",\"id\":\(value >> 40),\"text\":\"\(words[Int(value >> 8 % 10)]) \(words[Int(value >> 16 % 10)])\"}".utf8)
        }
        return Array(text.prefix(count))
    }

    /// A message of any kind, `count` bytes long.
    static func any(_ count: Int, _ generator: inout SplitMix64) -> [UInt8] {
        switch generator.next() % 8 {
        case 0: generator.packedBytes(count)
        case 1: SampleBytes.mixed(count, seed: generator.next())
        case 2: SampleBytes.periodic(count, period: 1 + Int(generator.next() % 300), seed: generator.next())
        case 3: [UInt8](repeating: UInt8(truncatingIfNeeded: generator.next()), count: count)
        // From 128 on, with codes of 8 and 9 bits, and few symbols.
        case 4: (0..<count).map { _ in 0x78 + UInt8(generator.next() % 40) }
        case 5: SampleBytes.text(count, seed: generator.next())
        default: json(count, &generator)
        }
    }

    /// A size that's mostly small, now and then empty or long.
    static func size(_ generator: inout SplitMix64) -> Int {
        let value = Int(generator.next() >> 32)
        switch generator.next() % 16 {
        case 0: return 0
        case 1: return value % 60_000
        case 2, 3, 4: return value % 5000
        case 5, 6, 7: return value % 600
        default: return value % 130
        }
    }

    static func cuts(_ count: Int, _ generator: inout SplitMix64) -> [Int] {
        guard generator.next() % 3 == 0 else { return [] }
        return (0..<Int(generator.next() % 5)).map { _ in Int(generator.next() % UInt64(count + 1)) }.sorted()
    }
}

@Suite struct DeflateMessageTests {
    // MARK: - RFC 7692's examples

    static let hello = Array("Hello".utf8)

    /// 7.2.3: one block, with the window, stored, final, two blocks, and the empty message.
    @Test func decodesTheExamples() throws {
        var decoder = DeflateMessageDecoder()
        let whole: [UInt8] = [0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]
        #expect(try decoder.message(whole) == Self.hello)
        #expect(try decoder.message(whole, piece: 3) == Self.hello)
        #expect(try decoder.message([0xF2, 0x00, 0x11, 0x00, 0x00]) == Self.hello)
        #expect(try decoder.message([0x00, 0x05, 0x00, 0xFA, 0xFF, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00]) == Self.hello)
        #expect(try decoder.message([0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x00]) == Self.hello)
        #expect(try decoder.message([0xF2, 0x48, 0x05, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xCA, 0xC9, 0xC9, 0x07, 0x00]) == Self.hello)
        #expect(try decoder.message([0x00]) == [])
        // Not in the RFC: no byte at all, and a final block without the byte after it.
        #expect(try decoder.message([]) == [])
        #expect(try decoder.message([0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]) == Self.hello)
        #expect(try decoder.message([0xF2, 0x00, 0x11, 0x00, 0x00]) == Self.hello)
    }

    @Test(arguments: 1...3)
    func encodesTheExamples(level: Int) throws {
        var encoder = DeflateMessageEncoder(level: level)
        #expect(try encoder.message([]) == [0x00])
        #expect(try encoder.message(Self.hello) == [0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])
        // The RFC has a literal and a match of 4 here; one match of 5 is as good.
        #expect(try encoder.message(Self.hello) == [0x02, 0x13, 0x00, 0x00])
        #expect(try encoder.message([]) == [0x00])
        encoder.reset()
        #expect(try encoder.message(Self.hello) == [0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])
    }

    // MARK: - Both ways with zlib

    static let configurations = [1, 2, 3].flatMap { level in [true, false].map { (level, $0) } }

    /// Connections' worth of messages of every kind and size, cut anywhere: ours to zlib and to us, zlib's to us.
    static func checkConnection(level: Int, keepsHistory: Bool, windowBits: Int = 15, messages: Int, seed: UInt64) throws {
        var generator = SplitMix64(seed: seed)
        var encoder = DeflateMessageEncoder(level: level, windowBits: windowBits, keepsHistory: keepsHistory)
        var decoder = DeflateMessageDecoder(windowBits: windowBits, keepsHistory: keepsHistory)
        // zlib's own window is 9 bits at least.
        var theirs = DeflateMessageDecoder(windowBits: max(windowBits, 9), keepsHistory: keepsHistory)
        let zlib = ZlibMessages(
            windowBits: windowBits, keepsHistory: keepsHistory, level: Int32(1 + seed % 9), strategy: seed % 4 == 3 ? Z_FIXED : Z_DEFAULT_STRATEGY
        )
        for index in 0..<messages {
            let message = MessageSamples.any(MessageSamples.size(&generator), &generator)
            let cuts = MessageSamples.cuts(message.count, &generator)
            let label: Comment = "message \(index), \(message.count) bytes, cuts \(cuts), seed \(seed)"
            let compressed = try encoder.message(message, cuts: cuts, flush: generator.next() % 2 == 0 ? .none : .flush)
            #expect(compressed.count <= message.count + message.count >> 10 + 96 * (cuts.count + 1), label)
            #expect(zlib.decompress(compressed, capacity: message.count) == message, label)
            let piece = generator.next() % 2 == 0 ? Int.max : 1 + Int(generator.next() % 700)
            let room = generator.next() % 2 == 0 ? 1 << 16 : 1 + Int(generator.next() % 900)
            #expect(try decoder.message(compressed, piece: piece, room: room) == message, "\(label), \(piece), \(room)")
            let theirMessage = zlib.compress(message, flush: generator.next() % 8 == 0 ? Z_FINISH : Z_SYNC_FLUSH)
            #expect(try theirs.message(theirMessage, piece: piece, room: room) == message, "zlib's \(label), \(piece), \(room)")
        }
    }

    @Test(arguments: configurations)
    func exchangesMessagesWithZlib(level: Int, keepsHistory: Bool) throws {
        for seed: UInt64 in 0..<4 {
            try Self.checkConnection(level: level, keepsHistory: keepsHistory, messages: 40, seed: seed)
        }
    }

    /// Smaller windows: zlib, told of the same one, refuses matches from further back.
    @Test(arguments: 8...14)
    func keepsWithinSmallerWindows(windowBits: Int) throws {
        for level in 1...3 {
            try Self.checkConnection(level: level, keepsHistory: true, windowBits: windowBits, messages: 25, seed: UInt64(windowBits))
        }
    }

    /// Every size up to a few hundred bytes, where the block types, literal groups, and the last bytes' loads change.
    static func checkSizes(_ sizes: some Sequence<Int>, level: Int) throws {
        var generator = SplitMix64(seed: 5)
        let zlib = ZlibMessages(keepsHistory: false)
        var encoder = DeflateMessageEncoder(level: level, keepsHistory: false)
        var decoder = DeflateMessageDecoder(keepsHistory: false)
        for size in sizes {
            for message in [MessageSamples.json(size, &generator), generator.packedBytes(size), [UInt8](repeating: 0x90, count: size)] {
                let compressed = try encoder.message(message)
                #expect(zlib.decompress(compressed, capacity: size) == message, "\(size)")
                #expect(try decoder.message(compressed, room: max(size, 1)) == message, "\(size)")
            }
        }
    }

    @Test(arguments: 1...3)
    func compressesEverySize(level: Int) throws {
        try Self.checkSizes(0...330, level: level)
    }

    /// Runs of literals past the 511 of a sequence, blocks past 65,535 bytes, and a piece longer than the window.
    @Test(arguments: configurations)
    func compressesLongMessages(level: Int, keepsHistory: Bool) throws {
        var generator = SplitMix64(seed: 9)
        // Bytes of 7 bits: no matches, but codes shorter than a byte.
        let literals = generator.packedBytes(70_000).map { $0 & 0x7F }
        let runs = (0..<40).flatMap { literals[($0 * 1000)..<($0 * 1000 + 505 + $0)] + literals[0..<40] }
        let messages = [literals, runs, MessageSamples.json(200_000, &generator), generator.packedBytes(140_000), [UInt8](repeating: 7, count: 300_000)]
        let zlib = ZlibMessages(keepsHistory: keepsHistory)
        var encoder = DeflateMessageEncoder(level: level, keepsHistory: keepsHistory)
        var decoder = DeflateMessageDecoder(keepsHistory: keepsHistory)
        for (index, message) in (messages + messages).enumerated() {
            let compressed = try encoder.message(message, cuts: index == 2 ? [1, 60_000, 60_001] : [])
            #expect(compressed.count <= DeflateMessageEncoder.maximumCompressedByteCount(forByteCount: message.count) + 288)
            #expect(zlib.decompress(compressed, capacity: message.count) == message, "\(index)")
            #expect(try decoder.message(compressed) == message, "\(index)")
        }
    }

    // MARK: - Pieces

    /// A byte at a time into rooms of a byte: every place to stop and go on, in every block type.
    @Test func decodesTrickledMessages() throws {
        var generator = SplitMix64(seed: 3)
        var decoder = DeflateMessageDecoder()
        let zlib = ZlibMessages(keepsHistory: true)
        let messages = [MessageSamples.json(3000, &generator), generator.packedBytes(500), [], Self.hello, [UInt8](repeating: 1, count: 2000)]
        for (piece, room) in [(1, 1), (1, 1000), (1000, 1), (2, 3), (63, 65), (65, 64)] {
            for message in messages {
                #expect(try decoder.message(zlib.compress(message), piece: piece, room: room) == message, "\(piece), \(room)")
            }
        }
    }

    /// The last piece fills what the decoder keeps of a message's input, the end's four bytes go past that, and the room ends before they're used.
    @Test func endsWithTheCarryFull() throws {
        // Matches of 258 bytes, each in few bits: any room is soon full.
        let message = [UInt8](repeating: 7, count: 700_000), compressed = ZlibMessages(keepsHistory: true).compress(message)
        #expect(compressed.count > 500)
        for last in 366...386 {
            for room in [259, 700, 5000] {
                var decoder = DeflateMessageDecoder()
                let first = compressed.count - last
                #expect(try decoder.message(compressed, pieces: [first, last], room: room) == message, "\(last), \(room)")
            }
        }
        // As a peer that means harm has it: with a code of its own, and nothing after its matches.
        for last in 370...384 {
            for first in [15, 16] {
                var decoder = DeflateMessageDecoder()
                let start: [UInt8] = [0xEC, 0xC0, 0x81, 0, 0, 0, 0, 0x80, 0x20, 0xD6, 0xFD, 0x25, 0x16, 0xA9, 0, 0]
                #expect(throws: BytesError.self) {
                    _ = try decoder.message(start.prefix(first) + [UInt8](repeating: 0, count: last), pieces: [first, last], room: 512)
                }
            }
        }
    }

    /// A header as long as they come, a byte at a time: all symbols have codes, and their lengths have the longest.
    @Test func decodesTrickledLongHeaders() throws {
        let literals = [UInt8](0...225), message = Self.longHeader(literals)
        #expect(message.count > 261 + literals.count)
        #expect(ZlibMessages(keepsHistory: true).decompress(message, capacity: 1000) == literals)
        for piece in [1, 2, 7, 15, 16, 17, 100, 260, 261, 262, 1000] {
            for room in [1, 1000] {
                var decoder = DeflateMessageDecoder()
                for index in 0..<3 { #expect(try decoder.message(message, piece: piece, room: room) == literals, "\(piece), \(room), \(index)") }
            }
        }
        // One that stops short is still refused at its end, wherever that is.
        for count in stride(from: 1, to: 262, by: 3) {
            var decoder = DeflateMessageDecoder()
            #expect(throws: BytesError.self) { _ = try decoder.message([UInt8](message[..<count]), piece: 1) }
        }
    }

    /// A dynamic block whose literal codes have 8 bits up to 225 and 9 after, each length written in 7 bits; then an empty stored block's `00`.
    static func longHeader(_ literals: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [], count = 0
        func put(_ value: Int, _ width: Int) {
            for bit in 0..<width {
                if count % 8 == 0 { bytes.append(0) }
                bytes[count / 8] |= UInt8(value >> bit & 1) << (count % 8)
                count += 1
            }
        }
        func code(_ value: Int, _ width: Int) { for bit in (0..<width).reversed() { put(value >> bit & 1, 1) } }
        put(0b100, 3)
        put(29, 5)
        put(0, 5)
        put(15, 4)
        // Lengths' codes, in RFC 1951's order: 18, 17, 16, 0, 1, 2 have 1 to 6 bits, 8 and 9 have 7.
        let widths = [18: 1, 17: 2, 16: 3, 0: 4, 1: 5, 2: 6, 8: 7, 9: 7]
        for symbol in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15] { put(widths[symbol] ?? 0, 3) }
        for symbol in 0..<286 { code(symbol < 226 ? 0b1111110 : 0b1111111, 7) }
        code(0b11110, 5)
        for literal in literals { code(literal < 226 ? Int(literal) : 452 + Int(literal) - 226, literal < 226 ? 8 : 9) }
        code(452 + 256 - 226, 9)
        put(0, 3)
        return bytes
    }

    /// After an error there's no message to keep: a connection that's closing gives its memory back.
    @Test func releasesMemoryAfterAnError() throws {
        var decoder = DeflateMessageDecoder()
        #expect(throws: BytesError.self) { _ = try decoder.message([0xFF, 0xFF, 0xFF]) }
        decoder.releaseMemory()
        #expect(throws: BytesError.invalidValue) { _ = try decoder.message(Self.hello) }
        decoder.reset()
        #expect(try decoder.message([0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]) == Self.hello)
    }

    /// Codes for distances past a smaller window are refused though the message has bytes there: with fixed codes and with a block's own.
    @Test(arguments: [Z_FIXED, Z_DEFAULT_STRATEGY]) func refusesDistancesPastTheWindow(strategy: Int32) {
        var generator = SplitMix64(seed: 12)
        let part = generator.packedBytes(700).map { $0 & 0x3F }, message = part + part + part
        let compressed = ZlibMessages(keepsHistory: true, strategy: strategy).compress(message)
        for windowBits in 8...15 {
            var decoder = DeflateMessageDecoder(windowBits: windowBits)
            #expect((try? decoder.message(compressed)) == (windowBits >= 10 ? message : nil), "\(windowBits)")
        }
    }

    // MARK: - Where the encoder's counts end

    /// Matches across the ends of blocks and of positions, among bytes that don't compress: a stored block has 65,535 at most.
    @Test(arguments: 1...3) func matchesAcrossBlocks(level: Int) throws {
        for start in [65_270, 65_276, 65_277, 65_278, 65_400, 65_534] {
            for length in [3, 200, 258, 600] {
                var generator = SplitMix64(seed: UInt64(start + length))
                var message = generator.packedBytes(140_000)
                for offset in 0..<length { message[start + offset] = message[start - 1000 + offset] }
                try Self.checkReadByZlib([message], level: level, "\(start), \(length)")
            }
        }
    }

    /// Messages that bring the encoder's positions right to their end, before it, and past it, each like the one before.
    @Test(arguments: 1...3) func matchesAcrossPositions(level: Int) throws {
        var generator = SplitMix64(seed: 13)
        let common = MessageSamples.json(900, &generator)
        for total in 65_530...65_540 {
            // (The first position is 1.)
            let first = generator.packedBytes(30_000), second = generator.packedBytes(total - 1 - 30_000 - 900)
            try Self.checkReadByZlib([first, second, common, common, second, common], level: level, "\(total)")
        }
    }

    static func checkReadByZlib(_ messages: [[UInt8]], level: Int, _ comment: Comment) throws {
        var encoder = DeflateMessageEncoder(level: level), decoder = DeflateMessageDecoder()
        let zlib = ZlibMessages(keepsHistory: true)
        for message in messages {
            let compressed = try encoder.message(message)
            // (Not in the expectation, which would describe all of it.)
            let isRead = zlib.decompress(compressed, capacity: message.count) == message, isOwn = try decoder.message(compressed) == message
            #expect(isRead && isOwn, comment)
        }
    }

    /// Trickled input is decoded as it comes, not searched again from its start: 400 KB, a byte a call.
    @Test(.timeLimit(.minutes(1)))
    func decodesTrickledLongMessages() throws {
        var generator = SplitMix64(seed: 4)
        let message = generator.packedBytes(400_000).map { $0 & 0x3F }
        let compressed = ZlibMessages(keepsHistory: true).compress(message)
        var decoder = DeflateMessageDecoder()
        #expect(try decoder.message(compressed, piece: 1) == message)
    }

    /// With `.flush`, the receiver can read everything so far.
    @Test func flushesShowWhatCameSoFar() throws {
        var encoder = DeflateMessageEncoder()
        var decoder = DeflateMessageDecoder()
        var generator = SplitMix64(seed: 6)
        for size in [1, 20, 700, 0, 40_000] {
            let piece = MessageSamples.json(size, &generator)
            let compressed = try [UInt8](unsafeUninitializedCapacity: 60_000) { buffer, count in
                var span = OutputRawSpan(buffer: UnsafeMutableRawBufferPointer(buffer), initializedCount: 0)
                try encoder.compress(piece.span.bytes, into: &span, flush: .flush)
                count = span.finalize(for: UnsafeMutableRawBufferPointer(buffer))
            }
            #expect(compressed.suffix(4) == [0, 0, 0xFF, 0xFF])
            var output = [UInt8](repeating: 0, count: 60_000)
            let progress = try output.withUnsafeMutableBytes { buffer in
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                return try decoder.decompress(compressed.span.bytes, into: &span, flush: .none)
            }
            #expect(progress == TransformProgress(consumed: compressed.count, produced: size, status: .needsInput))
            #expect(Array(output[..<size]) == piece)
        }
    }

    // MARK: - Errors

    /// A message cut anywhere either ends right after a block or is refused, as zlib has it.
    @Test func refusesTruncatedMessages() throws {
        var generator = SplitMix64(seed: 8)
        var encoder = DeflateMessageEncoder(level: 2, keepsHistory: false)
        let zlib = ZlibMessages(keepsHistory: false)
        for message in [MessageSamples.json(60, &generator), MessageSamples.json(900, &generator), generator.packedBytes(300), generator.packedBytes(40)] {
            for compressed in try [encoder.message(message), encoder.message(message, cuts: [message.count / 2], flush: .flush), zlib.compress(message)] {
                for count in 0..<compressed.count {
                    let cut = Array(compressed[..<count])
                    let expected = zlib.decompress(cut, capacity: message.count)
                    for piece in [Int.max, 1, 70] {
                        var decoder = DeflateMessageDecoder(keepsHistory: false)
                        let result = try? decoder.message(cut, piece: piece)
                        // A message that ends right after a block is accepted without its last byte, 00; so is an empty one.
                        let lenient = expected ?? zlib.decompress(cut + [0], capacity: message.count)
                        #expect(result == expected || result == lenient, "\(count) of \(compressed.count), \(piece)")
                    }
                }
            }
        }
    }

    @Test func truncationIsInsufficientData() throws {
        var decoder = DeflateMessageDecoder()
        #expect(throws: BytesError.insufficientData) { _ = try decoder.message([0x00, 0x09, 0x00, 0xF6, 0xFF, 0x48]) }
        // Until a reset, everything is refused.
        #expect(throws: BytesError.invalidValue) { _ = try decoder.message([0x00]) }
        decoder.reset()
        #expect(try decoder.message([0x00]) == [])
    }

    /// Damaged messages: refused exactly when zlib refuses them, in one piece and in several, and never past any memory.
    static func checkDamaged(count: Int, seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        let zlib = ZlibMessages(keepsHistory: false)
        let sizes = [30, 200, 900, 3000]
        let originals = (0..<16).map { index in
            zlib.compress(index % 4 == 3 ? SampleBytes.mixed(sizes[index / 4], seed: seed) : MessageSamples.json(sizes[index / 4], &generator))
        }
        for index in 0..<count {
            var bytes = originals[index % originals.count]
            for _ in 0...(generator.next() % 3) {
                bytes[Int(generator.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: generator.next())
            }
            var decoder = DeflateMessageDecoder(keepsHistory: false, maximumMessageByteCount: 1 << 20)
            let expected = zlib.decompress(bytes, capacity: 1 << 20)
            let result = try? decoder.message(bytes)
            // (zlib ends at a final block; we go on.)
            if let expected { #expect(result == expected, "\(index), seed \(seed)") }
            decoder.reset()
            #expect((try? decoder.message(bytes, piece: 1 + index % 90, room: 1 + index % 1000)) == result, "\(index), seed \(seed), in pieces")
        }
    }

    @Test func refusesDamagedMessages() {
        Self.checkDamaged(count: 600, seed: 21)
    }

    /// A match into bytes that no message had, or that are out of the agreed window.
    @Test func refusesMatchesBeforeTheHistory() throws {
        // Fixed codes: a match of 3 at distance 1, at the very start.
        var decoder = DeflateMessageDecoder()
        #expect(throws: BytesError.invalidValue) { _ = try decoder.message([0x02, 0x02, 0x00, 0x00]) }
        // RFC 7692's second "Hello" needs the first.
        decoder.reset()
        #expect(throws: BytesError.invalidValue) { _ = try decoder.message([0xF2, 0x00, 0x11, 0x00, 0x00]) }
        var alone = DeflateMessageDecoder(keepsHistory: false)
        #expect(try alone.message([0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]) == Self.hello)
        #expect(throws: BytesError.invalidValue) { _ = try alone.message([0xF2, 0x00, 0x11, 0x00, 0x00]) }
        // A period of 600 bytes is out of a window of 512, however long the message.
        var generator = SplitMix64(seed: 2)
        let part = generator.packedBytes(600)
        var encoder = DeflateMessageEncoder()
        let compressed = try encoder.message(part + part)
        for windowBits in 8...15 {
            var decoder = DeflateMessageDecoder(windowBits: windowBits)
            let result = try? decoder.message(compressed)
            #expect(result == (windowBits >= 10 ? part + part : nil), "\(windowBits)")
        }
    }

    // MARK: - Limits

    /// The largest message is taken, and one byte more is refused, having filled no more than the limit.
    @Test(arguments: [0, 1, 100, 5000, 100_000])
    func limitsMessages(limit: Int) throws {
        var encoder = DeflateMessageEncoder()
        let most = try encoder.message([UInt8](repeating: 0x20, count: limit))
        encoder.reset()
        let more = try encoder.message([UInt8](repeating: 0x20, count: limit + 1))
        for (piece, room) in [(Int.max, 1 << 17), (1, 1 << 17), (7, 999)] {
            var decoder = DeflateMessageDecoder(maximumMessageByteCount: limit)
            #expect(try decoder.message(most, piece: piece, room: room).count == limit)
            // The limit is a message's.
            #expect(try decoder.message(most, piece: piece, room: room).count == limit)
            #expect(throws: BytesError.limitExceeded) { _ = try decoder.message(more, piece: piece, room: room) }
        }
    }

    @Test func refusesTooLittleRoom() throws {
        var encoder = DeflateMessageEncoder()
        let bound = DeflateMessageEncoder.maximumCompressedByteCount(forByteCount: Self.hello.count)
        #expect(bound < 128)
        var output = [UInt8](repeating: 0, count: bound - 1)
        output.withUnsafeMutableBytes { buffer in
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            #expect(throws: BytesError.insufficientCapacity) { try encoder.compress(Self.hello.span.bytes, into: &span) }
            #expect(span.byteCount == 0)
        }
        #expect(try encoder.message(Self.hello) == [0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])
    }

    // MARK: - Resets and memory

    /// A short message after a long one, and after a reset within one, doesn't see what was left there.
    @Test(arguments: 1...3)
    func startsAfresh(level: Int) throws {
        var generator = SplitMix64(seed: 10)
        let long = MessageSamples.json(100_000, &generator)
        let short = Array(long[..<300])
        for keepsHistory in [true, false] {
            var fresh = DeflateMessageEncoder(level: level, keepsHistory: keepsHistory)
            let expected = try fresh.message(short)
            var encoder = DeflateMessageEncoder(level: level, keepsHistory: keepsHistory)
            _ = try encoder.message(long)
            encoder.reset()
            #expect(try encoder.message(short) == expected)
            // A message left unfinished.
            var output = [UInt8](repeating: 0, count: 200_000)
            try output.withUnsafeMutableBytes { buffer in
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                try encoder.compress(long.span.bytes, into: &span, flush: .none)
            }
            encoder.reset()
            #expect(try encoder.message(short) == expected)
            encoder.releaseMemory()
            #expect(try encoder.message(short) == expected)
        }
    }

    /// What a connection holds: little before its first message, a stated most, and little again once released.
    @Test func holdsLittleMemory() throws {
        var generator = SplitMix64(seed: 11)
        let message = MessageSamples.json(100_000, &generator)
        var encoder = DeflateMessageEncoder()
        var decoder = DeflateMessageDecoder()
        #expect(encoder.allocatedByteCount < 256 && decoder.allocatedByteCount < 1024)
        let compressed = try encoder.message(message)
        #expect(try decoder.message(compressed) == message)
        #expect(encoder.allocatedByteCount <= 92 << 10 && decoder.allocatedByteCount <= 53 << 10)
        encoder.releaseMemory()
        decoder.releaseMemory()
        #expect(encoder.allocatedByteCount < 256)
        // The encoder starts again with an empty window; the decoder still has the other end's.
        #expect(decoder.allocatedByteCount <= 33 << 10)
        #expect(try decoder.message(encoder.message(message)) == message)
        decoder.reset()
        decoder.releaseMemory()
        #expect(decoder.allocatedByteCount < 1024)
        // Without history, a message in one call needs no window.
        var alone = DeflateMessageEncoder(keepsHistory: false)
        #expect(try alone.message(message).count > 0)
        #expect(alone.allocatedByteCount <= 54 << 10)
    }
}

@Suite(.bulk) struct DeflateMessageBulkTests {
    @Test(arguments: DeflateMessageTests.configurations)
    func exchangesMessagesWithZlib(level: Int, keepsHistory: Bool) throws {
        for seed: UInt64 in 100..<160 {
            try DeflateMessageTests.checkConnection(level: level, keepsHistory: keepsHistory, messages: 200, seed: seed)
        }
    }

    @Test(arguments: 8...14)
    func keepsWithinSmallerWindows(windowBits: Int) throws {
        for level in 1...3 {
            for seed: UInt64 in 0..<10 {
                try DeflateMessageTests.checkConnection(
                    level: level, keepsHistory: seed % 2 == 0, windowBits: windowBits, messages: 200, seed: seed + 200
                )
            }
        }
    }

    @Test(arguments: 1...3)
    func compressesEverySize(level: Int) throws {
        try DeflateMessageTests.checkSizes(0...5000, level: level)
    }

    @Test func refusesDamagedMessages() {
        for seed: UInt64 in 300..<310 {
            DeflateMessageTests.checkDamaged(count: 20_000, seed: seed)
        }
    }
}
