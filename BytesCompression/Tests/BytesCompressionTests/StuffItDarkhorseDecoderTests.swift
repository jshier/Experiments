import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// StuffIt X's Darkhorse streams: the stuffit-samples set has one, DictionaryViewer's resource fork (M68k-preprocessed:
/// its CRC-32 covers the bytes after the preprocessing is undone).
enum StuffItDarkhorseCorpus {
    static let file = "archive.org-macgarden-sitx/DictionaryViewer20160428.sitx"
    static let path = TestData.directory(set: "stuffit-samples").appending(path: file).path(percentEncoded: false)
    static let available = FileManager.default.fileExists(atPath: path)

    /// The sample's Darkhorse stream (offset 29,535).
    static let stream: StuffItXTestStream? = {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return StuffItXTestStream.streams([UInt8](data))?.first { $0.compression == 2 }
    }()

    /// The stream decoded whole, once.
    static let decoded: [UInt8]? = {
        guard let stream else { return nil }
        var decoder = StuffItDarkhorseDecoder()
        return try? decode(stream.packed, size: stream.size, with: &decoder)
    }()

    /// Decodes `stream` (reset first), `chunk` bytes of input and `room` bytes of output at a time, the last input with
    /// `.finish` if `finishes`; needing input after all of it throws `.insufficientData`.
    static func decode(
        _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true,
        with decoder: inout StuffItDarkhorseDecoder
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
            if progress.status == .finished {
                let finished = decoder.isFinished
                #expect(finished)
                return out
            }
            if progress.status == .needsInput && offset == stream.count { throw .insufficientData }
            // The progress rule: given input or room, a call consumes or produces, or needs input it has all taken.
            #expect(progress.consumed > 0 || count > 0 || (progress.status == .needsInput && offset == end))
        }
    }

    static func outcome(
        _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true,
        with decoder: inout StuffItDarkhorseDecoder
    ) -> Result<[UInt8], BytesError> {
        do throws(BytesError) {
            return try .success(decode(stream, size: size, chunk: chunk, room: room, finishes: finishes, with: &decoder))
        } catch {
            return .failure(error)
        }
    }
}

@Suite struct StuffItDarkhorseDecoderTests {
    static let enabled = StuffItDarkhorseCorpus.available

    /// The sample decodes to its stated size, a classic resource fork: a 256-byte header whose data and map offsets
    /// and lengths account for every byte, and the map's copy of the header.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func sample() throws {
        let stream = try #require(StuffItDarkhorseCorpus.stream)
        #expect(stream.preprocessing == 4)
        let decoded = try #require(StuffItDarkhorseCorpus.decoded)
        #expect(decoded.count == 922_946)
        func be32(_ at: Int) -> Int {
            decoded[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
        }
        let (dataOffset, mapOffset, dataLength, mapLength) = (be32(0), be32(4), be32(8), be32(12))
        #expect(dataOffset == 256)
        #expect(dataOffset + dataLength == mapOffset)
        #expect(mapOffset + mapLength == decoded.count)
        #expect(Array(decoded[mapOffset..<mapOffset + 16]) == Array(decoded[0..<16]))
    }

    /// In pieces (with and without a size and `.finish`: the end code ends it), and a byte at a time into 4,093 bytes
    /// of room (each step near the staged input's end on trial), all the same as whole; one decoder throughout.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func pieces() throws {
        let stream = try #require(StuffItDarkhorseCorpus.stream)
        let expected = try #require(StuffItDarkhorseCorpus.decoded)
        var decoder = StuffItDarkhorseDecoder()
        for (chunk, room, sized, finishes) in [
            (Int.max, 1 << 16, false, true), (7, 9, false, false), (1000, 4093, true, false), (65537, 1 << 20, true, true),
            (1, 4093, true, true),
        ] {
            let outcome = StuffItDarkhorseCorpus.outcome(
                stream.packed, size: sized ? stream.size : nil, chunk: chunk, room: room, finishes: finishes, with: &decoder
            )
            #expect(outcome == .success(expected), "chunk \(chunk), room \(room), sized \(sized), finishes \(finishes)")
        }
    }

    /// Cut short (each of the first 64 bytes, a few in the middle, each of the last 16): `.insufficientData`, or with a
    /// size the whole output when the cut left all the size needs; without `.finish`, it asks for more.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func truncation() throws {
        let stream = try #require(StuffItDarkhorseCorpus.stream).packed
        let size = try #require(StuffItDarkhorseCorpus.stream?.size)
        let expected = try #require(StuffItDarkhorseCorpus.decoded)
        var decoder = StuffItDarkhorseDecoder()
        let cuts = Set(0..<64).union(stride(from: 64, to: stream.count, by: 250_000)).union(stream.count - 16..<stream.count)
        for cut in cuts.sorted() {
            let piece = Array(stream[..<cut])
            for sized in [false, true] {
                switch StuffItDarkhorseCorpus.outcome(piece, size: sized ? size : nil, chunk: 4099, room: 4093, with: &decoder) {
                case let .success(decoded):
                    #expect(sized && decoded == expected, "cut at \(cut) decoded")
                case let .failure(error):
                    #expect(error == .insufficientData, "cut at \(cut)")
                }
            }
            if cut < 64 || cut % 2 == 0 {
                let outcome = StuffItDarkhorseCorpus.outcome(piece, size: nil, finishes: false, with: &decoder)
                #expect(outcome == .failure(.insufficientData), "cut at \(cut), no finish")
            }
        }
    }

    /// Random bytes after valid headers (every window exponent the default limit allows), a byte at a time and whole:
    /// never a trap or a hang, the same outcome both ways.
    @Test func garbage() {
        var random = SplitMix64(seed: 0xDA2C_4052)
        var decoder = StuffItDarkhorseDecoder()
        for trial in 0..<40 {
            var stream = (0..<(64 + trial * 97)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            stream[0] = UInt8(trial % 12 + 19)
            let whole = StuffItDarkhorseCorpus.outcome(stream, size: trial % 2 == 0 ? nil : 50000, with: &decoder)
            let trickled = StuffItDarkhorseCorpus.outcome(stream, size: trial % 2 == 0 ? nil : 50000, chunk: 1, room: 777, with: &decoder)
            #expect(whole == trickled, "trial \(trial)")
        }
    }

    /// The header's limits: a window past the decoder's limit, or an exponent past 30, before anything is allocated
    /// for it; a stream of size 0 needs no input.
    @Test func header() {
        var small = StuffItDarkhorseDecoder(maximumWindowSize: 1 << 20)
        #expect(StuffItDarkhorseCorpus.outcome([21, 0, 0, 0, 0, 0, 0], size: nil, with: &small) == .failure(.limitExceeded))
        var decoder = StuffItDarkhorseDecoder()
        #expect(StuffItDarkhorseCorpus.outcome([31, 0, 0, 0, 0, 0, 0], size: nil, with: &decoder) == .failure(.invalidValue))
        #expect(StuffItDarkhorseCorpus.outcome([20, 0, 0, 0], size: nil, with: &decoder) == .failure(.insufficientData))
        #expect(StuffItDarkhorseCorpus.outcome([], size: 0, with: &decoder) == .success([]))
    }

    /// After a throw (a window past the limit, with the exponent byte consumed), the next call throws too: it mustn't
    /// read the following byte as a new header.
    @Test func latches() {
        var decoder = StuffItDarkhorseDecoder(maximumWindowSize: 1 << 20)
        decoder.reset(decodedSize: nil)
        let errors = errorsOfCalls([[25, 0, 1, 2, 3, 4], [0, 0, 1, 2, 3, 4, 5, 6, 7, 8]], with: &decoder)
        #expect(errors == [.limitExceeded, .invalidValue])
        #expect(StuffItDarkhorseCorpus.outcome([20, 0, 0, 0, 0, 0], size: 0, with: &decoder) == .success([]))
    }

    /// A stated size shrinks the window (to 64 KiB here), yet matches reaching before the stream's start read what the
    /// stream's own window (2^20) holds there: random streams decode alike with the size and without.
    @Test func shrunkWindowMatchesStated() {
        var rng = SplitMix64(seed: 11)
        var decoder = StuffItDarkhorseDecoder()
        for _ in 0..<60 {
            let stream: [UInt8] = [0, 0] + (0..<3000).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            let sized = Self.prefix(stream, size: 40000, with: &decoder)
            let unsized = Self.prefix(stream, size: nil, with: &decoder)
            let count = min(sized.count, unsized.count)
            #expect(sized.prefix(count) == unsized.prefix(count))
        }
    }

    /// What a stream decodes to before it ends or fails (garbage's first bytes), at most 40,000 bytes.
    static func prefix(_ stream: [UInt8], size: Int?, with decoder: inout StuffItDarkhorseDecoder) -> [UInt8] {
        decoder.reset(decodedSize: size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 40000, alignment: 16)
        defer { buffer.deallocate() }
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        _ = try? stream.span.bytes.withUnsafeBytes { input throws(BytesError) in
            try decoder.decompress(RawSpan(_unsafeBytes: input), into: &span)
        }
        return Array(buffer[..<span.finalize(for: buffer)])
    }
}
