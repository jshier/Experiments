import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Testing

// Tables whose entries stand for two symbols (two literals, or a literal and the length after it), which both DEFLATE decoders
// make for large blocks: 2 KB of input for the first, 8 KB of room and of the block before it for the others. Where they
// could go wrong: the ends of the input and the room, where an entry's literal is taken alone; codes of every length; errors
// behind a literal; and blocks that change from one kind of table to the other. Expectations are what the tokens
// say, and zlib where it reads the variant.

@Suite struct DeflatePairTests {
    static let variants: [DeflateVariant] = [.deflate, .deflate64, .stuffItX]

    static func encoder(_ variant: DeflateVariant) -> TestDeflateEncoder {
        TestDeflateEncoder(deflate64: variant == .deflate64, stuffItX: variant == .stuffItX)
    }

    // MARK: Ends

    /// The room, and then the input, end at each of the last 300 bytes: exactly the room is filled, and the rest follows.
    @Test(arguments: [false, true])
    func endsAnywhere(isText: Bool) throws {
        var generator = SplitMix64(seed: 5)
        let bytes = isText ? SampleBytes.text(16_000, seed: 5) : MessageSamples.json(24_000, &generator)
        let message = ZlibMessages(keepsHistory: false).compress(bytes)
        let stream = zlibCompress(bytes)
        try #require(stream.count > 2500)
        for left in 0...300 {
            var decoder = DeflateMessageDecoder(keepsHistory: false)
            #expect(try decoder.message(message, room: bytes.count - left) == bytes, "room \(left)")
            #expect(try decoder.message(message, pieces: [message.count - left], room: bytes.count) == bytes, "input \(left)")
            #expect(decodeWithHistory(stream, room: bytes.count - left) == .decoded(bytes), "room \(left)")
            #expect(decodeWithHistory(stream, room: bytes.count, split: stream.count - left) == .decoded(bytes), "input \(left)")
            #expect(decodeAll(Array(stream.dropLast(left)), format: .raw, capacity: bytes.count) == (left == 0 ? .decoded(bytes) : .failed))
            #expect(decodeAll(stream, format: .raw, capacity: bytes.count - left) == (left == 0 ? .decoded(bytes) : .failed))
        }
    }

    // MARK: Codes

    /// The lengths of a complete code for `count` symbols, up to `longest` bits: leaves split at random, or the last one mostly,
    /// which gives codes of every length.
    static func lengths(_ count: Int, longest: Int, skewed: Bool, _ generator: inout SplitMix64) -> [Int] {
        guard count > 1 else { return [1] }
        var leaves = [1, 1]
        while leaves.count < count {
            let open = leaves.indices.filter { leaves[$0] < longest }
            let index = skewed && generator.next() % 8 != 0 ? open.last! : open[Int(generator.next() % UInt64(open.count))]
            leaves[index] += 1
            leaves.append(leaves[index])
        }
        return leaves
    }

    /// A block's code lengths: `literals` literals and `matches` lengths, any of them.
    static func codes(
        literals: Int, matches: Int, longest: Int, skewed: Bool, variant: DeflateVariant, _ generator: inout SplitMix64
    ) -> (literal: [Int], distance: [Int]) {
        let symbols = (Array(0..<256).shuffled(using: &generator).prefix(literals) + Array(257..<286).shuffled(using: &generator).prefix(matches) + [256])
            .shuffled(using: &generator)
        var literal = [Int](repeating: 0, count: 286)
        for (symbol, length) in zip(symbols, lengths(symbols.count, longest: longest, skewed: skewed, &generator)) {
            literal[symbol] = length
        }
        let count = variant == .deflate64 ? 32 : 30
        var distance = [Int](repeating: 0, count: count)
        // Distance 1 always has a code: every match has one that reaches.
        let others = Array(1..<count).shuffled(using: &generator).prefix(1 + Int(generator.next() % UInt64(count - 1)))
        for (symbol, length) in zip([0] + others, lengths(others.count + 1, longest: 15, skewed: skewed, &generator)) {
            distance[symbol] = length
        }
        return (literal, distance)
    }

    /// `count` tokens that the codes can say, with `produced` bytes before them (updated).
    static func tokens(
        _ count: Int, _ codes: (literal: [Int], distance: [Int]), variant: DeflateVariant, produced: inout Int, _ generator: inout SplitMix64
    ) -> [Token] {
        let encoder = encoder(variant)
        let literals = codes.literal.indices.filter { $0 < 256 && codes.literal[$0] > 0 }
        let lengths = (3...258).filter { codes.literal[encoder.lengthCode($0).symbol] > 0 }
        let window = encoder.window
        var tokens: [Token] = []
        for _ in 0..<count {
            let value = Int(generator.next() >> 1)
            if !literals.isEmpty, value % 4 != 0 || lengths.isEmpty || produced == 0 {
                tokens.append(.literal(UInt8(literals[value >> 2 % literals.count])))
                produced += 1
            } else if !lengths.isEmpty, produced > 0 {
                // Short ones mostly.
                let length = lengths[min(value >> 2 % lengths.count, value >> 12 % lengths.count)]
                var distance = 1 + (value >> 22) % min(produced, window)
                if codes.distance[encoder.distanceCode(distance).symbol] == 0 { distance = 1 }
                tokens.append(.match(length: length, distance: distance))
                produced += length
            }
        }
        return tokens
    }

    /// `stream` is `expected` in every way in: at once, into a window, with history in front, and as a message.
    static func check(_ stream: [UInt8], is expected: [UInt8], variant: DeflateVariant, _ comment: Comment) {
        // (Room for a large block past the end: else the last one gets a plain table.)
        #expect(decodeWithHistory(stream, variant: variant, room: expected.count + 9000) == .decoded(expected), comment)
        #expect(decodeWithHistory(stream, variant: variant, room: 9001, split: 3001) == .decoded(expected), comment)
        #expect(decodeInWindow(stream, variant: variant, chunk: 5000, outputChunk: 20_000) == .decoded(expected), comment)
        guard variant == .deflate else { return }
        #expect(zlibDecompress(stream) == .decoded(expected), comment)
        #expect(decodeAll(stream, format: .raw, capacity: expected.count) == .decoded(expected), comment)
        // (RFC 7692, 7.2.3.4: a byte follows a final block.)
        var decoder = DeflateMessageDecoder(keepsHistory: false)
        #expect((try? decoder.message(stream + [0], room: expected.count + 9000)) == expected, comment)
    }

    /// Blocks of random codes: few symbols (pairs of all, with codes of 1 bit) to all of them (pairs of few or none), even
    /// (no two codes fit in 12 bits) or of every length up to 15. The first after a block of 10 KB, so its table has entries for
    /// two symbols; the others as it comes.
    static func checkCodes(rounds: Int, seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        for round in 0..<rounds {
            for variant in variants {
                let (literals, matches) = [(1, 0), (1, 1), (2, 3), (5, 29), (20, 10), (100, 0), (256, 0), (256, 29), (0, 1)][round % 9]
                var writer = LSBWriter()
                let encoder = encoder(variant)
                var all = [.literal(UInt8(truncatingIfNeeded: round))] + [Token](repeating: .match(length: 256, distance: 1), count: 40)
                encoder.writeBlock(all[...], final: false, dynamic: false, into: &writer)
                var produced = 1 + 40 * 256
                for block in 0..<3 {
                    let codes = codes(
                        literals: literals, matches: matches, longest: round % 2 == 0 ? 15 : 9 + round % 7, skewed: round % 4 < 2,
                        variant: variant, &generator
                    )
                    let tokens = tokens(block == 1 ? 50 : 4000, codes, variant: variant, produced: &produced, &generator)
                    encoder.writeBlock(tokens[...], final: block == 2, lengths: codes, into: &writer)
                    all += tokens
                }
                check(writer.finish(), is: expand(all), variant: variant, "round \(round), \(variant), seed \(seed)")
            }
        }
    }

    @Test func readsCodesOfEveryLength() {
        Self.checkCodes(rounds: 18, seed: 31)
    }

    // MARK: Blocks of many sizes

    /// Large and small blocks in turn, dynamic and fixed: each kind of table after the other, the tables given back and
    /// made again between messages.
    @Test(arguments: variants)
    func changesTablesBetweenBlocks(variant: DeflateVariant) {
        let encoder = Self.encoder(variant)
        let bytes = SampleBytes.text(200_000, seed: 8)
        let tokens = encoder.tokens(bytes)
        var writer = LSBWriter()
        var start = 0
        var index = 0
        while start < tokens.count {
            let end = min(start + [9000, 1, 9000, 60, 700, 9000, 9000, 3][index % 8], tokens.count)
            encoder.writeBlock(tokens[start..<end], final: end == tokens.count, dynamic: index % 5 != 4, into: &writer)
            start = end
            index += 1
        }
        Self.check(writer.finish(), is: bytes, variant: variant, "\(variant)")
    }

    /// Streams flushed often, as servers of events send them.
    @Test(arguments: [256, 1024, 16 << 10])
    func readsFlushedStreams(every size: Int) {
        var generator = SplitMix64(seed: 9)
        let bytes = MessageSamples.json(200_000, &generator)
        let stream = Zlib.compress(bytes, level: 6, flushingEvery: size, flushes: [Zlib.syncFlush, Zlib.fullFlush])
        Self.check(stream, is: bytes, variant: .deflate, "every \(size)")
    }

    // MARK: Errors

    /// Matches that reach just as far as there are bytes, and one byte further, behind each number of literals: entries for a
    /// literal and a length count the literal first.
    @Test(arguments: variants)
    func refusesDistancesBeforeTheStart(variant: DeflateVariant) {
        let encoder = Self.encoder(variant)
        let rest = encoder.tokens(SampleBytes.text(20_000, seed: 3), chainDepth: 1)
        for literals in 1...40 {
            for excess in [0, 1] {
                let tokens = (0..<literals).map { Token.literal(UInt8(97 + $0 % 3)) } + [.match(length: 3, distance: literals + excess)] + rest
                var writer = LSBWriter()
                encoder.writeBlock(tokens[...], final: true, into: &writer)
                let stream = writer.finish()
                if excess == 0 {
                    Self.check(stream, is: expand(tokens), variant: variant, "\(literals) literals, \(variant)")
                } else {
                    #expect(decodeWithHistory(stream, variant: variant, room: 1 << 16) == .failed, "\(literals) literals, \(variant)")
                    guard variant == .deflate else { continue }
                    #expect(zlibDecompress(stream) == .failed)
                    var decoder = DeflateMessageDecoder(keepsHistory: false)
                    #expect(throws: BytesError.invalidValue, "\(literals) literals") { _ = try decoder.message(stream + [0]) }
                }
            }
        }
    }

    /// A distance code that isn't there (a block's only one is `0`, and here comes `1`) after a literal and its length, at
    /// several places in a large block.
    @Test func refusesInvalidDistancesBehindALiteral() {
        let encoder = Self.encoder(.deflate)
        var literal = [Int](repeating: 0, count: 286)
        // `a` 1 bit, `b` 2, length 3 3, the end 3.
        (literal[97], literal[98], literal[257], literal[256]) = (1, 2, 3, 3)
        var distance = [Int](repeating: 0, count: 30)
        distance[0] = 1
        for place in [1, 2, 3, 100, 5000, 29_990, 29_999] {
            for isInvalid in [false, true] {
                var writer = LSBWriter()
                let before = [Token](repeating: .literal(97), count: place)
                let after = [Token](repeating: .literal(98), count: 30_000 - place)
                // Everything up to the match's length, less the end's code (3 bits), then the distance's bit.
                var tokens = LSBWriter()
                encoder.writeBlock(before[...], final: true, lengths: (literal, distance), into: &tokens)
                let bitCount = tokens.bytes.count * 8 + tokens.count - 3
                let head = tokens.finish()
                for bit in 0..<bitCount {
                    writer.write(Int(head[bit >> 3] >> (bit & 7)) & 1, 1)
                }
                let codes = TestDeflateEncoder.canonicalCodes(literal)
                writer.code(codes[257], 3)
                writer.write(isInvalid ? 1 : 0, 1)
                for _ in after {
                    writer.code(codes[98], 2)
                }
                writer.code(codes[256], 3)
                let stream = writer.finish()
                if isInvalid {
                    #expect(zlibDecompress(stream) == .failed)
                    #expect(decodeWithHistory(stream, room: 1 << 16) == .failed, "\(place)")
                    #expect(decodeAll(stream, format: .raw) == .failed, "\(place)")
                    var decoder = DeflateMessageDecoder(keepsHistory: false)
                    #expect(throws: BytesError.invalidValue, "\(place)") { _ = try decoder.message(stream + [0]) }
                } else {
                    Self.check(stream, is: expand(before + [.match(length: 3, distance: 1)] + after), variant: .deflate, "\(place)")
                }
            }
        }
    }

    // MARK: Memory

    /// The larger tables are made for a large message only, and given back with the rest.
    @Test func givesLargeTablesBack() throws {
        var generator = SplitMix64(seed: 12)
        let zlib = ZlibMessages(keepsHistory: false)
        let (small, large) = (MessageSamples.json(1000, &generator), MessageSamples.json(60_000, &generator))
        let (smallMessage, largeMessage) = (zlib.compress(small), zlib.compress(large))
        var decoder = DeflateMessageDecoder(keepsHistory: false)
        #expect(try decoder.message(smallMessage) == small)
        let held = decoder.allocatedByteCount
        #expect(held <= 10 << 10)
        for _ in 0..<2 {
            #expect(try decoder.message(largeMessage) == large)
            #expect(decoder.allocatedByteCount > 20 << 10)
            decoder.releaseMemory()
            #expect(decoder.allocatedByteCount < 1024)
            #expect(try decoder.message(smallMessage) == small)
            #expect(decoder.allocatedByteCount == held)
        }
    }
}

@Suite(.bulk) struct DeflatePairBulkTests {
    @Test(arguments: UInt64(100)..<112)
    func readsCodesOfEveryLength(seed: UInt64) {
        DeflatePairTests.checkCodes(rounds: 90, seed: seed)
    }
}
