internal import Bytes
internal import BytesCompression
internal import Disk

// 7-Zip-zstd's coders, and py7zr's of the same IDs: Zstandard, Brotli, and LZ4 (what each writes: RESULTS.md, "The added
// coders"). Zstandard and LZ4 are their own frames, which BytesCompression's decoders read, skippable ones included.
// Brotli has no frames, so 7-Zip-zstd gives each piece of its output a header.

/// The header 7-Zip-zstd writes before each Brotli stream: a skippable frame's (Zstandard's and LZ4's), holding what the
/// stream takes and roughly what it decodes to.
///
///     50 2A 4D 18 | 08 00 00 00 | the stream's bytes, u32 | "BR" | its output in 64 KiB units, rounded up, u16
struct BrotliChunkHeader {
    static let byteCount = 16
    static let magic: UInt32 = 0x184D_2A50

    /// The bytes of the Brotli stream after the header.
    let packedSize: Int
    /// What the stream decodes to, rounded up to a multiple of 64 KiB.
    let roundedSize: Int

    /// The header at the start of `bytes`; `nil` for anything else, or fewer than ``byteCount`` bytes.
    init?(_ bytes: RawSpan) {
        guard bytes.byteCount >= Self.byteCount else { return nil }
        var reader = LittleEndianBytesReader(bytes)
        guard let magic = try? reader.read(UInt32.self), magic == Self.magic, let size = try? reader.read(UInt32.self), size == 8,
              let packed = try? reader.read(UInt32.self), let tag = try? reader.read(Byte2.self), tag == Byte2(ascii: "BR"),
              let units = try? reader.read(UInt16.self) else { return nil }
        packedSize = Int(packed)
        roundedSize = Int(units) << 16
    }
}

/// The Brotli coder: 7-Zip-zstd's chunks, each a header and a Brotli stream of its own, or one bare stream (py7zr's).
///
/// A chunk that's all at hand, with room for what it decodes to, is decoded straight into the output (no window, no copy);
/// others through the decoder's window.
final class BrotliStream: ByteStream {
    let input = StreamInput()
    private var decompressor = Decompressor()
    /// Output still to come.
    private var remaining = 0

    private enum State {
        /// Before the first byte: chunks or a bare stream.
        case start
        /// Before a chunk's header.
        case header
        /// In a chunk: its bytes left, its stated size, and whether any of it was decoded.
        case chunk(left: Int, size: Int, started: Bool)
        case bare(started: Bool)
    }

    private var state = State.start
    private var inputEnded = false

    /// Starts a stream with `size` bytes of output.
    func reset(size: Int) {
        remaining = size
        state = .start
        inputEnded = false
    }

    func releaseMemory() {
        decompressor.releaseMemory()
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        while true {
            switch state {
            case .start:
                try gather(4)
                let isChunked = try input.consume { bytes throws(SevenZipError) in
                    (0, bytes.byteCount >= 4 && UInt32(littleEndian: bytes.load(fromByteOffset: 0, as: UInt32.self)) == BrotliChunkHeader.magic)
                }
                if isChunked {
                    state = .header
                } else {
                    try begin()
                    state = .bare(started: false)
                }
            case .header:
                try gather(BrotliChunkHeader.byteCount)
                let header = try input.consume { bytes throws(SevenZipError) in
                    // The output isn't complete: what's here is another chunk, or damage.
                    guard bytes.byteCount >= BrotliChunkHeader.byteCount else { throw .decoding(.insufficientData, "") }
                    guard let header = BrotliChunkHeader(bytes) else { throw .decoding(.invalidValue, "") }
                    return (BrotliChunkHeader.byteCount, header)
                }
                try begin()
                state = .chunk(left: header.packedSize, size: header.roundedSize, started: false)
            case let .chunk(left, size, started):
                if input.availableCount == 0, left > 0, try !input.fill() { throw .decoding(.insufficientData, "") }
                let step = try decode(within: left, room: min(size, remaining), started: started, into: &output)
                let rest = left - step.consumed
                if step.status == .finished {
                    guard rest == 0 else { throw .decoding(.trailingData, "") }
                    state = .header
                } else {
                    state = .chunk(left: rest, size: size, started: true)
                }
                if step.produced > 0 { return true }
                if step.status == .needsInput, step.consumed == 0 || input.availableCount == 0 {
                    // A unit longer than what's at hand: more, which the chunk must have.
                    guard rest > 0, try input.availableCount >= rest ? false : input.fill() else { throw .decoding(.insufficientData, "") }
                }
            case let .bare(started):
                let step = try decode(within: inputEnded ? input.availableCount : nil, room: remaining, started: started, into: &output)
                state = .bare(started: true)
                if step.produced > 0 { return true }
                switch step.status {
                case .finished: throw .decoding(.insufficientData, "") // Before the coder's size.
                case .needsOutput: return true
                case .needsInput:
                    if step.consumed > 0, input.availableCount > 0 { continue }
                    guard !inputEnded else { throw .decoding(.insufficientData, "") }
                    if try !input.fill() { inputEnded = true }
                }
            }
        }
    }

    /// Fills the input until `count` bytes are at hand, or it ends.
    private func gather(_ count: Int) throws(SevenZipError) {
        while input.availableCount < count, try input.fill() {}
    }

    /// The decoder ready for a new stream.
    private func begin() throws(SevenZipError) {
        // Can't throw: the format has no parameters.
        try rethrowing(as: { SevenZipError.decoding($0, "") }) { () throws(BytesError) in try decompressor.reset(for: .brotli) }
    }

    /// Decodes what's at hand of the current stream, whose bytes left are `within` (`nil`: unknown), and which has at most
    /// `room` bytes of output.
    private func decode(within left: Int?, room: Int, started: Bool, into output: inout OutputRawSpan) throws(SevenZipError) -> TransformProgress {
        let progress = try input.consume { bytes throws(SevenZipError) -> (consumed: Int, result: TransformProgress) in
            let isWhole = left.map { $0 <= bytes.byteCount } ?? false
            let stream = isWhole ? bytes.extracting(0..<left!) : bytes
            let before = output.byteCount
            do throws(BytesError) {
                if isWhole, !started, output.freeCapacity >= room {
                    let consumed = try decompressor.decompressAll(stream, into: &output)
                    return (consumed, TransformProgress(consumed: consumed, produced: output.byteCount - before, status: .finished))
                }
                let progress = try decompressor.transform(stream, into: &output, flush: isWhole ? .finish : .none)
                return (progress.consumed, progress)
            } catch .insufficientCapacity {
                // More than the chunk's header, or the folder, says.
                throw .sizeMismatch("", expected: UInt64(room), actual: UInt64(room) + 1)
            } catch {
                // Brotli's "large windows" (`-m0=brotli:long=…`), an extension of the format: a stream starting with the
                // window size RFC 7932 reserves. Said so only in a chunk, whose header shows this isn't garbage (a wrong
                // password's).
                if !started, case .chunk = state, stream.byteCount > 0, stream.byte(at: 0) & 0x7F == 0x11 {
                    throw .unsupportedFeature("Brotli's large windows")
                }
                throw .decoding(error, "")
            }
        }
        guard progress.produced <= remaining else {
            throw .sizeMismatch("", expected: UInt64(remaining), actual: UInt64(progress.produced))
        }
        remaining -= progress.produced
        return progress
    }
}

/// How a run of a folder's packed bytes is decoded apart from the rest.
enum RunFormat: Sendable, Hashable {
    /// Chunks from a dictionary reset on.
    case lzma2(dictionarySize: Int)
    /// 7-Zip-zstd's Brotli chunks.
    case brotli
    /// LZ4 frames.
    case lz4
}

/// Decodes runs (``RunFormat``): one per worker, its decoders made on the first run that needs each.
final class RunDecoder {
    private var decoder: DecoderStream?
    private var brotli: BrotliStream?
    private let readsWhole: Bool

    /// - Parameter readsWhole: As ``FolderDecoder``'s.
    init(readsWhole: Bool) {
        self.readsWhole = readsWhole
    }

    /// Starts the run at `packed` of the archive, `size` bytes of output.
    func start(_ format: RunFormat, _ archive: MappedParts, packed: Range<Int>, size: Int) throws(SevenZipError) -> any ByteStream {
        if format == .brotli {
            let stream = brotli ?? BrotliStream()
            brotli = stream
            stream.reset(size: size)
            stream.input.reset(archive, range: packed, readsWhole: readsWhole)
            return stream
        }
        let stream = decoder ?? DecoderStream()
        decoder = stream
        switch format {
        case let .lzma2(dictionarySize): try stream.reset(format: .lzma2(dictionarySize: dictionarySize, sizeHint: size), size: size)
        case .lz4, .brotli: try stream.reset(format: .lz4Frame, size: size)
        }
        stream.input.reset(archive, range: packed, readsWhole: readsWhole)
        return stream
    }

    /// Frees the decoders' memory.
    func releaseMemory() {
        decoder?.releaseMemory()
        brotli?.releaseMemory()
    }
}
