import BytesReferenceCodecs
import CBrotli
import CBZip2
import CLZMA
import CZstd

/// The reference implementations: what they make of a stream, for comparing with ours; and their encoders, for seeds.
enum References {
    /// What a reference makes of a stream: `nil` if it refuses it. Its output is at most `CodecBody.mostOutput` bytes, else `isTooLong`.
    struct Answer {
        var bytes: [UInt8]?
        var isTooLong = false
        /// How much of the input it took, if it says so.
        var consumed: Int?
    }

    private static let room = CodecBody.mostOutput + 1

    private static func collected(_ body: (UnsafeMutablePointer<UInt8>) -> Int?) -> Answer {
        var count: Int?
        let bytes = [UInt8](unsafeUninitializedCapacity: room) { buffer, filled in
            count = body(buffer.baseAddress!)
            filled = min(count ?? 0, room)
        }
        guard let count else { return Answer() }
        return Answer(bytes: bytes, isTooLong: count >= room)
    }

    /// zlib's one member, of its container, with whatever comes after it.
    static func zlib(_ stream: [UInt8], windowBits: Int32) -> Answer {
        var state = z_stream()
        guard inflateInit2_(&state, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return Answer() }
        defer { inflateEnd(&state) }
        var consumed = 0, isShort = false
        var stream = stream
        var answer = stream.withUnsafeMutableBufferPointer { input in
            collected { output in
                state.next_in = input.baseAddress
                state.avail_in = uInt(input.count)
                state.next_out = output
                state.avail_out = uInt(room)
                let status = inflate(&state, Z_FINISH)
                consumed = Int(state.total_in)
                isShort = status == Z_BUF_ERROR && state.avail_out == 0
                return status == Z_STREAM_END || isShort ? Int(state.total_out) : nil
            }
        }
        answer.consumed = consumed
        return answer
    }

    static func brotli(_ stream: [UInt8]) -> Answer {
        var isFull = false
        let answer = collected { output in
            var count = room
            switch BrotliDecoderDecompress(stream.count, stream, &count, output) {
            case BROTLI_DECODER_RESULT_SUCCESS: return count
            // (The one-call form says no more than that it failed; a full buffer looks like damage.)
            default:
                isFull = count == room
                return nil
            }
        }
        return isFull ? Answer(bytes: [], isTooLong: true) : answer
    }

    static func zstd(_ stream: [UInt8]) -> Answer {
        var isTooLong = false
        let answer = collected { output in
            let count = ZSTD_decompress(output, room, stream, stream.count)
            // (`dstSize_tooSmall`)
            if ZSTD_isError(count) != 0 { isTooLong = ZSTD_getErrorCode(count) == ZSTD_error_dstSize_tooSmall }
            return ZSTD_isError(count) == 0 ? count : nil
        }
        return isTooLong ? Answer(bytes: [], isTooLong: true) : answer
    }

    /// One bzip2 stream.
    static func bzip2(_ stream: [UInt8]) -> Answer {
        var stream = stream, isTooLong = false
        let inputByteCount = UInt32(stream.count)
        let answer = stream.withUnsafeMutableBufferPointer { input in
            collected { output in
                var count = UInt32(room)
                let status = input.baseAddress!.withMemoryRebound(to: CChar.self, capacity: input.count) { input in
                    output.withMemoryRebound(to: CChar.self, capacity: room) { BZ2_bzBuffToBuffDecompress($0, &count, input, inputByteCount, 0, 0) }
                }
                isTooLong = status == BZ_OUTBUFF_FULL
                return status == BZ_OK ? Int(count) : nil
            }
        }
        return isTooLong ? Answer(bytes: [], isTooLong: true) : answer
    }

    /// xz: all its streams.
    static func xz(_ stream: [UInt8]) -> Answer {
        var isTooLong = false
        let answer = collected { output in
            // 0x08: `LZMA_CONCATENATED`, and 0x10: `LZMA_IGNORE_CHECK` (for SHA-256, which ours reads without checking it); macros that Swift doesn't import.
            let flags: UInt32 = stream.count > 7 && stream[7] == 10 ? 0x18 : 0x08
            var limit: UInt64 = 64 << 20, at = 0, count = 0
            let status = lzma_stream_buffer_decode(&limit, flags, nil, stream, &at, stream.count, output, &count, room)
            isTooLong = status == LZMA_BUF_ERROR && count >= room || status == LZMA_MEMLIMIT_ERROR
            return status == LZMA_OK ? count : nil
        }
        return isTooLong ? Answer(bytes: [], isTooLong: true) : answer
    }

    // MARK: Encoders

    static func bzip2Encoded(_ data: [UInt8], blockSize: Int32 = 1) -> [UInt8] {
        var data = data
        var count = UInt32(data.count + data.count / 100 + 600)
        var output = [CChar](repeating: 0, count: Int(count))
        let size = data.count
        data.withUnsafeMutableBufferPointer { input in
            input.baseAddress!.withMemoryRebound(to: CChar.self, capacity: size) { _ = BZ2_bzBuffToBuffCompress(&output, &count, $0, UInt32(size), blockSize, 0, 0) }
        }
        return output.prefix(Int(count)).map { UInt8(bitPattern: $0) }
    }

    static func xzEncoded(_ data: [UInt8], check: lzma_check = LZMA_CHECK_CRC32) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: lzma_stream_buffer_bound(data.count))
        var count = 0
        precondition(lzma_easy_buffer_encode(1, check, nil, data, data.count, &output, &count, output.count) == LZMA_OK)
        return Array(output.prefix(count))
    }

    /// A raw stream: LZMA2's chunks, or LZMA1, which ends with a marker if `isMarked`.
    static func lzmaEncoded(_ data: [UInt8], isLZMA2: Bool, literalContextBits: UInt32 = 3, literalPositionBits: UInt32 = 0, positionBits: UInt32 = 2, isMarked: Bool = false) -> [UInt8] {
        var options = lzma_options_lzma()
        precondition(lzma_lzma_preset(&options, 1) == 0)
        (options.dict_size, options.lc, options.lp, options.pb) = (1 << 16, literalContextBits, literalPositionBits, positionBits)
        // (`LZMA_LZMA1EXT_ALLOW_EOPM`, and a size that isn't known.)
        if isMarked { (options.ext_flags, options.ext_size_low, options.ext_size_high) = (1, .max, .max) }
        var output = [UInt8](repeating: 0, count: data.count * 2 + 1000)
        var count = 0
        withUnsafeMutablePointer(to: &options) { options in
            // (`LZMA_FILTER_LZMA1`, `…LZMA1EXT`, and `LZMA_FILTER_LZMA2` are macros that Swift doesn't import, as is the list's end.)
            var filters = [lzma_filter(id: isLZMA2 ? 0x21 : isMarked ? 0x4000_0000_0000_0002 : 0x4000_0000_0000_0001, options: options), lzma_filter(id: .max, options: nil)]
            precondition(lzma_raw_buffer_encode(&filters, nil, data, data.count, &output, &count, output.count) == LZMA_OK)
        }
        return Array(output.prefix(count))
    }
}
