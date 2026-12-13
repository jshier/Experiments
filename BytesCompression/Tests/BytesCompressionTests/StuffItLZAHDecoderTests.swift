import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Method 5 (LZAH) has no writer here (its adaptive code would be a second copy of the decoder's): the corpus's samples
/// are its streams.
@Suite struct StuffItLZAHDecoderTests {
    static func reset(_ decoder: inout StuffItLZAHDecoder, _ fork: StuffItTestFork) {
        decoder.reset(decodedSize: fork.size)
    }

    static let enabled = StuffItClassicCorpus.available

    @Test(.timeLimit(.minutes(1))) func randomInput() {
        var decoder = StuffItLZAHDecoder()
        stuffItCheckRandomStreams(seed: 0x5113_0105, with: &decoder) { $0.reset(decodedSize: $1) }
    }

    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffItClassicCorpus.forks(method: 5)
        #expect(!forks.isEmpty)
        var decoder = StuffItLZAHDecoder()
        for (chunk, room) in [(Int.max, 1 << 16), (1, 7), (7, 1000), (1000, 1)] {
            let some = chunk < 7 || room < 7 ? forks.filter { $0.fork.size < 30000 } : forks
            StuffItClassicCorpus.check(some, chunk: chunk, room: room, with: &decoder, reset: Self.reset)
            StuffItClassicCorpus.check(some, chunk: chunk, room: room, finishes: false, with: &decoder, reset: Self.reset)
        }
    }

    /// Cut short, a fork needs more input; with the size of the part decoded, the same input finishes.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func truncated() throws {
        guard let (_, fork, packed) = try StuffItClassicCorpus.forks(method: 5).min(by: { $0.packed.count < $1.packed.count }) else { return }
        var decoder = StuffItLZAHDecoder()
        decoder.reset(decodedSize: fork.size)
        let whole = try stuffItClassicDecode(packed, with: &decoder)
        for cut in stride(from: 0, to: packed.count - 1, by: max(1, packed.count / 60)) {
            decoder.reset(decodedSize: fork.size)
            #expect(throws: BytesError.insufficientData) { _ = try stuffItClassicDecode(Array(packed[..<cut]), with: &decoder) }
        }
        decoder.reset(decodedSize: fork.size / 2)
        #expect(try stuffItClassicDecode(packed, chunk: 3, with: &decoder) == Array(whole.prefix(fork.size / 2)))
        decoder.reset(decodedSize: 0)
        #expect(try stuffItClassicDecode([], with: &decoder) == [])
        // A size near `Int.max` (the window's start is 4,096 before the stream's): the fork decodes as far as its input.
        decoder.reset(decodedSize: .max)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: fork.size, alignment: 16)
        defer { buffer.deallocate() }
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress = try packed.span.bytes.withUnsafeBytes { input throws(BytesError) in
            try decoder.decompress(RawSpan(_unsafeBytes: input), into: &span)
        }
        let count = span.finalize(for: buffer)
        #expect(progress.status != .finished && Array(buffer[..<count]) == whole)
    }
}

@Suite(.bulk) struct StuffItLZAHBulkTests {
    /// Every method-5 fork of every classic archive in the set: chunked by one byte, with output 1 byte at a time.
    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try StuffItClassicCorpus.forks(method: 5)
        #expect(!forks.isEmpty)
        var decoder = StuffItLZAHDecoder()
        StuffItClassicCorpus.check(forks, chunk: 1, room: 1, with: &decoder, reset: StuffItLZAHDecoderTests.reset)
    }
}
