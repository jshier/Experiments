import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import Testing

// Shared by the tests of the formats added for single compressed files (LZW `.Z`, the LZ4 frame format, and Apple's
// LZFSE and LZ4 frames streamed): the reference tools, and the ways a stream reaches its decoder.

/// The reference tools, where they're installed.
enum ReferenceTools {
    static let compress = ExternalTool.locate("compress")
    static let gzip = ExternalTool.locate("gzip")
    static let lz4 = ExternalTool.locate("lz4")
    static let compressionTool = ExternalTool.locate("compression_tool")

    /// ncompress (Linux) exits 2 without `-f` when a stream comes out no smaller than its input.
    #if os(Linux)
    private static let compressOptions = ["-c", "-f"]
    #else
    private static let compressOptions = ["-c"]
    #endif

    /// `compress -c -b bits` of `data`.
    static func compressLZW(_ data: [UInt8], bits: Int = 16) throws -> [UInt8] {
        try ExternalTool.output(#require(compress), compressOptions + ["-b", "\(bits)"], input: data)
    }

    /// `lz4 OPTIONS` of `data`, through files (so `--content-size` knows the size): 4 MB independent blocks unless OPTIONS say otherwise,
    /// stated since lz4 1.12 made 256 KB linked ones (`-B5 -BD`) its default.
    static func lz4Frame(_ data: [UInt8], _ options: [String] = []) throws -> [UInt8] {
        let directory = try TemporaryDirectory(prefix: "LZ4Frame")
        defer { directory.remove() }
        let input = directory.path("in.bin"), output = directory.path("out.lz4")
        try Data(data).write(to: input)
        #if os(Linux)
        // lz4 before 1.11 (Ubuntu's 1.10) spells `--single-thread` `-T1`.
        let options = options.map { $0 == "--single-thread" ? "-T1" : $0 }
        #endif
        try ExternalTool.run(#require(lz4), ["-q", "-f", "-B7", "-BI"] + options + [input.path, output.path])
        return try [UInt8](Data(contentsOf: output))
    }

    /// What `lz4 -d` makes of `stream`.
    static func lz4Decode(_ stream: [UInt8]) throws -> [UInt8] {
        try ExternalTool.output(#require(lz4), ["-d", "-c", "-q"], input: stream)
    }

    /// `compression_tool -encode -a algorithm` of `data` (`lzfse` or `lz4`).
    static func appleEncode(_ data: [UInt8], _ algorithm: String) throws -> [UInt8] {
        try ExternalTool.output(#require(compressionTool), ["-encode", "-a", algorithm], input: data)
    }
}

/// The ways a stream reaches a decoder.
enum StreamedDecoding {
    /// Through `ChunkedDecompressor`'s staged input, in pieces of `step` bytes (all at once when `nil`), alternating
    /// buffers.
    static func staged(_ stream: [UInt8], _ format: DecompressionFormat, step: Int? = nil) throws(BytesError) -> [UInt8] {
        var chunks = ChunkedDecompressor()
        let cuts = step.map { Array(stride(from: $0, to: stream.count, by: $0)) } ?? []
        return try StreamEndTests.decodeStaged(&chunks, stream, format, cuts: cuts)
    }

    /// Through `ChunkedDecompressor`'s borrowed input.
    static func borrowed(_ stream: [UInt8], _ format: DecompressionFormat, decodedSize: Int? = nil) throws(BytesError) -> [UInt8] {
        var chunks = ChunkedDecompressor()
        var output: [UInt8] = []
        // Through the span (typed throws), not `Array.withUnsafeBytes` (untyped `rethrows`: swiftlang/swift#90291).
        try stream.span.bytes.withUnsafeBytes { input throws(BytesError) in
            unsafe chunks.borrowInput(input)
            try chunks.start(format, decodedSize: decodedSize)
            var target = 0
            loop: while true {
                switch try unsafe chunks.nextChunk(into: target) {
                case let .chunk(bytes, finished):
                    output.append(copying: unsafe RawSpan(_unsafeBytes: bytes))
                    if finished { break loop }
                    target ^= 1
                case .needsInput:
                    throw .insufficientData
                }
            }
        }
        return output
    }

    /// Through `Decompressor.transform` (what a `Pipeline` drives): `step` more input bytes a call (`.finish` with the
    /// last), into `room` bytes of output at a time.
    static func transformed(_ stream: [UInt8], _ format: DecompressionFormat, step: Int, room: Int) throws(BytesError) -> [UInt8] {
        var decompressor = try Decompressor(for: format)
        var output: [UInt8] = []
        var consumed = 0, available = 0
        while true {
            available = min(available + step, stream.count)
            let flush: TransformFlush = available == stream.count ? .finish : .none
            while true {
                var buffer = [UInt8](repeating: 0, count: room)
                let progress = try buffer.withOutputRawSpan { span throws(BytesError) -> TransformProgress in
                    try decompressor.transform(stream.span.bytes.extracting(consumed..<available), into: &span, flush: flush)
                }
                output += buffer.prefix(progress.produced)
                consumed += progress.consumed
                if progress.status == .needsOutput { continue }
                if progress.status == .finished { return output }
                break
            }
            // `.finish` finishes or throws.
            if available == stream.count { throw .invalidValue }
        }
    }

    /// Through `Decompressor.decompressAll` into an array of `capacity` bytes' room.
    static func whole(_ stream: [UInt8], _ format: DecompressionFormat, capacity: Int) throws(BytesError) -> [UInt8] {
        var decompressor = try Decompressor(for: format)
        var output: [UInt8] = []
        try output.append(writingUpTo: capacity) { (span: inout OutputRawSpan) throws(BytesError) in
            _ = try decompressor.decompressAll(stream.span.bytes, into: &span)
        }
        return output
    }

    /// Every way above, each expected to give `expected`, with `label` in failures.
    static func checkAll(_ stream: [UInt8], _ format: DecompressionFormat, expected: [UInt8], _ label: String) throws {
        #expect(try staged(stream, format) == expected, "staged \(label)")
        #expect(try staged(stream, format, step: 65_537) == expected, "staged in pieces \(label)")
        #expect(try borrowed(stream, format) == expected, "borrowed \(label)")
        #expect(try transformed(stream, format, step: 100_003, room: 70_001) == expected, "transformed \(label)")
        #expect(try whole(stream, format, capacity: expected.count + 64) == expected, "whole \(label)")
    }
}

/// Sample inputs that make every kind of block or code: text, random bytes (stored blocks), runs (long matches), and
/// mixtures.
enum StreamedSamples {
    static func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }

    /// Text, then random bytes, then a run, then text: every block kind in one stream.
    static func mixed(_ count: Int, seed: UInt64) -> [UInt8] {
        let quarter = count / 4
        return SampleBytes.text(quarter, seed: seed) + SampleBytes.random(quarter, seed: seed &+ 1) + zeros(quarter)
            + SampleBytes.mixed(count - 3 * quarter, seed: seed &+ 2)
    }
}
