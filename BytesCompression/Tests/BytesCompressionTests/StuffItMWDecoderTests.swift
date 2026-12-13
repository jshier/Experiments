import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Streams for StuffIt's method 8 (Miller–Wegman LZW), written here: codes low bit first, 9 bits wide from each block's
/// start, a bit wider each time the next entry's number reaches a power of two.
struct StuffItMWWriter {
    enum Token {
        /// A byte, or an entry made already.
        case code(Int)
        /// The next entry's number: a new block.
        case clear
        /// Above the next entry's number: the stream's end.
        case end
    }

    var bytes: [UInt8] = []
    var accumulator = 0
    var count = 0
    var next = 0
    var bits = 9
    /// Each entry's string (256 and up; bytes below).
    var strings: [[UInt8]] = []
    var previous: [UInt8] = []
    /// What the codes decode to.
    var decoded: [UInt8] = []

    mutating func emit(_ code: Int) {
        accumulator |= code << count
        count += bits
        while count >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: accumulator))
            accumulator >>= 8
            count -= 8
        }
    }

    func string(_ code: Int) -> [UInt8] { code < 256 ? [UInt8(code)] : strings[code - 256] }

    mutating func write(_ token: Token) {
        switch token {
        case let .code(code):
            emit(code)
            let string = string(code)
            if next == 0 {
                next = 256
                strings = []
            } else {
                strings.append(previous + string)
                next += 1
                if next & (next - 1) == 0 { bits += 1 }
            }
            previous = string
            decoded += string
        case .clear:
            emit(next)
            next = 0
            bits = 9
        case .end:
            emit(next + 1)
        }
    }

    var stream: [UInt8] { count > 0 ? bytes + [UInt8(truncatingIfNeeded: accumulator)] : bytes }

    /// Random codes (bytes, and entries of at most 32 bytes), a new block every `block` codes.
    static func random(seed: UInt64, codes: Int, block: Int, end: Bool) -> StuffItMWWriter {
        var rng = SplitMix64(seed: seed)
        var writer = StuffItMWWriter()
        for index in 0..<codes {
            if index > 0 && index % block == 0 { writer.write(.clear) }
            if writer.next > 256 && rng.next() % 2 == 0 {
                let entry = 256 + Int(rng.next() % UInt64(writer.next - 256))
                if writer.strings[entry - 256].count <= 32 {
                    writer.write(.code(entry))
                    continue
                }
            }
            writer.write(.code(Int(rng.next() % 8) + 0x61))
        }
        if end { writer.write(.end) }
        return writer
    }
}

@Suite struct StuffItMWDecoderTests {
    /// Blocks of 6,000 codes (to 13 bits) with an end code; blocks of 1,000 without one.
    static let sample = StuffItMWWriter.random(seed: 0x5113_0008, codes: 26000, block: 6000, end: true)
    static let unended = StuffItMWWriter.random(seed: 0x5113_0018, codes: 3000, block: 1000, end: false)

    static func decode(_ stream: [UInt8], size: Int, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true) throws(BytesError) -> [UInt8] {
        var decoder = StuffItMWDecoder()
        decoder.reset(decodedSize: size)
        return try stuffItClassicDecode(stream, chunk: chunk, room: room, finishes: finishes, with: &decoder)
    }

    @Test func wholeAndChunked() throws {
        let (stream, data) = (Self.sample.stream, Self.sample.decoded)
        #expect(data.count > 100_000)
        for (chunk, room) in [(Int.max, 1 << 16), (1, 7), (7, 1000), (1000, 1)] {
            for finishes in [true, false] {
                // Ended by the end code, and by the stated size.
                #expect(try Self.decode(stream, size: data.count + 10, chunk: chunk, room: room, finishes: finishes) == data)
                #expect(try Self.decode(stream, size: data.count - 5, chunk: chunk, room: room, finishes: finishes) == Array(data.dropLast(5)))
                #expect(try Self.decode(Self.unended.stream, size: Self.unended.decoded.count, chunk: chunk, room: room, finishes: finishes) == Self.unended.decoded)
            }
        }
    }

    /// Entries joining the last two strings: a, b, 256 = ab, 257 = b + ab, then the end.
    @Test func entriesJoinStrings() throws {
        var writer = StuffItMWWriter()
        for token in [StuffItMWWriter.Token.code(0x61), .code(0x62), .code(256), .code(257), .end] { writer.write(token) }
        #expect(try Self.decode(writer.stream, size: 100) == Array("ababbab".utf8))
        #expect(try Self.decode([], size: 0) == [])
    }

    @Test func truncatedAndMalformed() throws {
        let stream = Self.unended.stream
        for cut in stride(from: 0, to: stream.count - 1, by: 37) + [stream.count - 2] {
            #expect(throws: BytesError.insufficientData) { _ = try Self.decode(Array(stream[..<cut]), size: Self.unended.decoded.count) }
        }
        // A byte, then 258: past the next entry's number (256), the end, short of the stated size.
        var writer = StuffItMWWriter()
        writer.write(.code(0x41))
        writer.emit(258)
        #expect(try Self.decode(writer.stream, size: 10) == [0x41])
    }

    @Test(.timeLimit(.minutes(1))) func randomInput() {
        var decoder = StuffItMWDecoder()
        stuffItCheckRandomStreams(seed: 0x5113_0108, with: &decoder) { $0.reset(decodedSize: $1) }
    }

    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffItClassicCorpus.forks(method: 8, in: ["StuffIt-Go/v1-huffman-optimal.sit"])
        #expect(!forks.isEmpty)
        var decoder = StuffItMWDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder) { $0.reset(decodedSize: $1.size) }
        StuffItClassicCorpus.check(forks, chunk: 7, room: 1000, finishes: false, with: &decoder) { $0.reset(decodedSize: $1.size) }
    }
}

@Suite(.bulk) struct StuffItMWBulkTests {
    /// Every method-8 fork of every classic archive in the set, whole and in odd pieces.
    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try StuffItClassicCorpus.forks(method: 8)
        #expect(forks.count >= 4)
        var decoder = StuffItMWDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder) { $0.reset(decodedSize: $1.size) }
        StuffItClassicCorpus.check(forks, chunk: 1, room: 4093, with: &decoder) { $0.reset(decodedSize: $1.size) }
    }
}
