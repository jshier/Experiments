import Benchmark
import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import CLZ4
import Foundation

// LZ4 encoding: Bytes' `LZ4Encoder` against Apple's Compression (`COMPRESSION_LZ4_RAW`) and liblz4 (`LZ4_compress_default`, acceleration 1), raw blocks, single-threaded,
// in the two shapes of the LZBITMAP encoder's rows: the first 16 MiB of a Silesia file as one block, and its first 1 MiB as 16 blocks of 64 KiB, as APFS compression
// (decmpfs type 16, which puts Compression's `bv41` around each) encodes a file's chunks.
//
// A row repeats its input, and the branch predictor learns part of 1 MiB: on samba liblz4 takes 20% fewer cycles than the first time, Compression and Bytes 9%. First passes are
// in RESULTS.md, 2027-01-01.

/// A shape's pieces, with room for any block of each.
final class LZ4EncodeFixture {
    let pieces: [[UInt8]]
    var output: [UInt8]
    var encoder = LZ4Encoder()

    init(_ bytes: [UInt8], piece: Int?) {
        let size = piece ?? max(bytes.count, 1)
        pieces = stride(from: 0, to: bytes.count, by: size).map { Array(bytes[$0..<min($0 + size, bytes.count)]) }
        output = [UInt8](repeating: 0, count: LZ4Encoder.maximumCompressedSize(forByteCount: size, framing: .raw))
    }

    /// Encodes every piece, and returns the sizes' sum.
    @inline(__always)
    func encodeAll(_ framing: LZ4Encoder.Framing = .raw) -> Int {
        var total = 0
        for piece in pieces {
            total += output.withOutputRawSpan { span in
                try! encoder.compressAll(piece.span.bytes, into: &span, framing: framing)
                return span.byteCount
            }
        }
        return total
    }

    /// Whether liblz4, and Compression where it is, decode each piece's block to the piece.
    func decodesElsewhere() -> Bool {
        pieces.allSatisfy { piece in
            let size = output.withOutputRawSpan { span in
                try! encoder.compressAll(piece.span.bytes, into: &span, framing: .raw)
                return span.byteCount
            }
            let block = Array(output[..<size])
            var decoded = [UInt8](repeating: 0, count: piece.count)
            guard LibLZ4.decompress(block, into: &decoded) == piece.count, decoded == piece else { return false }
            return !BytesReferenceCodecs.AppleCompression.isAvailable || BytesReferenceCodecs.AppleCompression.decode(block, capacity: piece.count, .lz4Raw) == piece
        }
    }
}

extension LibLZ4 {
    static func compress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        input.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                Int(LZ4_compress_default(
                    input.baseAddress!.assumingMemoryBound(to: CChar.self), output.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count), Int32(output.count)
                ))
            }
        }
    }
}

func registerLZ4EncodeBenchmarks() {
    let apple = Lazy { BytesReferenceCodecs.AppleCompression.Codec(.lz4Raw) }
    var shapes: [(label: String, sample: Fixtures.Sample, piece: Int?)] = []
    for name in LZBitmapFixtures.files {
        guard let large = Fixtures.silesia(name, limit: 16 << 20), let small = Fixtures.silesia(name, limit: 1 << 20) else { continue }
        shapes += [(large.label, large, nil), ("\(name) (64 KB × 16)", small, 1 << 16)]
    }
    shapes.append(("random (64 KB × 16)", Fixtures.random, 1 << 16))
    for (label, sample, piece) in shapes {
        let configuration = Fixtures.configuration(forByteCount: sample.byteCount)
        let fixture = Lazy { LZ4EncodeFixture(sample.bytes, piece: piece) }
        register("LZ4 encode \(label): Bytes", configuration: configuration, fixture, check: { f, _ in f.decodesElsewhere() }) { f in f.encodeAll() }
        register("LZ4 encode \(label): liblz4", configuration: configuration, fixture, check: { $1 > 0 }) { f in
            f.pieces.reduce(0) { $0 + LibLZ4.compress($1, into: &f.output) }
        }
        if BytesReferenceCodecs.AppleCompression.isAvailable {
            register("LZ4 encode \(label): Compression", configuration: configuration, fixture, check: { $1 > 0 }) { f in
                f.pieces.reduce(0) { $0 + apple.value.encode($1, into: &f.output) }
            }
        }
    }
}

/// Allocation checks: encoding allocates nothing once an encoder exists, one large block, many chunks of 64 KiB in Compression's framing, or a frame. Zero thresholds in
/// `Thresholds/`.
func registerLZ4EncodeAllocationBenchmarks() {
    for (label, piece, framing) in [("one", nil, .raw), ("64KB", 1 << 16, .apple), ("frame", nil, .frame)] as [(String, Int?, LZ4Encoder.Framing)] {
        let fixture = Lazy { LZ4EncodeFixture(Array(Fixtures.json(count: 1_200)) + Array(Fixtures.json(count: 16)), piece: piece) }
        register("Allocations:LZ4_encode_\(label)", configuration: Fixtures.allocationConfiguration, fixture, check: { $1 > 0 }) { f in f.encodeAll(framing) }
    }
}
