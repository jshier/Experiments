import BytesReferenceCodecs
import CBrotli
import CLibDeflate
import CLZMA

// The reference codecs, each holding its state across iterations as the Bytes codecs do, so benchmarks
// measure coding, not setup. Inputs and outputs are preallocated arrays.

/// zlib's inflate, reset per stream, decoding a whole stream in one call.
final class ZlibInflater {
    private var stream = z_stream()

    /// - Parameter windowBits: -15 raw, 15 zlib, 31 gzip.
    init(windowBits: Int32) {
        precondition(inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
    }

    deinit { inflateEnd(&stream) }

    /// Decodes `input` into `output`, returning the decoded size.
    func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        inflateReset(&stream)
        return input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = uInt(output.count)
                precondition(inflate(&stream, Z_FINISH) == Z_STREAM_END)
                return Int(stream.total_out)
            }
        }
    }

    /// Decodes the gzip members in `input` into `output` one after another, as `gunzip` does: `inflateReset` after
    /// each member's end, while input remains. Returns the decoded size.
    func decompressMembers(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        inflateReset(&stream)
        return input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = uInt(output.count)
                while true {
                    precondition(inflate(&stream, Z_FINISH) == Z_STREAM_END)
                    if stream.avail_in == 0 { return output.count - Int(stream.avail_out) }
                    inflateReset(&stream) // The next member; the input and output pointers stay.
                }
            }
        }
    }
}

/// zlib's deflate at a level, reset per stream.
final class ZlibDeflater {
    private var stream = z_stream()

    init(level: Int32, windowBits: Int32) {
        precondition(deflateInit2_(&stream, level, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
    }

    deinit { deflateEnd(&stream) }

    func compress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        deflateReset(&stream)
        return input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = uInt(output.count)
                precondition(deflate(&stream, Z_FINISH) == Z_STREAM_END)
                return Int(stream.total_out)
            }
        }
    }
}

/// libdeflate: whole buffers only.
final class LibDeflate {
    enum Format { case raw, zlib, gzip }

    private let decompressor = libdeflate_alloc_decompressor()!
    private let compressor: OpaquePointer?
    let format: Format

    init(format: Format, level: Int32 = 6) {
        self.format = format
        compressor = libdeflate_alloc_compressor(level)
    }

    deinit {
        libdeflate_free_decompressor(decompressor)
        libdeflate_free_compressor(compressor)
    }

    func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        var actual = 0
        let result = input.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                switch format {
                case .raw: libdeflate_deflate_decompress(decompressor, input.baseAddress, input.count, output.baseAddress, output.count, &actual)
                case .zlib: libdeflate_zlib_decompress(decompressor, input.baseAddress, input.count, output.baseAddress, output.count, &actual)
                case .gzip: libdeflate_gzip_decompress(decompressor, input.baseAddress, input.count, output.baseAddress, output.count, &actual)
                }
            }
        }
        precondition(result == LIBDEFLATE_SUCCESS)
        return actual
    }

    func compress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        let size = input.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                switch format {
                case .raw: libdeflate_deflate_compress(compressor, input.baseAddress, input.count, output.baseAddress, output.count)
                case .zlib: libdeflate_zlib_compress(compressor, input.baseAddress, input.count, output.baseAddress, output.count)
                case .gzip: libdeflate_gzip_compress(compressor, input.baseAddress, input.count, output.baseAddress, output.count)
                }
            }
        }
        precondition(size > 0)
        return size
    }
}

/// Apple's Compression framework, buffer API with a preallocated scratch buffer (BytesReferenceCodecs' `Codec`).
/// `.zlib` is raw DEFLATE. Only where Compression is (`BytesReferenceCodecs.AppleCompression.isAvailable`).
final class AppleCompression {
    private let codec: BytesReferenceCodecs.AppleCompression.Codec

    init(algorithm: BytesReferenceCodecs.AppleCompression.Algorithm) {
        codec = BytesReferenceCodecs.AppleCompression.Codec(algorithm)
    }

    func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        let size = codec.decode(input, into: &output)
        precondition(size > 0)
        return size
    }

    func compress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        let size = codec.encode(input, into: &output)
        precondition(size > 0)
        return size
    }
}

/// Google's brotli. Its decoder has no reset, so each stream gets a new state (allocations included, as
/// for any client of the library).
enum GoogleBrotli {
    static func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                var availableIn = input.count
                var nextIn = input.baseAddress
                var availableOut = output.count
                var nextOut = output.baseAddress
                let state = BrotliDecoderCreateInstance(nil, nil, nil)
                defer { BrotliDecoderDestroyInstance(state) }
                let result = BrotliDecoderDecompressStream(state, &availableIn, &nextIn, &availableOut, &nextOut, nil)
                precondition(result == BROTLI_DECODER_RESULT_SUCCESS)
                return output.count - availableOut
            }
        }
    }

    /// For checks: the decoded size, or -1 if the stream doesn't decode in one call into `output`.
    static func decompressIfValid(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                var size = output.count
                let result = BrotliDecoderDecompress(input.count, input.baseAddress, &size, output.baseAddress)
                return result == BROTLI_DECODER_RESULT_SUCCESS ? size : -1
            }
        }
    }

    static func compress(_ input: [UInt8], quality: Int32, into output: inout [UInt8]) -> Int {
        input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                var size = output.count
                let ok = BrotliEncoderCompress(quality, BROTLI_DEFAULT_WINDOW, BROTLI_MODE_GENERIC, input.count, input.baseAddress, &size, output.baseAddress)
                precondition(ok == BROTLI_TRUE)
                return size
            }
        }
    }
}

enum ZlibChecksums {
    static func adler32(_ bytes: [UInt8], continuing value: UInt32 = 1) -> UInt32 {
        bytes.withUnsafeBufferPointer { UInt32(CZlib.adler32(uLong(value), $0.baseAddress, uInt($0.count))) }
    }

    static func crc32(_ bytes: [UInt8], continuing value: UInt32 = 0) -> UInt32 {
        bytes.withUnsafeBufferPointer { UInt32(CZlib.crc32(uLong(value), $0.baseAddress, uInt($0.count))) }
    }
}

enum LibDeflateChecksums {
    static func adler32(_ bytes: [UInt8], continuing value: UInt32 = 1) -> UInt32 {
        bytes.withUnsafeBytes { libdeflate_adler32(value, $0.baseAddress, $0.count) }
    }

    static func crc32(_ bytes: [UInt8], continuing value: UInt32 = 0) -> UInt32 {
        bytes.withUnsafeBytes { libdeflate_crc32(value, $0.baseAddress, $0.count) }
    }
}

/// liblzma's CRC-64 (`.xz`'s), and the C library's XXH64 (`XXHash64Reference`: libzstd's on macOS, libxxhash's on
/// Linux).
enum ReferenceHashes {
    static func crc64(_ bytes: [UInt8], continuing value: UInt64 = 0) -> UInt64 {
        bytes.withUnsafeBufferPointer { lzma_crc64($0.baseAddress, $0.count, value) }
    }

    static func xxh64(_ bytes: [UInt8], seed: UInt64 = 0) -> UInt64 {
        bytes.withUnsafeBytes { XXHash64Reference.hash($0.baseAddress, count: $0.count, seed: seed) }
    }
}
