internal import Bytes
internal import BytesCompression

/// A coder BytesCompression decodes: LZMA, LZMA2 (raw chunks, `DecompressionFormat.lzma2`), Deflate, Deflate64, bzip2,
/// PPMd (`DecompressionFormat.ppmd7z`), each through its streaming decoder.
final class DecoderStream: ByteStream {
    let input = StreamInput()
    private var decompressor: Decompressor
    /// Output still to come: the coder's unpack size, less what's been produced.
    private var remaining = 0
    /// The input has ended: the decoder is told so (`.finish`), for coders whose last bytes wait for it (PPMd).
    private var inputEnded = false

    /// A stream whose LZMA and LZMA2 windows start at `minimumWindowSize` at least (capped by each stream's dictionary):
    /// a decoder reused across folders of several sizes allocates its window once.
    init(minimumWindowSize: Int = 0) {
        decompressor = Decompressor(minimumWindowSize: minimumWindowSize)
    }

    /// Starts a stream of `format` with `size` bytes of output.
    func reset(format: DecompressionFormat, size: Int) throws(SevenZipError) {
        try rethrowing(as: { _ in SevenZipError.unsupportedFeature("the coder's properties") }) { () throws(BytesError) in
            try decompressor.reset(for: format)
        }
        remaining = size
        inputEnded = false
    }

    /// Frees the decoders' windows (after a large folder).
    func releaseMemory() {
        decompressor.releaseMemory()
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        while true {
            let progress = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: TransformProgress) in
                let progress = try self.decode(span, into: &output)
                return (progress.consumed, progress)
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
                // A frame's end (LZ4's, Zstandard's), with more to come: in what's here, or after a volume's end. The
                // stream's own end before its size when nothing is.
                if input.availableCount > 0, progress.consumed > 0 { continue }
                guard !inputEnded, input.availableCount == 0 else { throw .decoding(.insufficientData, "") }
                if try !input.fill() { inputEnded = true }
            case .needsOutput:
                return true
            case .needsInput:
                if progress.consumed > 0, input.availableCount > 0 { continue }
                // At the input's end, once more with `.finish` (which never asks for input: it ends or throws).
                guard !inputEnded else { throw .decoding(.insufficientData, "") }
                if try !input.fill() { inputEnded = true }
            }
        }
    }

    private func decode(_ span: RawSpan, into output: inout OutputRawSpan) throws(SevenZipError) -> TransformProgress {
        do throws(BytesError) {
            if inputEnded { return try decompressor.transform(span, into: &output, flush: .finish) }
            return try decompressor.decompress(span, into: &output)
        } catch .unsupported {
            throw .unsupportedFeature("a feature of the coder's stream")
        } catch {
            throw .decoding(error, "")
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
