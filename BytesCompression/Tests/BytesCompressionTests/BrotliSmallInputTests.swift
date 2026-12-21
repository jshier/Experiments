import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Testing

/// The small-input decode paths (RESULTS.md, 2026-12-20): the fast loop over a final input's zero-padded tail, the shared
/// inverse move-to-front, and the decoder's tables in one allocation.
@Suite struct BrotliSmallInputTests {
    /// Small inputs, each with Google's encodings at qualities 5 and 11.
    static let streams: [(name: String, original: [UInt8], compressed: [UInt8])] = {
        var generator = SplitMix64(seed: 2026_1220)
        var inputs: [(String, [UInt8])] = [
            ("text 1.6 KB", Array(largeSample().prefix(1_640))),
            ("empty", []),
            ("text 64 B", Array("The quick brown fox jumps over the lazy dog, again and again.!!".utf8)),
            ("one byte", [0x41]),
            ("run", [UInt8](repeating: 0x20, count: 300)),
        ]
        // Literal codes of 1 to 4 symbols (simple prefix codes), the 4-symbol code in both shapes: equal counts (lengths
        // 2, 2, 2, 2) and skewed ones (1, 2, 3, 3).
        for symbols in 1...4 {
            let alphabet = (0..<symbols).map { UInt8(0x61 + $0 * 7) }
            inputs.append(("\(symbols) symbols, even", (0..<257).map { _ in alphabet[Int(generator.next() % UInt64(symbols))] }))
        }
        let skewed = (0..<400).map { _ -> UInt8 in
            let draw = generator.next() % 8
            return draw < 4 ? 0x61 : draw < 6 ? 0x62 : draw < 7 ? 0x63 : 0x64
        }
        inputs.append(("4 symbols, skewed", skewed))
        // Byte values to 255, so complex codes reach long lengths.
        inputs.append(("random 3 KB", (0..<3_000).map { _ in UInt8(truncatingIfNeeded: generator.next()) }))
        inputs.append(("skewed 5 KB", (0..<5_000).map { _ in UInt8(truncatingIfNeeded: generator.next().trailingZeroBitCount &* 9) }))
        return inputs.flatMap { name, bytes in
            [Int32(5), 11].map { quality in ("\(name), q\(quality)", bytes, googleBrotliCompress(bytes, quality: quality)) }
        }
    }()

    @Test func decodesSmallStreams() throws {
        var decoder = BrotliDecoder()
        for stream in Self.streams {
            var output = [UInt8](repeating: 0, count: stream.original.count + 64)
            let count = try output.withUnsafeMutableBytes { raw throws(BytesError) -> Int in
                var span = OutputRawSpan(buffer: raw, initializedCount: 0)
                let consumed = try decoder.decompressAll(stream.compressed.span.bytes, into: &span)
                #expect(consumed == stream.compressed.count, "\(stream.name)")
                return span.finalize(for: raw)
            }
            #expect(Array(output[..<count]) == stream.original, "\(stream.name)")
        }
    }

    /// Every cut of every stream is truncated (`insufficientData`), whichever loop reaches the end: with the padded tail,
    /// the fast loop reads zeros past it.
    @Test func everyCutIsTruncated() {
        var decoder = BrotliDecoder()
        for stream in Self.streams where stream.compressed.count <= 2_000 {
            for cut in 0..<stream.compressed.count {
                let prefix = Array(stream.compressed[..<cut])
                var output = [UInt8](repeating: 0, count: stream.original.count + 64)
                output.withUnsafeMutableBytes { raw in
                    var span = OutputRawSpan(buffer: raw, initializedCount: 0)
                    #expect(throws: BytesError.insufficientData, "\(stream.name), cut \(cut)") {
                        _ = try decoder.decompressAll(prefix.span.bytes, into: &span)
                    }
                    _ = span.finalize(for: raw)
                }
            }
        }
    }

    /// Output room ending at the fast loop's margin and around it: the tail path needs room for the fast loop too.
    @Test func outputAroundTheFastMargin() {
        for stream in Self.streams where stream.original.count >= 64 {
            for room in [stream.original.count, stream.original.count + 1, stream.original.count + 63, stream.original.count + 64] {
                #expect(brotliDecodeAll(stream.compressed, capacity: room) == .decoded(stream.original), "\(stream.name), \(room)")
            }
            #expect(brotliDecodeAll(stream.compressed, capacity: stream.original.count - 1) == .failed, "\(stream.name)")
        }
    }

    /// Short streams after a long one on a reused decoder (one-shot and streamed), and trickled a byte at a time.
    @Test(.timeLimit(.minutes(1)))
    func shortAfterLongAndTrickled() {
        var decoder = BrotliDecoder()
        let long = largeSample()
        let longCompressed = googleBrotliCompress(long, quality: 11, windowBits: 22)
        for stream in Self.streams {
            #expect(brotliDecodeStreaming(longCompressed, chunk: 1 << 16, outputChunk: 1 << 16, decoder: &decoder) == .decoded(long))
            #expect(brotliDecodeStreaming(stream.compressed, chunk: 1, outputChunk: 7, decoder: &decoder) == .decoded(stream.original), "\(stream.name)")
            var output = [UInt8](repeating: 0, count: long.count + 64)
            output.withUnsafeMutableBytes { raw in
                var span = OutputRawSpan(buffer: raw, initializedCount: 0)
                _ = try? decoder.decompressAll(longCompressed.span.bytes, into: &span)
                _ = span.finalize(for: raw)
            }
            #expect(brotliDecodeAll(stream.compressed) == .decoded(stream.original), "\(stream.name)")
        }
    }

    /// Running past the single block of a category with one block type (2^24 symbols; zero-output commands let a
    /// meta-block hold more) is an error, as in Google's decoder: there are no codes to switch with. Reached here
    /// through a shorter single block (Google's qualities 0 and 1 send one block type in every category), one-shot and
    /// streamed; with the real length the same streams decode.
    @Test func switchInSingleTypeCategoryThrows() {
        let original = Array(largeSample().prefix(4_000))
        #expect(original.count == 4_000)
        for quality: Int32 in [0, 1] {
            let compressed = googleBrotliCompress(original, quality: quality)
            for length in [1, 2, 5, 100] {
                var decoder = BrotliDecoder(singleTypeBlockLength: length)
                var output = [UInt8](repeating: 0, count: original.count + 64)
                output.withUnsafeMutableBytes { raw in
                    var span = OutputRawSpan(buffer: raw, initializedCount: 0)
                    #expect(throws: BytesError.invalidValue, "q\(quality), length \(length)") {
                        _ = try decoder.decompressAll(compressed.span.bytes, into: &span)
                    }
                    _ = span.finalize(for: raw)
                }
                var streaming = BrotliDecoder(singleTypeBlockLength: length)
                #expect(brotliDecodeStreaming(compressed, chunk: 997, outputChunk: 4096, decoder: &streaming) == .failed)
            }
            var decoder = BrotliDecoder(singleTypeBlockLength: 1 << 24)
            #expect(brotliDecodeStreaming(compressed, chunk: 997, outputChunk: 4096, decoder: &decoder) == .decoded(original))
            #expect(brotliDecodeAll(compressed) == .decoded(original))
        }
    }

    /// The vectorized inverse move-to-front against the definition, for every highest value (the list is initialized
    /// only that far) and lengths around 16-byte steps.
    @Test func inverseMoveToFrontMatchesTheDefinition() {
        var generator = SplitMix64(seed: 7)
        for highest in [0, 1, 15, 16, 17, 31, 32, 33, 47, 63, 64, 127, 128, 200, 254, 255] {
            for count in [0, 1, 2, 15, 16, 17, 64, 255, 256, 1_000, 64 * 256] {
                var values = (0..<count).map { _ -> UInt8 in
                    // Mostly small positions, as context maps are, with the highest among them.
                    let draw = generator.next()
                    let value = draw & 3 == 0 ? Int(draw >> 8) % (highest + 1) : Int(draw >> 8) % min(highest + 1, 4)
                    return UInt8(value)
                }
                if count > 0 { values[Int(generator.next() % UInt64(count))] = UInt8(highest) }
                var expected = values
                var order = (0...255).map { UInt8($0) }
                for index in expected.indices {
                    let value = order.remove(at: Int(expected[index]))
                    order.insert(value, at: 0)
                    expected[index] = value
                }
                var span = values.mutableSpan
                MoveToFront.inverse(&span, count: count)
                #expect(values == expected, "highest \(highest), count \(count)")
            }
        }
    }

    /// Random corrupt small streams must throw or decode as Google does, never crash: mutations of the small streams
    /// (the fast tail path reads their last bytes), from a fixed seed.
    @Test func corruptSmallStreamsMatchGoogle() {
        Self.checkCorruptSmallStreams(iterations: 2_000)
    }

    static func checkCorruptSmallStreams(iterations: Int) {
        var rng = SplitMix64(seed: 1220)
        for _ in 0..<iterations {
            var bytes = streams.randomElement(using: &rng)!.compressed
            guard bytes.count > 1 else { continue }
            for _ in 0..<Int.random(in: 1...3, using: &rng) {
                switch Int.random(in: 0..<3, using: &rng) {
                case 0: bytes[Int.random(in: 0..<bytes.count, using: &rng)] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
                case 1: bytes[Int.random(in: max(0, bytes.count - 48)..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
                default: bytes.removeLast(Int.random(in: 0...min(8, bytes.count - 1), using: &rng))
                }
            }
            #expect(brotliDecodeAll(bytes) == googleBrotliDecompress(bytes), "\(bytes.prefix(24))…")
        }
    }
}

/// The corpus at qualities 5 and 11, one-shot and streamed in 4 KB and 64 KB pieces, and 20,000 corrupt small streams.
@Suite(.bulk) struct BrotliSmallInputBulkTests {
    @Test(arguments: [Int32(5), 11])
    func corpus(quality: Int32) {
        for (name, bytes) in samples() where quality == 5 || bytes.count <= 1 << 20 {
            let compressed = googleBrotliCompress(bytes, quality: quality)
            #expect(brotliDecodeAll(compressed) == .decoded(bytes), "\(name)")
            for chunk in [4 << 10, 64 << 10] {
                #expect(brotliDecodeStreaming(compressed, chunk: chunk, outputChunk: 1 << 16) == .decoded(bytes), "\(name), \(chunk)")
            }
        }
    }

    @Test func corruptSmallStreamsMatchGoogle() {
        BrotliSmallInputTests.checkCorruptSmallStreams(iterations: 20_000)
    }
}
