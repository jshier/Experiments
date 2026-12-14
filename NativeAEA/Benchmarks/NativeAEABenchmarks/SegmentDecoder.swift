import Bytes
import BytesCompression
import BytesReferenceCodecs
import NativeAEA

/// Which decoder a segment benchmark measures. The names are the rows' last component, as they were when NativeAEA
/// chose between the two (its `SegmentDecoderBackend`, removed 2026-11-22: it decodes with BytesCompression only).
enum SegmentDecoderKind: String, CaseIterable, CustomStringConvertible {
    /// BytesCompression's decoder, as NativeAEA's `SegmentCodec` runs it.
    case bytes
    /// Apple's Compression framework through its buffer API, with scratch memory made once: the reference.
    case system

    /// The kinds this platform can run: `system` only where Compression is (``AppleCompression/isAvailable``).
    static var available: [Self] { AppleCompression.isAvailable ? allCases : [.bytes] }

    var description: String { rawValue }
}

/// Decodes single segments outside the extraction pipeline, for the benchmarks comparing decoders: BytesCompression's
/// `Decompressor`, made once for the archive's compression (`DecompressionFormat(aeaSegment:)`, as NativeAEA's
/// segment stage decodes), or Compression's scratch memory. Written against NativeAEA's public API only (`AEAArchive`,
/// `AppleArchiveCompression`, and `storedBytes(of:)`).
///
/// A class: the decoder's state is made once (in a benchmark's setup) and mutated by every decode. (A `~Copyable`
/// struct, one allocation fewer in "Make segment decoder", crashed in release builds with Swift 6.4.4 in
/// `_swift_release_dealloc`, 2026-12-11: not yet reduced.)
final class SegmentDecoder {
    let kind: SegmentDecoderKind
    let compression: AppleArchiveCompression
    /// BytesCompression's decoder for the archive's segments (and for zlib's with either kind: Compression has no
    /// zlib to compare).
    private var decompressor: Decompressor?
    /// Compression's scratch memory, made once, for ``SegmentDecoderKind/system``.
    private let scratch: RawStorage?

    init(_ archive: AEAArchive, kind: SegmentDecoderKind) {
        self.kind = kind
        compression = archive.rootHeader.compression
        let bytes = kind == .bytes
        if bytes || compression == .zlib, let format = DecompressionFormat(aeaSegment: compression) {
            decompressor = try? Decompressor(for: format)
        } else {
            decompressor = nil
        }
        if !bytes, let algorithm = Self.algorithm(compression) {
            scratch = RawStorage(byteCount: AppleCompression.scratchByteCount(algorithm, encoding: false))
        } else {
            scratch = nil
        }
    }

    /// Compression's algorithm for an AEA segment's compression (raw LZ4 blocks, not `bv41` frames), or `nil` where it
    /// has none (LZVN's is undocumented, zlib's is raw DEFLATE).
    static func algorithm(_ compression: AppleArchiveCompression) -> AppleCompression.Algorithm? {
        switch compression {
        case .lzma: .lzma
        case .lzfse: .lzfse
        case .lzbitmap: .lzbitmap
        case .lzraven: .lzraven
        case .lz4: .lz4Raw
        case .lzvn, .zlib, .none: nil
        }
    }

    /// Compression's decoding of a segment (BytesReferenceCodecs), or its stored bytes when it's stored as is: the
    /// reference the benchmarks' outputs are checked against.
    static func reference(_ stored: [UInt8], rawSize: Int, compression: AppleArchiveCompression) -> [UInt8] {
        if stored.count == rawSize { return stored }
        guard AppleCompression.isAvailable else {
            // No Compression here (Linux, where only the `bytes` rows run): BytesCompression's decoding is the reference.
            var decompressor = try! Decompressor(for: DecompressionFormat(aeaSegment: compression)!)
            var output = [UInt8](repeating: 0, count: rawSize)
            let source = stored.span.bytes
            _ = try! output.withOutputRawSpan { span throws(BytesError) -> Int in
                try decompressor.decompressAll(source, into: &span, decodedSize: rawSize)
            }
            return output
        }
        guard let algorithm = algorithm(compression) else {
            precondition(compression == .zlib, "no reference decoder for \(compression)")
            return Zlib.decompress(stored, windowBits: Zlib.Container.zlib.windowBits)!
        }
        return AppleCompression.decode(stored, capacity: rawSize, algorithm)
    }

    /// Decodes `stored` into `output`, which must be the segment's raw size.
    func decode(_ stored: [UInt8], into output: inout [UInt8]) throws(BytesError) {
        if stored.count == output.count {
            // Stored: segments that don't compress are kept as they are.
            stored.withUnsafeBytes { input in
                output.withUnsafeMutableBytes { output in
                    // Both arrays are held for the call and have the same count.
                    unsafe output.copyMemory(from: input)
                }
            }
            return
        }
        if let scratch, compression != .zlib {
            try decodeWithCompression(stored, into: &output, scratch: scratch)
            return
        }
        guard decompressor != nil else { throw .invalidValue }
        let source = stored.span.bytes
        let rawSize = output.count
        let consumed = try output.withOutputRawSpan { span throws(BytesError) -> Int in
            try decompressor!.decompressAll(source, into: &span, decodedSize: rawSize)
        }
        guard consumed == stored.count else { throw .trailingData }
    }

    private func decodeWithCompression(_ stored: [UInt8], into output: inout [UInt8], scratch: RawStorage) throws(BytesError) {
        guard let algorithm = Self.algorithm(compression) else { throw .invalidValue }
        let written = stored.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                // Both arrays are held for the call, and Compression writes at most `output.count` bytes; the scratch
                // memory is `AppleCompression.scratchByteCount(algorithm, encoding: false)` bytes, as Compression asks.
                unsafe AppleCompression.decode(input, into: output, algorithm, scratch: scratch.base)
            }
        }
        guard written == output.count else { throw .invalidValue }
    }
}
