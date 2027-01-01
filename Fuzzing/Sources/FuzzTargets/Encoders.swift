import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import FuzzCore

/// Encoders given any bytes: what they write decodes to what they were given, by our decoders and Compression's, and the room they have decides only whether they
/// succeed.
///
/// An input is a byte that chooses the form, two (little-endian) for the room that's missing from what the stream takes at most, and the bytes to encode.
enum EncoderTargets {
    static let targets: [FuzzTarget] = [lz4, lzbitmap]

    private static let headerSize = 3

    private static func seeds() -> [[UInt8]] {
        (0..<3).flatMap { form in Codecs.samples.flatMap { sample in [0, 1].map { [UInt8(form), $0 == 0 ? 0 : 200, $0] + sample } } }
    }

    /// Encodes twice, with the room the input asks for and with all it can take, and compares.
    ///
    /// - Returns: The whole stream, or what's wrong.
    private static func encode(
        room: Int, bound: Int, exact: Bool, _ body: (inout OutputRawSpan) throws(BytesError) -> Void
    ) -> (stream: [UInt8]?, wrong: String?) {
        let tight = CodecBody.whole(capacity: room, filler: 0xA5, body)
        guard case let .bytes(stream) = CodecBody.whole(capacity: bound, filler: 0x5A, body) else { return (nil, "failed with the most room it says it takes") }
        switch tight {
        case let .bytes(bytes): if bytes != stream, exact { return (stream, "other bytes in less room") }
        case let .failed(error):
            if error != .insufficientCapacity { return (stream, "failed for \(error)") }
            if exact, room >= stream.count { return (stream, "failed with room for the stream") }
        case .tooLong: break
        }
        return (stream, nil)
    }

    private static let lz4 = FuzzTarget("lz4-encode", seeds: seeds) { _ in
        var encoder = LZ4Encoder()
        return { input in
            guard input.byteCount >= headerSize else { return .fine(outputByteCount: 0) }
            let header = input.extracting(..<headerSize).withUnsafeBytes { Array($0) }
            let data = input.extracting(headerSize...), bytes = data.withUnsafeBytes { Array($0) }
            let framing: LZ4Encoder.Framing = [.raw, .apple, .frame][Int(header[0]) % 3]
            let bound = LZ4Encoder.maximumCompressedSize(forByteCount: bytes.count, framing: framing)
            let (stream, wrong) = encode(room: max(0, bound - (Int(header[1]) | Int(header[2]) << 8)), bound: bound, exact: true) { output throws(BytesError) in
                try encoder.compressAll(data, into: &output, framing: framing)
            }
            guard let stream, wrong == nil else { return .wrong(wrong ?? "") }
            let format: DecompressionFormat = switch framing {
            case .raw: .lz4(framed: false)
            case .apple: .lz4(framed: true)
            case .frame: .lz4Frame
            }
            var decompressor = Decompressor()
            let decoded = CodecBody.whole(capacity: bytes.count, filler: 0) { output throws(BytesError) in
                try decompressor.reset(for: format)
                _ = try decompressor.decompressAll(stream.span.bytes, into: &output, decodedSize: bytes.count)
            }
            guard decoded == .bytes(bytes) else { return .wrong("\(framing): doesn't decode to its input") }
            if framing != .frame, !bytes.isEmpty, AppleCompression.decode(stream, capacity: bytes.count + (framing == .apple ? 1 : 0), framing == .apple ? .lz4 : .lz4Raw) != bytes {
                return .wrong("\(framing): Compression doesn't decode it to its input")
            }
            return .fine(outputByteCount: bytes.count)
        }
    }

    private static let lzbitmap = FuzzTarget("lzbitmap-encode", seeds: seeds) { _ in
        var encoder = LZBitmapEncoder()
        return { input in
            guard input.byteCount >= headerSize else { return .fine(outputByteCount: 0) }
            let header = input.extracting(..<headerSize).withUnsafeBytes { Array($0) }
            let data = input.extracting(headerSize...), bytes = data.withUnsafeBytes { Array($0) }
            let bound = LZBitmapEncoder.maximumCompressedSize(forByteCount: bytes.count)
            // (With less room some chunks come out stored, as Compression's do.)
            let room = max(0, bound - (Int(header[1]) | Int(header[2]) << 8))
            let ours = CodecBody.whole(capacity: room, filler: 0xA5) { output throws(BytesError) in try encoder.compressAll(data, into: &output) }
            let theirs = AppleCompression.encode(bytes, .lzbitmap, capacity: room)
            switch (ours, theirs) {
            case let (.bytes(a), b?) where a == b: return .fine(outputByteCount: bytes.count)
            case (.failed(.insufficientCapacity), nil): return .fine(outputByteCount: bytes.count)
            default: return .wrong("not Compression's stream")
            }
        }
    }
}
