import Benchmark
import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import Foundation

// The single-file formats added for `.Z`, `.lz4`, and `.lzfse` (the archive layer's step 6), decoded
// as NativeAEA's `CompressedFile` decodes them: through `ChunkedDecompressor`, a chunk at a time, input staged in
// pieces (as `StreamBlockSource` reads a file) or borrowed whole; and whole, into an exactly sized buffer, for
// comparison. Chunks are counted, not copied (the consumer's copy is the walker's cost, not the decoder's).
//
// Inputs: Silesia files; `.Z` from macOS's `compress` (16-bit codes), LZ4 frames from Homebrew's `lz4` (4 MiB independent
// blocks, its default until 1.12, and linked ones of 256 KiB, the default since, and of 64 KiB), Apple's frames from Compression's buffer API, lzip members around liblzma's
// raw LZMA (and that LZMA alone, for the member's cost); cached in the corpus directory.

/// One format's stream of a sample, and a `ChunkedDecompressor` and `Decompressor` kept between iterations.
final class StreamedFormatFixture {
    let original: [UInt8]
    let stream: [UInt8]
    let format: DecompressionFormat
    var chunks = ChunkedDecompressor()
    var decompressor = Decompressor()
    var output: [UInt8]

    init(_ original: [UInt8], _ stream: [UInt8], _ format: DecompressionFormat) {
        self.original = original
        self.stream = stream
        self.format = format
        output = [UInt8](repeating: 0, count: original.count)
    }

    /// The stream through staged input, `piece` bytes added each time the decoder asks: the bytes decoded.
    func staged(piece: Int) -> Int {
        chunks.stageInput()
        try! chunks.start(format, decodedSize: nil)
        var fed = 0, produced = 0, target = 0
        while true {
            switch try! unsafe chunks.nextChunk(into: target) {
            case let .chunk(bytes, finished):
                produced += bytes.count
                if finished { return produced }
                target ^= 1
            case .needsInput:
                let stream = stream
                _ = try! chunks.fillInput { span in
                    // Pairwise: `min` of three arguments is variadic, an array per call.
                    let count = min(piece, min(span.byteCount, stream.count - fed))
                    guard count > 0 else { return 0 }
                    span.copyBytes(from: stream.span.bytes.extracting(fed..<(fed + count)), toByteOffset: 0)
                    fed += count
                    return count
                }
            }
        }
    }

    /// The stream through borrowed input: the bytes decoded.
    func borrowed() -> Int {
        stream.withUnsafeBytes { input in
            unsafe chunks.borrowInput(input)
            try! chunks.start(format, decodedSize: nil)
            var produced = 0, target = 0
            while true {
                switch try! unsafe chunks.nextChunk(into: target) {
                case let .chunk(bytes, finished):
                    produced += bytes.count
                    if finished { return produced }
                    target ^= 1
                case .needsInput:
                    preconditionFailure("Borrowed input asked for more")
                }
            }
        }
    }

    /// The stream whole into the output buffer: the bytes decoded.
    func whole() -> Int {
        try! decompressor.reset(for: format)
        // A local: a span of a class's stored array lasts only for the property access.
        let stream = stream
        return output.withOutputRawSpan { span in
            _ = try! decompressor.decompressAll(stream.span.bytes, into: &span)
            return span.byteCount
        }
    }
}

enum StreamedFormatFixtures {
    /// `compress -c` (16-bit codes) of `data`.
    static func lzw(_ data: [UInt8], key: String) -> [UInt8] {
        Fixtures.cached("\(key).compress-b16") { try! ExternalTool.output(ExternalTool.systemTool("compress")!, ["-c"], input: data) }
    }

    /// `lz4 OPTIONS -c` of `data` (Homebrew's lz4; its version in the key): 4 MB independent blocks unless OPTIONS say otherwise (lz4's own
    /// default until 1.12, which writes 256 KB linked ones).
    static func lz4Frame(_ data: [UInt8], _ options: [String], key: String) -> [UInt8] {
        let tag = options.isEmpty ? "default" : options.joined()
        return Fixtures.cached("\(key).lz4-1.12-\(tag)") {
            try! ExternalTool.output(ExternalTool.locate("lz4")!, ["-B7", "-BI"] + options + ["-c", "-q"], input: data)
        }
    }

    /// An lzip member of `data`: liblzma's raw LZMA at preset 6 (lc 3, lp 0, pb 2, 8 MiB, an end marker; the same stream
    /// as `.lzma`'s) between lzip's header and trailer.
    static func lzip(_ data: [UInt8], key: String) -> [UInt8] {
        let lzma = Fixtures.cached("\(key).lzma1-5.8-6") { lzma1Encode(data) }
        var member = Array("LZIP".utf8) + [1, 0x17] + lzma
        member += little(CRC32.checksum(data.span.bytes), 4) + little(data.count, 8) + little(member.count + 20, 8)
        return member
    }

    /// The streams benchmarked: a name and a format each.
    enum Kind: String, CaseIterable {
        case lzw = "LZW -b16"
        case lz4Frame = "LZ4 frame -B7"
        case lz4FrameLinked = "LZ4 frame -B5 -BD"
        case lz4FrameDependent = "LZ4 frame -B4 -BD"
        case lzfse = "LZFSE frames"
        case appleLZ4 = "Apple LZ4 frames"
        case lzip = "lzip -6"
        case lzma = "LZMA raw -6"

        var format: DecompressionFormat {
            switch self {
            case .lzw: .lzw
            case .lz4Frame, .lz4FrameLinked, .lz4FrameDependent: .lz4Frame
            case .lzfse: .lzfse
            case .appleLZ4: .lz4(framed: true)
            case .lzip: .lzip
            // lzip's data without its header and trailer: what the member's framing and CRC-32 cost.
            case .lzma: .lzma(try! LZMAProperties(byte: 0x5D, dictionarySize: 1 << 23), endsWithMarker: true)
            }
        }

        /// The kinds whose encoder is here: the system's `compress`, Homebrew's (or the distribution's) `lz4`, and
        /// Apple's Compression for its frames.
        static var available: [Self] {
            let compress = ExternalTool.systemTool("compress") != nil
            let lz4 = ExternalTool.locate("lz4") != nil
            return allCases.filter { kind in
                switch kind {
                case .lzw: compress
                case .lz4Frame, .lz4FrameLinked, .lz4FrameDependent: lz4
                case .lzfse, .appleLZ4: BytesReferenceCodecs.AppleCompression.isAvailable
                case .lzip, .lzma: true
                }
            }
        }

        /// `data`'s stream, cached under `key`.
        func encode(_ data: [UInt8], key: String) -> [UInt8] {
            switch self {
            case .lzw: StreamedFormatFixtures.lzw(data, key: key)
            case .lz4Frame: StreamedFormatFixtures.lz4Frame(data, [], key: key)
            case .lz4FrameLinked: StreamedFormatFixtures.lz4Frame(data, ["-B5", "-BD"], key: key)
            case .lz4FrameDependent: StreamedFormatFixtures.lz4Frame(data, ["-B4", "-BD"], key: key)
            case .lzfse: Fixtures.cached("\(key).apple-lzfse") { LZFixtures.appleEncode(data, .lzfse) }
            case .appleLZ4: Fixtures.cached("\(key).apple-lz4") { LZFixtures.appleEncode(data, .lz4) }
            case .lzip: StreamedFormatFixtures.lzip(data, key: key)
            case .lzma: Fixtures.cached("\(key).lzma1-5.8-6") { lzma1Encode(data) }
            }
        }
    }
}

func registerStreamedFormatsBenchmarks() {
    // XXH32, the LZ4 frame format's content checksum over every decoded byte.
    for sample in [Fixtures.random, Fixtures.silesia("dickens")].compactMap(\.self) {
        let fixture = Lazy { sample.bytes }
        register("XXH32 \(sample.label)", configuration: Fixtures.configuration(forByteCount: sample.byteCount), fixture) { bytes in
            XXHash32.hash(bytes.span.bytes)
        }
    }
    let samples = [Fixtures.silesia("dickens"), Fixtures.silesia("dickens", limit: 1_000_003), Fixtures.silesia("samba"), Fixtures.silesia("x-ray")]
    let kinds = StreamedFormatFixtures.Kind.available
    for sample in samples.compactMap(\.self) {
        let configuration = Fixtures.configuration(forByteCount: sample.byteCount)
        for kind in kinds {
            let name = kind.rawValue
            let fixture = Lazy { StreamedFormatFixture(sample.bytes, kind.encode(sample.bytes, key: "\(sample.name)-\(sample.byteCount)"), kind.format) }
            let check: @Sendable (StreamedFormatFixture, Int) -> Bool = { f, count in count == f.original.count }
            register("\(name) decode \(sample.label): chunked, staged 256 KB", configuration: configuration, fixture, check: check) { f in
                f.staged(piece: 256 << 10)
            }
            register("\(name) decode \(sample.label): chunked, borrowed", configuration: configuration, fixture, check: check) { f in
                f.borrowed()
            }
            register("\(name) decode \(sample.label): whole", configuration: configuration, fixture, check: { f, count in
                count == f.original.count && f.output == f.original
            }) { f in f.whole() }
        }
    }
}

/// Zero mallocs per chunk once a stream's state exists: 3 MB of mixed content in each format, through staged input in
/// 64 KB pieces (blocks collected across pieces, chunks ended early, 4 MiB LZ4 blocks decoded apart).
func registerStreamedFormatsAllocationBenchmarks() {
    let content = Lazy { () -> [UInt8] in
        var generator = SplitMix64(seed: 3)
        let text = (0..<40_000).map { _ in "word\(generator.next() % 5_000) " }.joined()
        return Array(text.utf8) + Fixtures.noise(700_000, seed: 4) + [UInt8](repeating: 7, count: 900_000) + Fixtures.json(count: 3_000)
    }
    for kind in StreamedFormatFixtures.Kind.available {
        let fixture = Lazy { () -> StreamedFormatFixture in
            let data = content.value
            return StreamedFormatFixture(data, kind.encode(data, key: "gate-\(data.count)"), kind.format)
        }
        let gate = "Allocations:Chunked_" + kind.rawValue.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "")
        register(gate, configuration: Fixtures.allocationConfiguration, fixture, check: { f, count in count == f.original.count }) { f in
            f.staged(piece: 64 << 10)
        }
    }
}
