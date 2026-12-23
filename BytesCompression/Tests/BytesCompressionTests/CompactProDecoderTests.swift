import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import LHATestArchives
import StuffItTestArchives
import Testing

private func decode(
    _ stream: [UInt8], _ coding: CompactProDecoder.Coding, size: Int, chunk: Int = .max, room: Int = 1 << 16, with decoder: inout CompactProDecoder
) throws(BytesError) -> [UInt8] {
    decoder.reset(coding, decodedSize: size)
    return try stuffItClassicDecode(stream, chunk: chunk, room: room, with: &decoder)
}

private func decode(_ stream: [UInt8], _ coding: CompactProDecoder.Coding, size: Int, chunk: Int = .max, room: Int = 1 << 16) throws(BytesError) -> [UInt8] {
    var decoder = CompactProDecoder()
    return try decode(stream, coding, size: size, chunk: chunk, room: room, with: &decoder)
}

/// Bytes of a few values, 81 and 82 among them, in runs of 1 to 600: every kind of escape beside every other.
private func escapes(_ count: Int, seed: UInt64) -> [UInt8] {
    var rng = SplitMix64(seed: seed)
    var bytes: [UInt8] = []
    while bytes.count < count {
        let byte = [0x81, 0x82, 0x81, 0x82, 0x00, 0x41][Int(rng.next() % 6)] as UInt8
        let length = rng.next() % 8 == 0 ? Int(rng.next() % 600) + 1 : Int(rng.next() % 3) + 1
        bytes += [UInt8](repeating: byte, count: length)
    }
    return Array(bytes.prefix(count))
}

struct CompactProDecoderTests {
    /// The run coding's rules, each at every cut of the input and in outputs of a byte and more.
    @Test(arguments: [
        ([0x41, 0x81, 0x82, 0x05], [0x41, 0x41, 0x41, 0x41, 0x41]),
        ([0x41, 0x81, 0x82, 0x01, 0x42], [0x41, 0x42]), // No repeats.
        ([0x41, 0x81, 0x82, 0x00, 0x42], [0x41, 0x81, 0x82, 0x42]),
        ([0x81, 0x82, 0x00, 0x81, 0x82, 0x03], [0x81, 0x82, 0x82, 0x82]), // A run of the escape's second byte.
        ([0x81, 0x81, 0x82, 0x03], [0x81, 0x81, 0x81]), // A run of 81.
        ([0x81, 0x41, 0x81, 0x81, 0x41], [0x81, 0x41, 0x81, 0x81, 0x41]),
        ([0x41, 0x81], [0x41, 0x81]), // The end cuts what could be an escape.
        ([0x81], [0x81]),
        ([0x82, 0x81, 0x82, 0x02], [0x82, 0x82]),
        ([0x81, 0x82, 0x03, 0x41], [0x00, 0x00, 0x41]), // A run of nothing: zeros.
    ] as [([UInt8], [UInt8])])
    func runs(stream: [UInt8], expected: [UInt8]) throws {
        for chunk in 1...(stream.count + 1) {
            for room in 1...(expected.count + 1) {
                #expect(try decode(stream, .runs, size: expected.count, chunk: chunk, room: room) == expected)
            }
        }
        // The same through a window.
        let lzh = CompactProTestEncoder.lzh(stream.map { .literal($0) })
        #expect(try decode(lzh, .lzh, size: expected.count, chunk: 1, room: 1) == expected)
        #expect(try decode(lzh, .lzh, size: expected.count) == expected)
    }

    static let sizes = [0, 1, 2, 3, 15, 16, 17, 31, 33, 255, 256, 1000, 8191, 8192, 8193, 20_000]

    @Test(arguments: sizes)
    func roundTrips(size: Int) throws {
        var decoder = CompactProDecoder()
        for data in [SampleBytes.text(size, seed: 1), escapes(size, seed: UInt64(size)), SampleBytes.random(size, seed: UInt64(size)), [UInt8](repeating: 0x81, count: size)] {
            #expect(try decode(CompactProTestEncoder.runs(data), .runs, size: size, with: &decoder) == data)
            for shape in CompactProTestEncoder.Shape.allCases {
                let stream = CompactProTestEncoder.lzh(data, shape: shape)
                #expect(try decode(stream, .lzh, size: size, with: &decoder) == data, "\(shape)")
                #expect(try decode(stream, .lzh, size: size, chunk: 7, room: 100, with: &decoder) == data, "\(shape), in pieces")
            }
        }
    }

    /// A byte of input and of output at a time.
    @Test func trickled() throws {
        let data = escapes(3000, seed: 7) + SampleBytes.text(3000, seed: 1)
        let stream = CompactProTestEncoder.lzh(data, shape: .skewed)
        #expect(try decode(stream, .lzh, size: data.count, chunk: 1, room: 1) == data)
        #expect(try decode(CompactProTestEncoder.runs(data), .runs, size: data.count, chunk: 1, room: 1) == data)
    }

    /// Blocks end at their weight, whatever symbol brings it past: then the last byte's rest, and 2 bytes or 3, as the block took
    /// an even number of bytes or an odd one. With both, in pieces that cut the blocks' ends anywhere.
    @Test func blocks() throws {
        var parities = Set<Int>()
        for seed in 0..<4 as Range<UInt64> {
            // Mostly literals, so that a block is 64 KB; then as many matches, so that the last symbol can bring 0x1FFF0 to 0x1FFF2.
            var symbols = SampleBytes.random(65_000, seed: seed).map { LHATestEncoder.Symbol.literal($0) }
            symbols += (0..<(700 + Int(seed))).map { .match(length: 3 + $0 % 61, distance: 1 + $0 * 11 % 8191) }
            symbols += SampleBytes.random(66_000, seed: seed + 9).map { .literal($0) }
            symbols += (0..<900).map { .match(length: $0 % 64, distance: 1 + $0 * 7 % 8191) }
            let (stream, sizes) = CompactProTestEncoder.blocks(symbols)
            #expect(sizes.count == 2)
            parities.formUnion(sizes.map { $0 & 1 })
            // What the symbols are, expanded with nothing of the decoder's: then the runs in it.
            let expanded = LHATestEncoder.expand(symbols)
            var decoder = CompactProDecoder()
            let data = try decode(expanded, .runs, size: Self.decodedSize(ofRuns: expanded), with: &decoder)
            #expect(try decode(stream, .lzh, size: data.count, with: &decoder) == data)
            #expect(try decode(stream, .lzh, size: data.count, chunk: 997, room: 5000, with: &decoder) == data)
        }
        #expect(parities == [0, 1])
    }

    /// How many bytes a run coding expands to, by its rules alone.
    static func decodedSize(ofRuns bytes: [UInt8]) -> Int {
        var count = 0, at = 0
        while at < bytes.count {
            if bytes[at] == 0x81, at + 2 < bytes.count, bytes[at + 1] == 0x82 {
                count += bytes[at + 2] == 0 ? 2 : Int(bytes[at + 2]) - 1
                at += 3
            } else {
                count += 1
                at += 1
            }
        }
        return count
    }

    /// Matches from before the start are zeros, an offset of 0 is the whole window's 8,192, and a match of 0 bytes is nothing.
    @Test func oddMatches() throws {
        let letter = LHATestEncoder.Symbol.literal(0x41), other = LHATestEncoder.Symbol.literal(0x42)
        let before = CompactProTestEncoder.lzh([letter, .match(length: 4, distance: 100), other, .match(length: 3, distance: 2)])
        #expect(try decode(before, .lzh, size: 9) == [0x41, 0, 0, 0, 0, 0x42, 0, 0x42, 0])
        let empty = CompactProTestEncoder.lzh([letter, .match(length: 0, distance: 1), .match(length: 0, distance: 0), other])
        #expect(try decode(empty, .lzh, size: 2) == [0x41, 0x42])
        #expect(try decode(empty, .lzh, size: 2, chunk: 1, room: 1) == [0x41, 0x42])
        // The window's farthest byte, near the start and once it has slid.
        for count in [8192, 8200, 70_000, 140_000] {
            let bytes = SampleBytes.random(count, seed: UInt64(count)).map { $0 & 0x7F }
            let stream = CompactProTestEncoder.lzh(bytes.map { .literal($0) } + [.match(length: 20, distance: 0)])
            let expected = bytes + bytes[(count - 8192)..<min(count, count - 8192 + 20)]
            #expect(try decode(stream, .lzh, size: expected.count) == expected)
        }
    }

    /// Cut anywhere, a fork throws `.insufficientData`; whole, with its size lied about, it ends early, wants more, or says so.
    @Test func cutsAndSizes() throws {
        let data = SampleBytes.text(900, seed: 1) + [UInt8](repeating: 0x20, count: 200)
        var decoder = CompactProDecoder()
        for (coding, stream) in [(.lzh, CompactProTestEncoder.lzh(data)), (.runs, CompactProTestEncoder.runs(data))] as [(CompactProDecoder.Coding, [UInt8])] {
            for cut in 0..<(stream.count - 1) {
                #expect(throws: BytesError.insufficientData) { _ = try decode(Array(stream[..<cut]), coding, size: data.count, with: &decoder) }
            }
            #expect(try decode(stream, coding, size: 500, with: &decoder) == Array(data[..<500]))
            #expect(throws: BytesError.insufficientData) { _ = try decode(stream, coding, size: data.count + 1, with: &decoder) }
            // Inside the last run.
            for room in [1, 64, 5000] {
                #expect(throws: BytesError.mismatch) { _ = try decode(stream, coding, size: data.count - 1, room: room, with: &decoder) }
            }
            #expect(try decode(stream, coding, size: data.count, with: &decoder) == data)
        }
    }

    /// Codes no encoder makes, and bits that aren't one: after the bytes before them.
    @Test func invalidCodes() throws {
        var decoder = CompactProDecoder()
        // Over-subscribed: three codes of 1 bit or more. More lengths than symbols, for each code.
        for header in [[1, 0x11, 1, 0x11, 2, 0x11, 0x11], [2, 0x11, 0x10, 0, 0], [129], [0, 33], [0, 0, 65]] as [[UInt8]] {
            #expect(throws: BytesError.invalidValue) { _ = try decode(header + [UInt8](repeating: 0, count: 300), .lzh, size: 10, with: &decoder) }
        }
        // 'A' alone, as 1 bit: 1, 0. Then 1, 1, which isn't its code.
        let codes: [UInt8] = [33] + [UInt8](repeating: 0, count: 32) + [0x01, 0, 0]
        let stream = codes + [0b1010_1011] + [UInt8](repeating: 0xFF, count: 40)
        #expect(try decode(stream, .lzh, size: 3, with: &decoder) == [0x41, 0x41, 0x41])
        #expect(throws: BytesError.invalidValue) { _ = try decode(stream, .lzh, size: 4, with: &decoder) }
        // A match, with no code for one.
        #expect(throws: BytesError.invalidValue) { _ = try decode(codes + [UInt8](repeating: 0x20, count: 40), .lzh, size: 4, with: &decoder) }
        // Bytes before it in an earlier call are given.
        decoder.reset(.lzh, decodedSize: 4)
        var output: [UInt8] = []
        for _ in 0..<2 {
            try output.append(writingUpTo: 1) { (room: inout OutputRawSpan) throws(BytesError) in
                #expect(try decoder.decompress(stream.span.bytes, into: &room).status == .needsOutput)
            }
        }
        #expect(throws: BytesError.invalidValue) {
            try output.append(writingUpTo: 2) { (room: inout OutputRawSpan) throws(BytesError) in _ = try decoder.decompress(stream.span.bytes, into: &room) }
        }
        #expect(output == [0x41, 0x41])
    }

    @Test func randomStreams() {
        var decoder = CompactProDecoder()
        stuffItCheckRandomStreams(seed: 81, with: &decoder) { $0.reset(.lzh, decodedSize: $1) }
        stuffItCheckRandomStreams(seed: 82, with: &decoder) { $0.reset(.runs, decodedSize: $1) }
        // Past a header that is one.
        let header = Array(CompactProTestEncoder.lzh(SampleBytes.text(3000, seed: 1)).prefix(100))
        for stream in stuffItRandomStreams(seed: 83) {
            decoder.reset(.lzh, decodedSize: 5000)
            if let decoded = try? stuffItClassicDecode(header + stream, room: 333, with: &decoder) { #expect(decoded.count == 5000) }
        }
    }

    /// A decoder's next fork owes nothing to its last, wherever that stopped.
    @Test func resets() throws {
        var decoder = CompactProDecoder()
        let long = CompactProTestEncoder.lzh(SampleBytes.random(90_000, seed: 3)), short = CompactProTestEncoder.lzh([.literal(0x41), .match(length: 9, distance: 5000)])
        for chunk in [100, 70_000, Int.max] {
            decoder.reset(.lzh, decodedSize: 90_000)
            var output: [UInt8] = []
            try output.append(writingUpTo: 50_000) { (room: inout OutputRawSpan) throws(BytesError) in
                _ = try decoder.decompress(long.span.bytes.extracting(first: min(chunk, long.count)), into: &room)
            }
            #expect(try decode(short, .lzh, size: 10, with: &decoder) == [0x41] + [UInt8](repeating: 0, count: 9))
            // Alone, `reset()` is the last fork again.
            decoder.reset()
            #expect(try stuffItClassicDecode(short, with: &decoder).count == 10)
            #expect(try decode([0x81, 0x82, 0x04], .runs, size: 3, with: &decoder) == [0, 0, 0])
        }
    }

    /// Through `Decompressor`, as archives reach it.
    @Test func decompressor() throws {
        let data = SampleBytes.text(5000, seed: 1)
        var decompressor = Decompressor()
        for (coding, stream) in [(.lzh, CompactProTestEncoder.lzh(data)), (.runs, CompactProTestEncoder.runs(data))] as [(CompactProDecoder.Coding, [UInt8])] {
            try decompressor.reset(for: .stuffIt(.compactPro(coding), decodedSize: data.count))
            #expect(try decompressor.decompressAll(stream.span.bytes, maximumSize: 10_000, decodedSize: data.count) == data)
        }
    }
}

/// Real archives' forks (`Tools/test-data fetch compactpro-archives`), against the CRC their files' two have.
enum CompactProCorpus {
    static let directory = TestData.directory(set: "compactpro-archives")
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: "init-keyahead.cpt").path(percentEncoded: false))

    /// Every archive with one of its files' forks, resource fork first.
    static func files() throws -> [(name: String, archive: [UInt8], forks: [CompactProTestArchive.Fork])] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted().flatMap { name in
            let bytes = try [UInt8](Data(contentsOf: directory.appending(path: name)))
            var files: [(name: String, archive: [UInt8], forks: [CompactProTestArchive.Fork])] = []
            for fork in CompactProTestArchive.forks(bytes) ?? [] {
                if !fork.isResourceFork, let last = files.last?.forks.last, last.isResourceFork, last.crc == fork.crc, last.range.upperBound == fork.range.lowerBound {
                    files[files.count - 1].forks.append(fork)
                } else {
                    files.append(("\(name): \(fork.name)", bytes, [fork]))
                }
            }
            return files
        }
    }
}

@Suite(.enabled(if: CompactProCorpus.available, "no Compact Pro archives: Tools/test-data fetch compactpro-archives"))
struct CompactProCorpusTests {
    @Test func everyFork() throws {
        var decoder = CompactProDecoder()
        var forks = 0, lzh = 0
        for file in try CompactProCorpus.files() {
            var crc = CRC32()
            for fork in file.forks {
                let packed = Array(file.archive[fork.range])
                let decoded = try decode(packed, fork.isLZH ? .lzh : .runs, size: fork.size, room: 1 << 20, with: &decoder)
                crc.update(decoded.span)
                if fork.size < 20_000 {
                    #expect(try decode(packed, fork.isLZH ? .lzh : .runs, size: fork.size, chunk: 61, room: 777, with: &decoder) == decoded, "\(file.name)")
                }
                forks += 1
                lzh += fork.isLZH ? 1 : 0
            }
            #expect(crc.value == file.forks[0].crc, "\(file.name)")
        }
        #expect(forks == 183 && lzh == 174, "\(forks) forks, \(lzh) LZH")
    }
}
