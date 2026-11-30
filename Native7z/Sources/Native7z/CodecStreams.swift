internal import Bytes
internal import BytesCompression

/// A coder BytesCompression decodes: LZMA, LZMA2, Deflate, Deflate64, bzip2, each through its streaming decoder.
///
/// 7z's LZMA2 coder stores raw LZMA2 chunks, a format `Decompressor` takes only inside an `.xz` stream: the coder
/// feeds the decoder a stream header and a block header it makes (the block's filter the LZMA2 dictionary from the
/// coder's property), then the chunks, and stops once it has the coder's output size, never reaching the index and
/// footer an xz file would have. (A raw `DecompressionFormat.lzma2` would remove the 24 bytes and their CRCs:
/// RESULTS.md's proposals.)
final class DecoderStream: ByteStream {
    let input = StreamInput()
    private var decompressor = Decompressor()
    /// Output still to come: the coder's unpack size, less what's been produced.
    private var remaining = 0
    /// Bytes fed to the decoder before the input (LZMA2's xz framing), and how many it has taken.
    private var prefix: [UInt8] = []
    private var prefixConsumed = 0

    /// Starts a stream of `format` with `size` bytes of output.
    func reset(format: DecompressionFormat, size: Int, prefix: [UInt8] = []) throws(SevenZipError) {
        do throws(BytesError) {
            try decompressor.reset(for: format)
        } catch {
            throw .unsupportedFeature("the coder's properties")
        }
        remaining = size
        self.prefix = prefix
        prefixConsumed = 0
    }

    /// Frees the decoders' windows (after a large folder).
    func releaseMemory() {
        decompressor.releaseMemory()
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        while true {
            let progress: TransformProgress
            if prefixConsumed < prefix.count {
                let prefix = prefix
                let start = prefixConsumed
                progress = try decode(prefix.span.bytes.extracting(start..<prefix.count), into: &output)
                prefixConsumed += progress.consumed
            } else {
                progress = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: TransformProgress) in
                    let progress = try self.decode(span, into: &output)
                    return (progress.consumed, progress)
                }
            }
            if progress.produced > 0 {
                guard progress.produced <= remaining else {
                    throw .sizeMismatch("", expected: UInt64(remaining), actual: UInt64(progress.produced))
                }
                remaining -= progress.produced
                return true
            }
            switch progress.status {
            case .finished:
                // The stream ended before its size.
                throw .decoding(.insufficientData, "")
            case .needsOutput:
                return true
            case .needsInput:
                if prefixConsumed < prefix.count {
                    guard progress.consumed > 0 else { throw .decoding(.invalidValue, "") }
                    continue
                }
                if progress.consumed > 0, input.availableCount > 0 { continue }
                guard try input.fill() else { throw .decoding(.insufficientData, "") }
            }
        }
    }

    private func decode(_ span: RawSpan, into output: inout OutputRawSpan) throws(SevenZipError) -> TransformProgress {
        do throws(BytesError) {
            return try decompressor.decompress(span, into: &output)
        } catch .unsupported {
            throw .unsupportedFeature("a feature of the coder's stream")
        } catch {
            throw .decoding(error, "")
        }
    }

    // MARK: Formats

    /// The xz framing that carries raw LZMA2 chunks: a stream header (no check) and a block header whose one filter is
    /// LZMA2 with `dictionaryByte`.
    static func xzPrefix(dictionaryByte: UInt8) -> [UInt8] {
        var bytes: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0x00, 0x00]
        appendLittleEndian(CRC32.checksum([UInt8](arrayLiteral: 0x00, 0x00).span.bytes), to: &bytes)
        // Block header: size (3 + 1) × 4 = 12 bytes, flags (one filter, no sizes), LZMA2 (0x21) with one property
        // byte, padding, CRC-32.
        let header: [UInt8] = [0x02, 0x00, 0x21, 0x01, dictionaryByte, 0x00, 0x00, 0x00]
        bytes.append(contentsOf: header)
        appendLittleEndian(CRC32.checksum(header.span.bytes), to: &bytes)
        return bytes
    }

    private static func appendLittleEndian(_ value: UInt32, to bytes: inout [UInt8]) {
        for shift in stride(from: 0, to: 32, by: 8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }
}

/// A filter coder (BCJ and the other branch converters, Delta, byte swaps): its input staged in a buffer, converted
/// in place, and handed on. A converter's unfinished tail (part of an instruction) waits for the next bytes, and passes
/// unconverted at the stream's end.
final class FilterStream: ByteStream {
    let input = StreamInput()
    private var filter = Filter(kind: .x86, startOffset: 0)
    private let buffer = RawStorage(byteCount: 256 << 10)
    /// `buffer[outputStart..<converted]` is ready to hand on; `buffer[converted..<end]` waits for more bytes.
    private var outputStart = 0
    private var converted = 0
    private var end = 0
    private var inputDone = false
    private var remaining = 0

    func reset(_ filter: Filter, size: Int) {
        self.filter = filter
        outputStart = 0
        converted = 0
        end = 0
        inputDone = false
        remaining = size
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        let storage = buffer
        while true {
            if outputStart < converted {
                let count = min(converted - outputStart, output.freeCapacity, remaining)
                output.append(copying: storage.bytes(outputStart..<(outputStart + count)))
                outputStart += count
                remaining -= count
                return true
            }
            // Everything converted was handed on: move the tail to the front, then read more after it.
            let tail = end - converted
            if tail > 0, converted > 0 {
                // Unsafe: the buffer's own bytes moved to its front (`memmove`); the stream is their only user.
                unsafe storage.base.copyMemory(from: storage.base + converted, byteCount: tail)
            }
            outputStart = 0
            converted = 0
            end = tail
            if inputDone {
                guard end > 0 else { throw .decoding(.insufficientData, "") }
                converted = end
                continue
            }
            if input.availableCount == 0, try !(input.fill()) {
                inputDone = true
                continue
            }
            let start = end
            let copied = try unsafe storage.withOutputRawSpan(overwriting: start..<storage.byteCount) { space throws(SevenZipError) -> Int in
                try input.copy(into: &space)
            }
            end += copied
            // Unsafe: the buffer's bytes `0..<end`, which only this stream reads or writes.
            converted = unsafe storage.withMutableBytes(0..<end) { filter.process(&$0) }
        }
    }
}
