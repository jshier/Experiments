import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Streams for StuffIt's method 13, written here: the format's canonical codes (by length, then symbol; the first bit
/// read is the code's most significant), packed least significant bit first.
struct StuffIt13Writer {
    /// A token: a literal byte, or a match.
    enum Token: Equatable {
        case literal(UInt8)
        case match(length: Int, offset: Int)
    }

    var bytes: [UInt8] = []
    var bitCount = 0

    mutating func write(_ value: Int, bits count: Int) {
        for index in 0..<count {
            if bitCount % 8 == 0 { bytes.append(0) }
            if value >> index & 1 == 1 { bytes[bytes.count - 1] |= UInt8(1 << (bitCount % 8)) }
            bitCount += 1
        }
    }

    /// Writes `code`, `length` bits long, most significant bit first.
    mutating func writeCode(_ code: Int, length: Int) {
        for index in stride(from: length - 1, through: 0, by: -1) {
            write(code >> index & 1, bits: 1)
        }
    }

    /// The canonical codes of `lengths` (0: none).
    static func codes(_ lengths: [UInt8]) -> [Int] {
        var codes = [Int](repeating: -1, count: lengths.count)
        var code = 0
        for length in 1...24 {
            for symbol in lengths.indices where Int(lengths[symbol]) == length {
                codes[symbol] = code
                code += 1
            }
            code <<= 1
        }
        return codes
    }

    /// A stream of `tokens` with `codes` (321, 321, then the offset code's lengths), its selector byte first, and
    /// with `storedLengths` the codes' lengths through the meta code; the end code last unless `end` is false.
    static func stream(
        _ tokens: [Token], selector: UInt8, lengths: [UInt8], offsetCount: Int, storedLengths: Bool = false,
        sharedSecond: Bool = false, end: Bool = true
    ) -> [UInt8] {
        var writer = StuffIt13Writer()
        writer.write(Int(selector), bits: 8)
        let first = Array(lengths[0..<321])
        let second = sharedSecond ? first : Array(lengths[321..<642])
        let offsets = Array(lengths[642..<(642 + offsetCount)])
        if storedLengths {
            // Each length set directly: meta symbol `length - 1`, or 31 for none.
            let metaCodes = StuffIt13Decoder.metaCodes
            let metaLengths = StuffIt13Decoder.metaLengths
            for length in first + (sharedSecond ? [] : second) + offsets {
                let symbol = length == 0 ? 31 : Int(length) - 1
                writer.write(Int(metaCodes[symbol]), bits: Int(metaLengths[symbol]))
            }
        }
        let firstCodes = codes(first)
        let secondCodes = codes(second)
        let offsetCodes = codes(offsets)
        var afterMatch = false
        func symbol(_ value: Int) {
            let (codes, table) = afterMatch ? (secondCodes, second) : (firstCodes, first)
            writer.writeCode(codes[value], length: Int(table[value]))
        }
        for token in tokens {
            switch token {
            case let .literal(byte):
                symbol(Int(byte))
                afterMatch = false
            case let .match(length, offset):
                switch length {
                case 3...64: symbol(253 + length)
                case 65..<(65 + 1024): symbol(318); writer.write(length - 65, bits: 10)
                default: symbol(319); writer.write(length - 65, bits: 15)
                }
                let width = offset == 1 ? 0 : offset == 2 ? 1 : (offset - 1).bitWidth - (offset - 1).leadingZeroBitCount
                writer.writeCode(offsetCodes[width], length: Int(offsets[width]))
                if width >= 2 { writer.write(offset - 1 - 1 << (width - 1), bits: width - 1) }
                afterMatch = true
            }
        }
        if end { symbol(320) }
        return writer.bytes
    }

    /// What `tokens` decode to.
    static func expand(_ tokens: [Token]) -> [UInt8] {
        var out: [UInt8] = []
        for token in tokens {
            switch token {
            case let .literal(byte): out.append(byte)
            case let .match(length, offset):
                for _ in 0..<length { out.append(out.count >= offset ? out[out.count - offset] : 0) }
            }
        }
        return out
    }
}

/// Decodes `stream`, `chunk` bytes of input and `room` bytes of output at a time, the last input with `.finish`.
func stuffIt13Decode(_ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true) throws(BytesError) -> [UInt8] {
    var decoder = StuffIt13Decoder()
    return try stuffIt13Decode(stream, size: size, chunk: chunk, room: room, finishes: finishes, with: &decoder)
}

/// The same with `decoder`, reset first: tests decoding many streams make one.
/// `finishes`: whether the last piece comes with `.finish`; without it, the stream must end itself (its end code or the
/// stated size), and needing input after all of it throws `.insufficientData`.
func stuffIt13Decode(
    _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout StuffIt13Decoder
) throws(BytesError) -> [UInt8] {
    decoder.reset(decodedSize: size)
    var out: [UInt8] = []
    var offset = 0
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: room, alignment: 16)
    defer { buffer.deallocate() }
    while true {
        let end = min(stream.count, offset + min(chunk, stream.count))
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress = try stream.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
            try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: finishes && end == stream.count ? .finish : .none)
        }
        let count = span.finalize(for: buffer)
        out += buffer[..<count]
        offset += progress.consumed
        if progress.status == .finished { return out }
        if progress.status == .needsInput && offset == stream.count { throw .insufficientData }
        // The progress rule: given input or room, a call consumes or produces, or needs input it has all taken.
        #expect(progress.consumed > 0 || count > 0 || (progress.status == .needsInput && offset == end))
    }
}

@Suite struct StuffIt13DecoderTests {
    /// Varied tokens (seed 0x5113_0001): literals, short and long matches at every offset width, matches overlapping
    /// themselves, a first match reaching before the start (zeros).
    static let tokens: [StuffIt13Writer.Token] = {
        var rng = SplitMix64(seed: 0x5113_0001)
        var tokens: [StuffIt13Writer.Token] = [.match(length: 5, offset: 3), .literal(0x41)]
        var produced = 6
        while produced < 150_000 {
            if rng.next() % 3 == 0 || produced < 4 {
                tokens.append(.literal(UInt8(truncatingIfNeeded: rng.next() % 8 + 0x61)))
                produced += 1
            } else {
                let lengthKind = rng.next() % 10
                let length = lengthKind < 7 ? Int(rng.next() % 62) + 3 : lengthKind < 9 ? Int(rng.next() % 1024) + 65 : Int(rng.next() % 4000) + 1089
                let offset = min(produced, Int(rng.next() % 2 == 0 ? rng.next() % 16 + 1 : rng.next() % 8192 + 1))
                tokens.append(.match(length: length, offset: offset))
                produced += length
            }
        }
        return tokens
    }()

    /// `tokens` with offsets cut to what an offset code of `count` symbols reaches: width w reaches 2^w.
    static func tokens(reaching count: Int, _ tokens: [StuffIt13Writer.Token] = tokens) -> [StuffIt13Writer.Token] {
        tokens.map { token in
            guard case let .match(length, offset) = token else { return token }
            return .match(length: length, offset: min(offset, 1 << (count - 1)))
        }
    }

    /// The fixed sets' lengths for `set` (1–5), and its offset code's size.
    /// A stream in fixed set 1 and what it decodes to: for `DecompressorTests`' list of every format.
    static let sample: (stream: [UInt8], data: [UInt8]) = {
        let (lengths, count) = fixedSet(1)
        let reaching = tokens(reaching: count)
        return (StuffIt13Writer.stream(reaching, selector: 0x10, lengths: lengths, offsetCount: count), StuffIt13Writer.expand(reaching))
    }()

    static func fixedSet(_ set: Int) -> ([UInt8], Int) {
        var start = 0
        for earlier in 0..<(set - 1) {
            start += 642 + StuffIt13Decoder.fixedOffsetCounts[earlier]
        }
        let count = StuffIt13Decoder.fixedOffsetCounts[set - 1]
        return (Array(StuffIt13Decoder.fixedLengths[start..<(start + 642 + count)]), count)
    }

    @Test func fixedSetsAreComplete() {
        #expect(StuffIt13Decoder.fixedOffsetCounts.count == 5)
        #expect(StuffIt13Decoder.fixedLengths.count == 5 * 642 + StuffIt13Decoder.fixedOffsetCounts.reduce(0, +))
        for set in 1...5 {
            let (lengths, count) = Self.fixedSet(set)
            for range in [0..<321, 321..<642, 642..<(642 + count)] {
                // Kraft's sum, in units of 2^-24: exactly 1.
                let sum = lengths[range].reduce(0) { $0 + 1 << (24 - Int($1)) }
                #expect(sum == 1 << 24, "set \(set), \(range)")
            }
        }
    }

    @Test func metaCodeIsPrefixFree() {
        let codes = StuffIt13Decoder.metaCodes
        let lengths = StuffIt13Decoder.metaLengths
        #expect(codes.count == 37 && lengths.count == 37)
        var sum = 0
        for a in 0..<37 {
            sum += 1 << (12 - Int(lengths[a]))
            for b in 0..<37 where a != b && lengths[a] <= lengths[b] {
                let mask = (1 << Int(lengths[a])) - 1
                #expect(Int(codes[b]) & mask != Int(codes[a]), "\(a) is a prefix of \(b)")
            }
        }
        #expect(sum == 1 << 12) // Complete.
    }

    @Test(arguments: 1...5)
    func fixedSetRoundTrips(set: Int) throws {
        let (lengths, count) = Self.fixedSet(set)
        let tokens = Self.tokens(reaching: count)
        let expected = StuffIt13Writer.expand(tokens)
        let stream = StuffIt13Writer.stream(tokens, selector: UInt8(set << 4), lengths: lengths, offsetCount: count)
        #expect(try stuffIt13Decode(stream, size: expected.count) == expected)
        #expect(try stuffIt13Decode(stream, size: nil) == expected) // The end code ends it.
    }

    /// Stored codes (set 1's lengths, written with the meta code), shared or not, every offset-code size.
    @Test func storedCodesRoundTrip() throws {
        let (fixed, _) = Self.fixedSet(1)
        for offsetCount in 10...17 {
            // Offset lengths for `offsetCount` symbols: a complete code (1, 2, 3, … then two of the longest).
            let offsets = (0..<offsetCount).map { UInt8(min($0 + 1, offsetCount - 1)) }
            for shared in [false, true] {
                // Shared: the second code is the first, so only symbols' codes of the first are used.
                let lengths = Array(fixed[0..<642]) + offsets
                let selector = UInt8(shared ? 8 : 0) | UInt8(offsetCount - 10)
                let tokens = Self.tokens(reaching: offsetCount)
                let want = StuffIt13Writer.expand(tokens)
                let stream = StuffIt13Writer.stream(
                    tokens, selector: selector, lengths: lengths, offsetCount: offsetCount, storedLengths: true, sharedSecond: shared
                )
                #expect(try stuffIt13Decode(stream, size: want.count) == want, "\(offsetCount) offsets, shared \(shared)")
            }
        }
    }

    /// Streams end themselves without `.finish` (as the shared decoder shape asks of formats with their own end): at the end
    /// code, or the stated size; whole and in pieces; a stream shorter than the stored codes may take (``tablesInput``),
    /// read before more input could come.
    @Test func endsWithoutFinish() throws {
        let (fixed, count) = Self.fixedSet(1)
        let tokens = Self.tokens(reaching: count, Array(Self.tokens.prefix(200)))
        let want = StuffIt13Writer.expand(tokens)
        let short = StuffIt13Writer.stream(tokens, selector: 0x05, lengths: Array(fixed[0..<642]) + (0..<15).map { UInt8(min($0 + 1, 14)) }, offsetCount: 15, storedLengths: true)
        let long = Self.sample
        #expect(short.count < 1536)
        for (stream, data) in [(short, want), (long.stream, long.data)] {
            for chunk in [Int.max, 1, 7, 1000] {
                for size in [nil, data.count] {
                    #expect(try stuffIt13Decode(stream, size: size, chunk: chunk, room: 4093, finishes: false) == data, "\(stream.count) bytes in \(chunk)s, size \(String(describing: size))")
                }
            }
        }
    }

    /// Input a byte at a time and output 7 bytes at a time; and pieces of odd sizes into odd rooms.
    @Test func trickled() throws {
        let (lengths, count) = Self.fixedSet(2)
        let tokens = Self.tokens(reaching: count, Array(Self.tokens.prefix(3000)))
        let expected = StuffIt13Writer.expand(tokens)
        let stream = StuffIt13Writer.stream(tokens, selector: 0x20, lengths: lengths, offsetCount: count)
        #expect(try stuffIt13Decode(stream, size: expected.count, chunk: 1, room: 7) == expected)
        for (chunk, room) in [(13, 4093), (4097, 1), (65_537, 100_000)] {
            #expect(try stuffIt13Decode(stream, size: expected.count, chunk: chunk, room: room) == expected, "\(chunk), \(room)")
        }
    }

    /// More compressed input than the decoder stages at once (64 KiB), all given with `.finish`: the stream ends where the
    /// input does, not where the first 64 KiB staged do (a bug the corpus's large forks found).
    @Test func longInputFinishedAtOnce() throws {
        let (lengths, count) = Self.fixedSet(1)
        var rng = SplitMix64(seed: 0x5113_0002)
        let tokens = (0..<120_000).map { _ in StuffIt13Writer.Token.literal(UInt8(truncatingIfNeeded: rng.next())) }
        let expected = StuffIt13Writer.expand(tokens)
        let stream = StuffIt13Writer.stream(tokens, selector: 0x10, lengths: lengths, offsetCount: count)
        #expect(stream.count > 100_000)
        #expect(try stuffIt13Decode(stream, size: expected.count) == expected)
        #expect(try stuffIt13Decode(stream, size: nil, room: 1000) == expected)
    }

    /// The stated size stops output, ahead of the end code or without one; an end code before it finishes short.
    @Test func statedSize() throws {
        let (lengths, count) = Self.fixedSet(1)
        let tokens = Self.tokens(reaching: count, Array(Self.tokens.prefix(500)))
        let expected = StuffIt13Writer.expand(tokens)
        let noEnd = StuffIt13Writer.stream(tokens, selector: 0x10, lengths: lengths, offsetCount: count, end: false)
        #expect(try stuffIt13Decode(noEnd, size: expected.count) == expected)
        let stream = StuffIt13Writer.stream(tokens, selector: 0x10, lengths: lengths, offsetCount: count)
        #expect(try stuffIt13Decode(stream, size: 1000) == Array(expected.prefix(1000)))
        #expect(try stuffIt13Decode(stream, size: expected.count + 50) == expected)
        // Size 0: nothing read, nothing written.
        #expect(try stuffIt13Decode([], size: 0) == [])
    }

    /// A stated size inside the match that carries the cursor past where the window slides (2^18 less the longest match
    /// and the copy's overrun): the stream ends there, nothing past it slid or delivered (a debug build asserted).
    @Test func statedSizeInsideTheMatchBeforeASlide() throws {
        let (lengths, count) = Self.fixedSet(1)
        let longest = 65 + 0x7FFF
        let tokens = [StuffIt13Writer.Token.literal(0x41)] + Array(repeating: .match(length: longest, offset: 1), count: 9)
        let stream = StuffIt13Writer.stream(tokens, selector: 0x10, lengths: lengths, offsetCount: count)
        let room = (1 << 18) - longest - 16
        for size in [room, room - 1, 1 + 6 * longest + 1] {
            #expect(try stuffIt13Decode(stream, size: size) == Array(repeating: 0x41, count: size))
            #expect(try stuffIt13Decode(stream, size: size, room: 4099) == Array(repeating: 0x41, count: size))
        }
    }

    /// Cut in the first 64 bytes, every 13th byte, and the last 32: see ``checkTruncations(every:)``.
    @Test(.timeLimit(.minutes(1)))
    func truncated() {
        Self.checkTruncations(every: 13)
    }

    /// Cut at `cuts` of a stream (each of the first 64 bytes and the last 32 too), the input ended there: it throws,
    /// never traps or loops, unless the cut leaves the size reachable.
    static func checkTruncations(every step: Int) {
        let (lengths, count) = fixedSet(3)
        let tokens = tokens(reaching: count, Array(tokens.prefix(200)))
        let expected = StuffIt13Writer.expand(tokens)
        let stream = StuffIt13Writer.stream(tokens, selector: 0x30, lengths: lengths, offsetCount: count)
        var decoder = StuffIt13Decoder()
        let cuts = Set(0..<min(64, stream.count)).union(stride(from: 0, to: stream.count, by: step))
            .union(max(0, stream.count - 32)..<stream.count)
        for cut in cuts.sorted() {
            let piece = Array(stream[..<cut])
            #expect(throws: BytesError.insufficientData, "cut at \(cut) of \(stream.count)") {
                _ = try stuffIt13Decode(piece, size: nil, with: &decoder)
            }
            if let decoded = try? stuffIt13Decode(piece, size: expected.count, chunk: 5, room: 9, with: &decoder) {
                // Only the last bytes can hold nothing the size needs (the end code's bits).
                #expect(decoded == expected && stream.count - cut <= 3, "cut at \(cut)")
            }
        }
    }

    @Test func malformed() {
        // A selector naming no set.
        #expect(throws: BytesError.invalidValue) { _ = try stuffIt13Decode([0x60, 0, 0, 0], size: 10) }
        // Stored lengths over 24 bits: 31 steps up from a length of 1 (meta 0, then symbol 32 thirty times).
        var writer = StuffIt13Writer()
        writer.write(0, bits: 8)
        let codes = StuffIt13Decoder.metaCodes
        let lengths = StuffIt13Decoder.metaLengths
        writer.write(Int(codes[0]), bits: Int(lengths[0]))
        for _ in 0..<30 { writer.write(Int(codes[32]), bits: Int(lengths[32])) }
        #expect(throws: BytesError.unsupported) { _ = try stuffIt13Decode(writer.bytes + [UInt8](repeating: 0, count: 64), size: 10) }
        // An incomplete code read where it has no symbol: every literal length 0 but one.
        var single = StuffIt13Writer()
        single.write(0x08, bits: 8) // Shared second, 10 offsets.
        for symbol in 0..<321 {
            let symbolIndex = symbol == 65 ? 0 : 31 // 'A' gets length 1, the rest none.
            single.write(Int(codes[symbolIndex]), bits: Int(lengths[symbolIndex]))
        }
        for _ in 0..<10 { single.write(Int(codes[0]), bits: Int(lengths[0])) }
        single.write(1, bits: 1) // Code 1: no symbol.
        #expect(throws: BytesError.invalidValue) { _ = try stuffIt13Decode(single.bytes + [0xFF], size: 10) }
    }
}

/// The stuffit-samples set's method-13 forks (classic archives' data forks with the magic at 0), against their CRC-16s.
enum StuffIt13Corpus {
    static let directory = TestData.directory(set: "stuffit-samples")
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: "StuffIt-Go/SITv1-13.sit").path(percentEncoded: false))

    /// Every classic archive's unencrypted method-13 forks: (archive, fork, packed bytes).
    static func forks(in paths: [String]? = nil) throws -> [(name: String, fork: StuffItTestFork, packed: [UInt8])] {
        let files = try paths ?? FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted()
        var forks: [(String, StuffItTestFork, [UInt8])] = []
        for path in files {
            guard let data = FileManager.default.contents(atPath: directory.appending(path: path).path(percentEncoded: false)) else { continue }
            let bytes = [UInt8](data)
            for fork in StuffItTestFork.forks(bytes) ?? [] where fork.method == 13 && !fork.encrypted {
                forks.append(("\(path) \(fork.fork)", fork, Array(bytes[fork.range])))
            }
        }
        return forks
    }

    /// Decodes each fork (input in `chunk`-byte pieces, output in `room`-byte pieces) and checks its size and CRC-16.
    static func check(_ forks: [(name: String, fork: StuffItTestFork, packed: [UInt8])], chunk: Int = .max, room: Int = 1 << 16) {
        for (name, fork, packed) in forks {
            do {
                let decoded = try stuffIt13Decode(packed, size: fork.size, chunk: chunk, room: room)
                #expect(decoded.count == fork.size && CRC16ARC.checksum(decoded.span) == fork.crc, "\(name)")
            } catch {
                Issue.record("\(name): \(error)")
            }
        }
    }
}

@Suite struct StuffIt13CorpusTests {
    /// Two archives (StuffIt-Go's one-method sample, a Macintosh Garden icon collection): whole and trickled.
    @Test(.enabled(if: StuffIt13Corpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffIt13Corpus.forks(in: ["StuffIt-Go/SITv1-13.sit", "archive.org-mg-icons/dilbert_icons.sit"])
        #expect(forks.count >= 3)
        StuffIt13Corpus.check(forks)
        StuffIt13Corpus.check(forks.filter { $0.fork.size < 50_000 }, chunk: 1, room: 7)
    }
}

@Suite(.bulk) struct StuffIt13BulkTests {
    /// Every method-13 fork of every classic archive in the set (433 in December 2026), whole and in odd pieces.
    @Test(.enabled(if: StuffIt13Corpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try StuffIt13Corpus.forks()
        #expect(forks.count >= 400)
        StuffIt13Corpus.check(forks)
        StuffIt13Corpus.check(forks, chunk: 997, room: 4093)
    }

    /// Every cut of the fast test's stream.
    @Test func truncatedEverywhere() {
        StuffIt13DecoderTests.checkTruncations(every: 1)
    }
}
