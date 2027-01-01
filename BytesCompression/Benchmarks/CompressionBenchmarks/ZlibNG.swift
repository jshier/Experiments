import CLZ4
import CZlibNG

// References that need no more than their own library's header (zlib-ng's constants are zlib's, by the same names: a file that imports both can't use them).

/// zlib-ng's inflate through its own API, reset per stream, decoding a whole stream in one call: `ZlibInflater`'s work.
final class ZlibNGInflater {
    private var stream = zng_stream()

    /// - Parameter windowBits: -15 raw, 15 zlib, 31 gzip.
    init(windowBits: Int32) {
        precondition(zng_inflateInit2(&stream, windowBits) == Z_OK)
    }

    deinit { zng_inflateEnd(&stream) }

    /// Decodes `input` into `output`, returning the decoded size.
    func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        zng_inflateReset(&stream)
        return input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                stream.next_in = input.baseAddress
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = UInt32(output.count)
                precondition(zng_inflate(&stream, Z_FINISH) == Z_STREAM_END)
                return Int(stream.total_out)
            }
        }
    }
}

/// liblz4's decoder of raw blocks, which checks its input and its room as ours does.
enum LibLZ4 {
    static func decompress(_ input: [UInt8], into output: inout [UInt8]) -> Int {
        let size = input.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                LZ4_decompress_safe(
                    input.baseAddress!.assumingMemoryBound(to: CChar.self), output.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                    Int32(output.count)
                )
            }
        }
        precondition(size >= 0)
        return Int(size)
    }
}
