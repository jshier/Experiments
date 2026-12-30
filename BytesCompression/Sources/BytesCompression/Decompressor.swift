public import Bytes

/// A compressed format a ``Decompressor`` decodes, with what its container records about the stream.
///
/// ```swift
/// var decompressor = Decompressor()
/// try decompressor.reset(for: .xz(sizeHint: entry.uncompressedSize))   // zip's method 95
/// let progress = try decompressor.decompress(payload, into: &output)
/// ```
public enum DecompressionFormat: Hashable, Sendable {
    /// DEFLATE (RFC 1951) in its container: raw (zip's method 8, PNG), zlib, or gzip (one member or several). Streams,
    /// and decodes into the caller's buffers after history (`historySize`).
    case deflate(DeflateFormat)
    /// PKWARE's Deflate64 (zip's method 9), raw. Streams, and decodes into the caller's buffers after history.
    case deflate64
    /// Brotli (RFC 7932). Streams.
    case brotli
    /// Zstandard (RFC 8878): one frame or several. Streams.
    ///
    /// - Parameters:
    ///   - maximumWindowSize: The largest window streaming may allocate: a frame needing more is refused
    ///     (``BytesError/limitExceeded``) before anything is allocated. 128 MB (the decoder's own default) unless the
    ///     container sets its own: HTTP's `zstd` content coding, 8 MB (RFC 9659 §3).
    ///   - sizeHint: The most the data decodes to, when the container records it (zip does): no frame's window is
    ///     larger, so a frame without a content size can't make the decoder reserve a 128 MB window for a small
    ///     entry. Matches reaching further back than the hint are refused.
    // The default is `ZstdDecoder.defaultMaximumWindowSize`'s value: a public case's default can't name the package
    // decoder (only `Decompressor` is public), and `ZstdDecoderTests` checks the two agree.
    case zstd(maximumWindowSize: Int = 1 << 27, sizeHint: Int? = nil)
    /// bzip2: one stream or several. Streams.
    case bzip2
    /// Raw LZMA (LZMA1): zip's method 14 after its 4-byte header and the properties, `.lzma` files after their
    /// 13-byte header. Streams.
    ///
    /// - Parameters:
    ///   - properties: lc, lp, pb, and the dictionary size, from the container.
    ///   - uncompressedSize: The decompressed size, if the container states it: the stream may then end with an end
    ///     marker or without one (but see `endsWithMarker`). With `nil`, it must end with an end marker.
    ///   - endsWithMarker: The stream ends with its end marker though the container states `uncompressedSize` (zip's
    ///     general-purpose flag bit 1): it decodes to the marker, a stream decoding past the size throws
    ///     ``BytesError/mismatch`` at the first byte past, and the streaming window is no larger. A stream ending
    ///     sooner isn't checked (the container compares sizes).
    case lzma(LZMAProperties, uncompressedSize: Int? = nil, endsWithMarker: Bool = false)
    /// `.xz` files (zip's method 95, and Apple Encrypted Archives' LZMA segments). Streams.
    ///
    /// - Parameter sizeHint: The file's decompressed size, if the container records it (zip does): the streaming
    ///   window starts no larger. It only sizes memory: a file decoding to more grows the window, and never fails for
    ///   it (the stream's own sizes, in its block headers and index, are checked: ``BytesError/mismatch``).
    case xz(sizeHint: Int? = nil)
    /// Raw LZMA2 chunks, through the end marker (a 0 control byte), without xz's framing: 7z's LZMA2 coder. Streams.
    ///
    /// - Parameters:
    ///   - dictionarySize: The dictionary size the stream was made with (7z's property byte:
    ///     ``LZMAProperties/lzma2DictionarySize(_:)``): matches reaching farther are refused (``BytesError/invalidValue``).
    ///     The decompressor's ``Decompressor/maximumDictionarySize`` limits the window it keeps.
    ///   - sizeHint: As ``xz(sizeHint:)``'s: only sizes memory.
    case lzma2(dictionarySize: Int, sizeHint: Int? = nil)
    /// Apple's LZFSE (`bvx2`, `bvx1`, `bvx-`, `bvxn` blocks, ending with `bvx$`): `.lzfse` files, `compression_tool`'s
    /// output, and Apple Archive's `pbze` blocks. Streams, a block at a time, with a 256 KiB history.
    case lzfse
    /// Apple's LZVN, a raw stream. Whole buffers only.
    case lzvn
    /// LZ4: one raw block (Apple Encrypted Archives' segments; whole buffers only, and it needs its decoded size,
    /// ``Decompressor/decompressAll(_:into:decodedSize:)``), or Compression's `bv41` frames (`framed`: Apple's `.lz4`,
    /// `compression_tool`'s output, `pbz4` blocks; streams, a block at a time).
    case lz4(framed: Bool)
    /// Apple's LZBITMAP. Whole buffers only.
    case lzbitmap
    /// Apple's LZRAVEN. Whole buffers only.
    case lzraven
    /// The LZ4 frame format (`04 22 4D 18`): the `lz4` tool's `.lz4` files, one frame or several, with skippable frames
    /// and the legacy frame (`lz4 -l`). Streams. (Compression's own LZ4 frames are ``lz4(framed:)``.)
    case lz4Frame
    /// compress(1)'s LZW (`1F 9D`): `.Z` files. Streams. The format has no end of its own: the stream ends with the
    /// input.
    case lzw
    /// lzip (`LZIP`): `lzip`'s and `plzip`'s `.lz` files, one member or several (each LZMA with a CRC-32 and sizes),
    /// versions 0 and 1. Bytes after the last member that don't start `LZIP` end the data, unconsumed, as
    /// `xz --format=lzip -d` leaves them. Streams.
    case lzip
    /// A StuffIt archive's fork (classic and StuffIt 5's methods 2, 3, 5, 6, 8, 13, and 15: ``StuffItCoding``). Streams.
    ///
    /// - Parameters:
    ///   - coding: The fork's method.
    ///   - decodedSize: The fork's size as the archive's entry header states it: decoding stops there (archives whose
    ///     stream goes on decode the same). With `nil`, the stream ends at its own end (methods 13 and 15, MW's end
    ///     code) or the input's. (Unlike the shared shape's "past a stated size is `.mismatch`": XADMaster's behavior,
    ///     kept by decision; see the StuffIt plan's "Decisions to revisit".) Arsenic's blocks are limited by
    ///     ``Decompressor/maximumDictionarySize`` (at most 2^24 bytes, 5 bytes of memory each).
    case stuffIt(StuffItCoding, decodedSize: Int? = nil)
    /// An LHA archive's file (``LHACoding``). Streams. Nothing in it marks its end: `decodedSize`, the header's, does. Without
    /// one, the static Huffman methods (`-lh4-` to `-lhx-`) end at the input's end; the others need it (``BytesError/invalidValue``
    /// from ``Decompressor/reset(for:)``).
    case lha(LHACoding, decodedSize: Int? = nil)
    /// A ZIP entry of PKZIP 1's methods: Shrink, Reduce, Implode (zip's 1 through 6, ``PKZIPCoding``). Streams. Nothing in it marks its
    /// end: `decodedSize`, the entry's, does (without one, ``Decompressor/reset(for:)`` throws ``BytesError/invalidValue``). An Implode
    /// stream of PKZIP 1.01 or 1.02 is another coding (``PKZIPCoding/implode(has8KWindow:hasLiteralTree:hasPKZIP101Lengths:)``).
    case pkzip(PKZIPCoding, decodedSize: Int? = nil)
    /// A 7z PPMd coder's stream (method 030401: ``PPMd7zDecoder``). Streams.
    ///
    /// - Parameters:
    ///   - parameters: The coder's order and memory (``PPMd7zParameters/init(properties:)``). A model larger than
    ///     ``Decompressor/maximumDictionarySize`` throws ``BytesError/limitExceeded`` before it's allocated.
    ///   - decodedSize: The coder's unpack size: the stream decodes to exactly that many bytes (an end marker before
    ///     them throws ``BytesError/invalidValue``). With `nil`, its end marker ends it.
    case ppmd7z(PPMd7zParameters, decodedSize: Int? = nil)
    /// The stream of a ZIP entry compressed with PPMd (method 98: ``PPMdZipDecoder``), after its 2-byte header. Streams.
    ///
    /// - Parameters:
    ///   - parameters: The header's order, memory, and restoration (``PPMdZipParameters/init(zipHeader:)``). A model larger than
    ///     ``Decompressor/maximumDictionarySize`` throws ``BytesError/limitExceeded`` before it's allocated.
    ///   - decodedSize: The entry's size, as ``ppmd7z(_:decodedSize:)``'s.
    case ppmdZip(PPMdZipParameters, decodedSize: Int? = nil)

    /// Zstandard for HTTP's `zstd` content coding (RFC 9659 §3): frames needing a window over 8 MiB are refused
    /// (``BytesError/limitExceeded``) before anything is allocated. ``CompressionFormat/zstdForHTTP(level:)`` encodes
    /// within it.
    public static var zstdForHTTP: Self { .zstd(maximumWindowSize: 8 << 20) }

    /// Whether ``Decompressor/decompress(_:into:)`` decodes it in pieces: everything but raw LZ4 blocks, LZVN,
    /// LZBITMAP, and LZRAVEN, which decode only whole buffers (``Decompressor/decompressAll(_:into:decodedSize:)``).
    public var isStreamable: Bool {
        switch self {
        case .deflate, .deflate64, .brotli, .zstd, .bzip2, .lzma, .xz, .lzma2, .lzfse, .lz4(framed: true), .lz4Frame, .lzw, .lzip, .stuffIt, .lha, .pkzip, .ppmd7z, .ppmdZip: true
        case .lzvn, .lz4(framed: false), .lzbitmap, .lzraven: false
        }
    }

    /// Whether a stream's last bytes are decoded only once the decoder is told that its input has ended (``Decompressor/transform(_:into:flush:)``'s `.finish`):
    /// 7z's and ZIP's PPMd, whose symbols can't be left in the middle, so one is decoded only with the most that one can read there. Every other format's decoder ends
    /// by itself.
    package var waitsForFinish: Bool {
        switch self {
        case .ppmd7z, .ppmdZip: true
        default: false
        }
    }

    /// Whether another stream may follow the end of one, decoded as its continuation: gzip members, Zstandard and LZ4
    /// frames, xz and bzip2 streams; and `.Z` files, whose end is wherever the input ends. A decoder of these that
    /// reports ``TransformStatus/finished`` with input still to come may go on when given more
    /// (`endIsFinal(unconsumed:inputEnded:)`).
    public var allowsConcatenation: Bool {
        switch self {
        case .deflate(.gzip), .zstd, .xz, .bzip2, .lz4Frame, .lzw, .lzip: true
        default: false
        }
    }

    /// Whether bytes after a whole file's stream make the file damaged: Brotli's (`brotli -d`: "corrupt input") and
    /// LZMA_Alone's (`xz --format=lzma -d`: "Compressed data is corrupt"). The others' tools ignore them (Apple's LZFSE
    /// and LZ4 frames, bzip2 after a stream), read them as the next stream (and fail there), or end with the input
    /// (`.Z`). For file readers (BytesCompressionAsync's stream sources): a container's stream ends where it says.
    @usableFromInline
    package var rejectsTrailingBytes: Bool {
        switch self {
        case .brotli, .lzma: true
        default: false
        }
    }

    /// Whether a stream's end, reported by its decoder with `unconsumed` bytes of the input it was given left over, is
    /// the end of the data: always when the input has ended or the format doesn't concatenate; otherwise only when the
    /// decoder saw what follows and left it, which only bzip2 does (four or more bytes that aren't a `BZh` header).
    /// gzip, Zstandard, LZ4 frames, xz, and LZW report an end only with all their input consumed (a following byte is
    /// read as the next stream's start, or LZW's next code); bzip2 also reports one with 1–3 bytes left, too few to
    /// tell.
    ///
    /// - Parameters:
    ///   - unconsumed: The input bytes the decoder didn't consume.
    ///   - inputEnded: Whether no more input will come.
    @inlinable
    public func endIsFinal(unconsumed: Int, inputEnded: Bool) -> Bool {
        guard !inputEnded, allowsConcatenation else { return true }
        switch self {
        case .bzip2, .lzip: return unconsumed >= 4
        default: return false
        }
    }

    /// For the formats that decode straight into the caller's buffers
    /// (``Decompressor/decompress(_:into:historyCount:)``), how much of the latest output each buffer must start
    /// with: DEFLATE's 32 KB window, Deflate64's 64 KB, LZ4's 64 KiB (frames of either kind), LZFSE's 256 KiB (its
    /// matches reach 262,139 bytes back). `nil` for the others, which keep their own windows.
    public var historySize: Int? {
        switch self {
        case .deflate: DeflateVariant.deflate.windowSize
        case .deflate64: DeflateVariant.deflate64.windowSize
        case .lz4Frame: LZ4FrameDecoder.historySize
        case .lz4(framed: true): AppleFrameStream.historySize(.lz4)
        case .lzfse: AppleFrameStream.historySize(.lzfse)
        case let .lha(coding, _): coding.historySize
        default: nil
        }
    }

    /// For the formats that stream, the input a call ideally has at once, when it's more than the unit: the LZ4 frame
    /// format's largest block (4 MiB), so its blocks decode from the input rather than being collected first.
    package var preferredInputByteCount: Int? {
        switch self {
        case .lz4Frame: LZ4FrameDecoder.maximumBlockSize &+ 8
        default: nil
        }
    }

    /// For the formats that stream, the most unconsumed input their decoder needs before it can make progress (its
    /// `ByteTransform.maximumUnitByteCount`): a buffer between it and its source holds at least this much, or a stream
    /// can stall with the buffer full. `nil` for the formats that decode only whole buffers (``isStreamable``).
    ///
    /// DEFLATE and Deflate64: 289 bytes (a dynamic block's header); Brotli: 451 (a command tree's prefix code; a
    /// meta-block's header is read a prefix code and context map entry at a time); Zstandard, Apple's LZFSE and LZ4
    /// frames, LZ4 frames, and LZW: 1 (they keep partial units themselves); bzip2: 1,324 (one Huffman table's code
    /// lengths); raw LZMA: 20; xz and raw LZMA2: 65,542 (an LZMA2 chunk).
    public var maximumUnitByteCount: Int? {
        switch self {
        case .deflate, .deflate64: DeflateDecoder.maximumUnitByteCount
        case .brotli: BrotliDecoder.maximumUnitByteCount
        case .zstd: ZstdDecoder.maximumUnitByteCount
        case .bzip2: BZip2Decoder.maximumUnitByteCount
        case .lzma: LZMADecoder.maximumUnitByteCount
        case .xz, .lzma2: XZDecoder.maximumUnitByteCount
        case .lzfse, .lz4(framed: true): 1
        case .lz4Frame: LZ4FrameDecoder.maximumUnitByteCount
        case .lzw: LZWDecoder.maximumUnitByteCount
        case .lzip: LzipDecoder.maximumUnitByteCount
        case let .stuffIt(coding, _): coding.maximumUnitByteCount
        case let .lha(coding, _): coding.maximumUnitByteCount
        case .pkzip: PKZIPDecoder.maximumUnitByteCount
        case .ppmd7z: PPMd7zDecoder.maximumUnitByteCount
        case .ppmdZip: PPMdZipDecoder.maximumUnitByteCount
        case .lzvn, .lz4(framed: false), .lzbitmap, .lzraven: nil
        }
    }
}

/// One decoder for every format here, with each format's state made on first use and kept: a client that decodes
/// entries of several formats (an archive's methods, an encrypted archive's segments) resets it per entry and
/// allocates nothing after each format's first.
///
/// ```swift
/// var decompressor = Decompressor()
///
/// // Whole buffers: a segment into exactly its decoded size.
/// try decompressor.reset(for: .lzfse)
/// let consumed = try decompressor.decompressAll(segment, into: &output, decodedSize: rawSize)
///
/// // Streams: a zip entry a chunk at a time.
/// try decompressor.reset(for: .bzip2)
/// let progress = try decompressor.decompress(payload, into: &chunk)
///
/// // DEFLATE into the caller's buffers, after the history moved to their front.
/// try decompressor.reset(for: .deflate64)
/// let step = try decompressor.decompress(payload, into: &buffer, historyCount: history)
/// ```
///
/// Each call goes to the format's own decoder (``DeflateDecoder``, `BZip2Decoder`, `XZDecoder`, …) after one
/// `switch`: their loops are unchanged. Raw LZMA and xz share one streaming window: the one decoding has it.
/// It's `~Copyable` because it owns the decoders' memory.
@safe
public struct Decompressor: ~Copyable {
    /// The format the decoder was last reset for; `nil` before the first.
    public private(set) var format: DecompressionFormat?
    /// Whether the data the last ``decompressAll(_:into:decodedSize:)`` decoded carried a check of its own that was
    /// verified: for a whole `.xz` file, `true` when every stream's check was CRC-32 or CRC-64, `false` when one's was
    /// none or SHA-256 (read, not verified). `nil` for the other formats and for streaming calls (their decoders don't
    /// say), and after a failure.
    public private(set) var dataCheckVerified: Bool?

    /// Which decoder the current format uses.
    private enum Codec {
        case none, deflate, deflate64, brotli, zstd, bzip2, lzma, xz, lzfse, lzvn, lz4Raw, lz4Framed, lzbitmap, lzraven, lz4Frame, lzw, lzip, stuffIt, lha, pkzip, ppmd7z, ppmdZip
    }

    private var codec: Codec
    /// A raw LZMA, xz, LZFSE, or framed LZ4 stream was started (``reset(for:)``) and its streaming decoder not yet made
    /// or reset.
    private var streamPending = false

    // Each made on its first stream, then kept.
    /// DEFLATE in every container (raw, zlib, gzip): one decoder, reset to each stream's. (Its window and tables are
    /// 184 KiB; one decoder per container took that three times over.)
    private var deflate: DeflateDecoder?
    private var deflate64: DeflateDecoder?
    private var brotli: BrotliDecoder?
    private var zstd: ZstdDecoder?
    private var bzip2: BZip2Decoder?
    /// Streaming raw LZMA and xz.
    private var lzma: LZMADecoder?
    private var xz: XZDecoder?
    /// Whole buffers of raw LZMA and xz, decoded straight into the caller's output (no window).
    private var lzma2: LZMA2Decoder?
    /// Whole buffers of LZFSE (made on the first).
    private var lzfse: LZFSEDecoder?
    private var lzbitmap: LZBitmapDecoder?
    private var lzraven: LZRAVENDecoder?
    /// Streaming Apple's LZFSE and framed LZ4, a block at a time.
    private var lzfseStream: AppleFrameStream?
    private var lz4Stream: AppleFrameStream?
    private var lz4Frame: LZ4FrameDecoder?
    private var lzw: LZWDecoder?
    /// lzip: its LZMA decoder's window is shared with raw LZMA's and xz's.
    private var lzip: LzipDecoder?
    private var stuffIt: StuffItDecoders?
    private var lha: LHADecoders?
    private var pkzip: PKZIPDecoder?
    private var ppmd7z: PPMd7zDecoder?
    private var ppmdZip: PPMdZipDecoder?

    /// The default ``maximumDictionarySize``: 4 GiB, more than any raw LZMA or xz header can state (their dictionary
    /// sizes are 32 bits), so by default no stream is refused for its dictionary: 7-Zip writes LZMA dictionaries up to
    /// 3.75 GiB, and xz decodes with no limit. A window is mapped, and only the pages a stream's output reaches become
    /// resident: a large dictionary costs memory only as far as the stream fills it.
    public static var defaultMaximumDictionarySize: Int { 1 << 32 }

    /// The most dictionary a streaming raw LZMA or xz window keeps: a stream whose dictionary is larger decodes until
    /// its output outgrows this (plus the window's room), then throws ``BytesError/limitExceeded`` (a small stream with
    /// a large dictionary in its header decodes). Whole-buffer decoding (``decompressAll(_:into:decodedSize:)``) has no
    /// window and no limit.
    public let maximumDictionarySize: Int

    /// The least window a raw LZMA, LZMA2, or xz stream with a known size starts with (never more than its dictionary's
    /// window): a decompressor reused for streams of several sizes (a 7z extraction's folders) allocates its window once,
    /// for the largest, rather than reallocating when a later stream is larger. 0, the default: each stream's own size.
    public let minimumWindowSize: Int

    /// Creates a decoder for `format`, making that format's state.
    ///
    /// - Parameters:
    ///   - format: The first format to decode; ``reset(for:)`` changes it.
    ///   - maximumDictionarySize: The most dictionary a raw LZMA or xz stream's window may keep (``maximumDictionarySize``).
    ///   - minimumWindowSize: The least window an LZMA stream with a known size starts with (``minimumWindowSize``).
    /// - Throws: As ``reset(for:)``.
    public init(
        for format: DecompressionFormat, maximumDictionarySize: Int = Decompressor.defaultMaximumDictionarySize, minimumWindowSize: Int = 0
    ) throws(BytesError) {
        precondition(maximumDictionarySize >= 0, "a negative dictionary limit")
        codec = .none
        self.maximumDictionarySize = maximumDictionarySize
        self.minimumWindowSize = max(minimumWindowSize, 0)
        try reset(for: format)
    }

    /// Creates a decoder with no state: ``reset(for:)`` makes each format's on its first stream.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The most dictionary a raw LZMA or xz stream's window may keep (``maximumDictionarySize``).
    ///   - minimumWindowSize: The least window an LZMA stream with a known size starts with (``minimumWindowSize``).
    public init(maximumDictionarySize: Int = Decompressor.defaultMaximumDictionarySize, minimumWindowSize: Int = 0) {
        precondition(maximumDictionarySize >= 0, "a negative dictionary limit")
        codec = .none
        self.maximumDictionarySize = maximumDictionarySize
        self.minimumWindowSize = max(minimumWindowSize, 0)
    }

    /// Prepares to decode a new stream of `format`, discarding output not yet delivered. Makes the format's state on
    /// its first use; allocates nothing after that (a raw LZMA or xz window grows when a later stream needs more).
    ///
    /// - Parameter format: The stream's format.
    /// - Throws: ``BytesError/invalidValue`` for a negative size, hint, or window limit.
    public mutating func reset(for format: DecompressionFormat) throws(BytesError) {
        self.format = format
        switch format {
        case let .deflate(container):
            codec = .deflate
            // A DEFLATE decoder takes every container (Deflate64's are raw only), so the reset doesn't throw.
            if deflate == nil { deflate = DeflateDecoder(format: container) } else { try deflate!.reset(format: container) }
        case .deflate64:
            codec = .deflate64
            if deflate64 == nil { deflate64 = DeflateDecoder(variant: .deflate64) } else { deflate64!.reset() }
        case .brotli:
            codec = .brotli
            if brotli == nil { brotli = BrotliDecoder() } else { brotli!.reset() }
        case let .zstd(maximumWindowSize, sizeHint):
            guard maximumWindowSize >= 0, (sizeHint ?? 0) >= 0 else { throw .invalidValue }
            codec = .zstd
            // The decoder is kept while the limit is the same (a container's streams all have its limit); the hint is
            // per stream, so it doesn't make a new one.
            let kept = switch zstd {
            case let .some(decoder): decoder.maximumWindowSize == maximumWindowSize
            case .none: false
            }
            if !kept { zstd = ZstdDecoder(maximumWindowSize: maximumWindowSize) }
            zstd!.reset(sizeHint: sizeHint)
        case .bzip2:
            codec = .bzip2
            if bzip2 == nil { bzip2 = BZip2Decoder() } else { bzip2!.reset() }
        // Raw LZMA and xz: the streaming decoder (its model and window) is made or reset on the first streaming call,
        // so a stream decoded whole (``decompressAll(_:into:decodedSize:)``, with `LZMA2Decoder`) makes only one
        // probability model.
        case let .lzma(_, uncompressedSize, _):
            if let uncompressedSize, uncompressedSize < 0 { throw .invalidValue }
            codec = .lzma
            streamPending = true
        case let .xz(sizeHint):
            if let sizeHint, sizeHint < 0 { throw .invalidValue }
            codec = .xz
            streamPending = true
        case let .lzma2(dictionarySize, sizeHint):
            guard (0...Int(UInt32.max)).contains(dictionarySize), (sizeHint ?? 0) >= 0 else { throw .invalidValue }
            codec = .xz // The xz decoder decodes raw chunks too.
            streamPending = true
        // LZFSE and framed LZ4: the whole-buffer decoder or the streaming one is made on the first call of its kind.
        case .lzfse:
            codec = .lzfse
            streamPending = true
        case .lzvn:
            codec = .lzvn
        case let .lz4(framed):
            codec = framed ? .lz4Framed : .lz4Raw
            streamPending = framed
        case .lzbitmap:
            codec = .lzbitmap
            if lzbitmap == nil { lzbitmap = LZBitmapDecoder() }
        case .lzraven:
            codec = .lzraven
            if lzraven == nil { lzraven = LZRAVENDecoder() }
        case .lz4Frame:
            codec = .lz4Frame
            if lz4Frame == nil { lz4Frame = LZ4FrameDecoder() } else { lz4Frame!.reset() }
        case .lzw:
            codec = .lzw
            if lzw == nil { lzw = LZWDecoder() } else { lzw!.reset() }
        case .lzip:
            codec = .lzip
            streamPending = true
        case let .stuffIt(coding, decodedSize):
            guard (decodedSize ?? 0) >= 0 else { throw .invalidValue }
            codec = .stuffIt
            if stuffIt == nil { stuffIt = StuffItDecoders(maximumMemory: maximumDictionarySize) }
            stuffIt!.reset(coding, decodedSize: decodedSize)
        case let .lha(coding, decodedSize):
            guard (decodedSize ?? 0) >= 0 else { throw .invalidValue }
            codec = .lha
            if lha == nil { lha = LHADecoders(maximumMemory: maximumDictionarySize) }
            try lha!.reset(coding, decodedSize: decodedSize)
        case let .pkzip(coding, decodedSize):
            guard let decodedSize, decodedSize >= 0 else { throw .invalidValue }
            codec = .pkzip
            if pkzip == nil { pkzip = PKZIPDecoder(maximumWindowSize: maximumDictionarySize) }
            try pkzip!.reset(coding, decodedSize: decodedSize)
        case let .ppmd7z(parameters, decodedSize):
            codec = .ppmd7z
            if ppmd7z == nil { ppmd7z = PPMd7zDecoder(maximumMemorySize: maximumDictionarySize) }
            try ppmd7z!.reset(parameters, decodedSize: decodedSize)
        case let .ppmdZip(parameters, decodedSize):
            codec = .ppmdZip
            if ppmdZip == nil { ppmdZip = PPMdZipDecoder(maximumMemorySize: maximumDictionarySize) }
            try ppmdZip!.reset(parameters, decodedSize: decodedSize)
        }
    }

    /// Frees every format's state, as ``init(maximumDictionarySize:minimumWindowSize:)`` holds none, keeping ``format``: the next ``reset(for:)``, or
    /// ``reset()`` for the same format (a pipeline's next message), makes the format's state again.
    ///
    /// Each format's decoder keeps its memory between streams so that reusing it allocates nothing. Most of that is
    /// small, but a streaming window grows to the largest stream's (Zstandard's up to its window limit, 128 MiB by
    /// default; raw LZMA's and xz's to a dictionary plus room) and stays at that size. Call this when the decompressor
    /// will sit idle (an HTTP connection between messages, an app between archives) or after a stream with a large
    /// window. Windows of 9 MiB or more (zstd's past HTTP's 8 MiB limit, xz's from `xz -5` on) go back to the system at
    /// once; smaller allocations go back to malloc, which keeps them for the process's next allocations. Dropping the
    /// decompressor frees the same memory.
    ///
    /// Making a format's state again costs about 2–44 K instructions (RESULTS.md, "Small inputs and making coders"),
    /// plus faulting in a large window's pages as the next stream touches them.
    ///
    /// It discards a stream in progress; until the next reset, decoding calls throw ``BytesError/invalidValue``.
    /// Unlike ``reset(for:)``, it keeps ``format``, so ``reset()`` starts the same format's stream again.
    public mutating func releaseMemory() {
        codec = .none
        streamPending = false
        deflate = nil
        deflate64 = nil
        brotli = nil
        zstd = nil
        bzip2 = nil
        lzma = nil
        xz = nil
        lzma2 = nil
        lzfse = nil
        lzbitmap = nil
        lzraven = nil
        lzfseStream = nil
        lz4Stream = nil
        lz4Frame = nil
        lzw = nil
        lzip = nil
        stuffIt = nil
        lha = nil
        pkzip = nil
        ppmd7z = nil
        ppmdZip = nil
    }

    /// Makes or resets the streaming decoder of a raw LZMA, xz, LZFSE, or framed LZ4 stream for the current format, on
    /// the first streaming call after ``reset(for:)``.
    private mutating func startStream() throws(BytesError) {
        streamPending = false
        switch format {
        case let .lzma(properties, uncompressedSize, endsWithMarker)?:
            if lzma == nil { lzma = LZMADecoder(maximumDictionarySize: maximumDictionarySize, minimumWindowSize: minimumWindowSize) }
            takeWindow(for: .lzma)
            try lzma!.reset(properties: properties, uncompressedSize: uncompressedSize, endsWithMarker: endsWithMarker)
        case let .xz(sizeHint)?:
            if xz == nil { xz = XZDecoder(maximumDictionarySize: maximumDictionarySize, minimumWindowSize: minimumWindowSize) }
            takeWindow(for: .xz)
            xz!.reset(sizeHint: sizeHint)
        case let .lzma2(dictionarySize, sizeHint)?:
            if xz == nil { xz = XZDecoder(maximumDictionarySize: maximumDictionarySize, minimumWindowSize: minimumWindowSize) }
            takeWindow(for: .xz)
            xz!.reset(rawDictionarySize: dictionarySize, sizeHint: sizeHint)
        case .lzip?:
            if lzip == nil { lzip = LzipDecoder(maximumDictionarySize: maximumDictionarySize, minimumWindowSize: minimumWindowSize) }
            takeWindow(for: .lzip)
            lzip!.reset()
        case .lzfse?:
            if lzfseStream == nil { lzfseStream = AppleFrameStream(family: .lzfse) } else { lzfseStream!.reset() }
        case .lz4(framed: true)?:
            if lz4Stream == nil { lz4Stream = AppleFrameStream(family: .lz4) } else { lz4Stream!.reset() }
        default:
            break
        }
    }

    /// The decoders that share one LZMA window.
    private enum WindowOwner {
        case lzma, xz, lzip
    }

    /// Gives the raw LZMA, xz, or lzip decoder (whichever is about to decode) the one window: the largest of theirs, the
    /// others freed. All have delivered everything (each is reset before it decodes). The others' memory passes through
    /// a local window (two of `self`'s can't be borrowed at once).
    private mutating func takeWindow(for owner: WindowOwner) {
        if owner != .lzma { takeWindow(from: .lzma, into: owner) }
        if owner != .xz { takeWindow(from: .xz, into: owner) }
        if owner != .lzip { takeWindow(from: .lzip, into: owner) }
    }

    /// `other`'s window into `owner`'s if it's larger; the smaller freed.
    private mutating func takeWindow(from other: WindowOwner, into owner: WindowOwner) {
        var taken = LZMAWindow()
        guard withWindow(of: other, { $0.exchangeMemory(with: &taken) }), taken.capacity > 0 else { return }
        _ = withWindow(of: owner) { window in
            if taken.capacity > window.capacity { window.exchangeMemory(with: &taken) }
        }
        taken.free()
    }

    /// Calls `body` with `owner`'s window: `false` if that decoder isn't made.
    private mutating func withWindow(of owner: WindowOwner, _ body: (inout LZMAWindow) -> Void) -> Bool {
        switch owner {
        case .lzma:
            guard lzma != nil else { return false }
            body(&lzma!.window)
        case .xz:
            guard xz != nil else { return false }
            body(&xz!.window)
        case .lzip:
            guard lzip != nil else { return false }
            body(&lzip!.lzma.window)
        }
        return true
    }

    /// Whether the stream has ended and all its output has been delivered (for LZ4 frames and `.Z` files, which may go
    /// on: whether the input so far ends where a stream may). Always `false` for formats that decode only whole buffers.
    public var isFinished: Bool {
        // Borrowed with `switch` (`x!.property` would consume the optional).
        switch codec {
        case .deflate: switch deflate { case let .some(d): d.isFinished; case .none: false }
        case .deflate64: switch deflate64 { case let .some(d): d.isFinished; case .none: false }
        case .brotli: switch brotli { case let .some(d): d.isFinished; case .none: false }
        case .zstd: switch zstd { case let .some(d): d.isFinished; case .none: false }
        case .bzip2: switch bzip2 { case let .some(d): d.isFinished; case .none: false }
        case .lzma: !streamPending && { switch lzma { case let .some(d): d.isFinished; case .none: false } }()
        case .xz: !streamPending && { switch xz { case let .some(d): d.isFinished; case .none: false } }()
        case .lzfse: !streamPending && { switch lzfseStream { case let .some(d): d.isFinished; case .none: false } }()
        case .lz4Framed: !streamPending && { switch lz4Stream { case let .some(d): d.isFinished; case .none: false } }()
        case .lz4Frame: switch lz4Frame { case let .some(d): d.isFinished; case .none: false }
        case .lzw: switch lzw { case let .some(d): d.isFinished; case .none: false }
        case .lzip: !streamPending && { switch lzip { case let .some(d): d.isFinished; case .none: false } }()
        case .stuffIt: switch stuffIt { case let .some(d): d.isFinished; case .none: false }
        case .lha: switch lha { case let .some(d): d.isFinished; case .none: false }
        case .pkzip: switch pkzip { case let .some(d): d.isFinished; case .none: false }
        case .ppmd7z: switch ppmd7z { case let .some(d): d.isFinished; case .none: false }
        case .ppmdZip: switch ppmdZip { case let .some(d): d.isFinished; case .none: false }
        case .none, .lzvn, .lz4Raw, .lzbitmap, .lzraven: false
        }
    }

    // MARK: Streaming

    /// Decodes as much of `input` as it can, appending to `output`, continuing the current stream: the format's
    /// decoder's `decompress(_:into:)`, which says how input may be split (anywhere; the most unconsumed input it needs
    /// to make progress is the format's ``DecompressionFormat/maximumUnitByteCount``, xz's 65,542 bytes the largest).
    ///
    /// - Parameters:
    ///   - input: The next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append decompressed bytes.
    /// - Returns: What was consumed and produced, and why it returned.
    /// - Throws: The format's decoder's errors; ``BytesError/unsupported`` for a format that decodes only whole
    ///   buffers (``DecompressionFormat/isStreamable``); ``BytesError/invalidValue`` before the first
    ///   ``reset(for:)`` (or after ``releaseMemory()``).
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if streamPending { try startStream() }
        return switch codec {
        case .deflate: try deflate!.decompress(input, into: &output)
        case .deflate64: try deflate64!.decompress(input, into: &output)
        case .brotli: try brotli!.decompress(input, into: &output)
        case .zstd: try zstd!.decompress(input, into: &output)
        case .bzip2: try bzip2!.decompress(input, into: &output)
        case .lzma: try lzma!.decompress(input, into: &output)
        case .xz: try xz!.decompress(input, into: &output)
        case .lzfse: try lzfseStream!.decompress(input, into: &output)
        case .lz4Framed: try lz4Stream!.decompress(input, into: &output)
        case .lz4Frame: try lz4Frame!.decompress(input, into: &output)
        case .lzw: try lzw!.decompress(input, into: &output)
        case .lzip: try lzip!.decompress(input, into: &output)
        case .stuffIt: try stuffIt!.decompress(input, into: &output)
        case .lha: try lha!.decompress(input, into: &output)
        case .pkzip: try pkzip!.decompress(input, into: &output)
        case .ppmd7z: try ppmd7z!.decompress(input, into: &output)
        case .ppmdZip: try ppmdZip!.decompress(input, into: &output)
        case .lzvn, .lz4Raw, .lzbitmap, .lzraven: throw .unsupported
        case .none: throw .invalidValue
        }
    }

    /// Decodes as much of `input` as it can into `buffer` after its first `historyCount` bytes, continuing the
    /// current stream, for the formats with a `DecompressionFormat.historySize`: DEFLATE's
    /// ``DeflateDecoder/decompress(_:into:historyCount:)``, which says how to move the history between calls, and the
    /// block formats (LZ4 frames, Apple's LZFSE and LZ4 frames).
    ///
    /// The buffer's first `historyCount` bytes are the stream's latest output: at least the format's history size of
    /// it (all of it, if less), then whatever this stream decoded into the buffer before. The block formats decode a
    /// block straight into the buffer when it fits the room left, and may return ``TransformStatus/needsOutput`` with
    /// room left when it doesn't but would fit an emptier buffer (once: the next call places it, decoded apart if it
    /// still doesn't fit, so a caller keeping more history than the least always makes progress); a block that wouldn't
    /// fit any is decoded apart and delivered in pieces.
    ///
    /// - Parameters:
    ///   - input: The compressed bytes, starting with any not consumed last time.
    ///   - buffer: The history, then room to decode into.
    ///   - historyCount: How many bytes at the start of `buffer` are history.
    /// - Returns: What was consumed and produced (after the history), and why it returned.
    /// - Throws: The decoder's errors; ``BytesError/unsupported`` for a format without a history size;
    ///   ``BytesError/invalidValue`` before the first ``reset(for:)``.
    public mutating func decompress(
        _ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int
    ) throws(BytesError) -> TransformProgress {
        if streamPending { try startStream() }
        return switch codec {
        case .deflate: try deflate!.decompress(input, into: &buffer, historyCount: historyCount)
        case .deflate64: try deflate64!.decompress(input, into: &buffer, historyCount: historyCount)
        case .lz4Frame: try lz4Frame!.decompress(input, into: &buffer, historyCount: historyCount)
        case .lzfse: try lzfseStream!.decompress(input, into: &buffer, historyCount: historyCount)
        case .lz4Framed: try lz4Stream!.decompress(input, into: &buffer, historyCount: historyCount)
        case .lha: try lha!.decompress(input, into: &buffer, historyCount: historyCount)
        case .none: throw .invalidValue
        default: throw .unsupported
        }
    }

    // MARK: Whole buffers

    /// Decodes a whole stream, from its start, straight into `output`'s free capacity: no window and no copies,
    /// the fastest way when the output has room for all of it. Every call starts a new stream of the current format,
    /// whatever was decoded before, keeping the decoders' memory; it discards any stream ``decompress(_:into:)`` was
    /// decoding (the next one starts with ``reset(for:)``).
    ///
    /// Raw LZMA and xz decode with `LZMA2Decoder` here, straight into `output`: no window is made.
    ///
    /// - Parameters:
    ///   - input: The stream. Bytes after its end are left alone (all of a raw LZ4 block, LZRAVEN buffer, or LZVN
    ///     stream is taken as the stream).
    ///   - output: Where to append the decoded bytes; it needs room for all of them. Bytes of its free capacity past
    ///     them may be overwritten.
    ///   - decodedSize: The size the container says the stream decodes to, if it does: a stream decoding to any
    ///     other size throws ``BytesError/mismatch``. Raw LZ4 blocks need it (they don't record their end).
    /// - Returns: The number of input bytes the stream took.
    /// - Throws: The format's decoder's errors; ``BytesError/mismatch`` for a size other than `decodedSize`;
    ///   ``BytesError/insufficientCapacity`` if `output` has room for fewer than `decodedSize` bytes;
    ///   ``BytesError/invalidValue`` for a negative `decodedSize`, a raw LZ4 block without one, or a call before the
    ///   first ``reset(for:)``.
    public mutating func decompressAll(
        _ input: RawSpan, into output: inout OutputRawSpan, decodedSize: Int? = nil
    ) throws(BytesError) -> Int {
        if let decodedSize {
            guard decodedSize >= 0 else { throw .invalidValue }
            guard decodedSize <= output.freeCapacity else { throw .insufficientCapacity }
        }
        dataCheckVerified = nil
        let start = output.byteCount
        let consumed: Int
        switch codec {
        case .none:
            throw .invalidValue
        // The decoders that check `decodedSize` themselves.
        case .bzip2:
            return try bzip2!.decompressAll(input, into: &output, decodedSize: decodedSize)
        case .lzbitmap:
            return try lzbitmap!.decompressAll(input, into: &output, decodedSize: decodedSize)
        case .lzraven:
            return try lzraven!.decompressAll(input, into: &output, decodedSize: decodedSize)
        case .lz4Raw:
            guard let decodedSize else { throw .invalidValue }
            try LZ4Decoder().decompressRaw(input, into: &output, decodedSize: decodedSize)
            return input.byteCount
        // The others, checked after.
        // Each decoder's one-shot call starts a new stream itself.
        case .deflate:
            consumed = try deflate!.decompressAll(input, into: &output)
        case .deflate64:
            consumed = try deflate64!.decompressAll(input, into: &output)
        case .brotli:
            consumed = try brotli!.decompressAll(input, into: &output)
        case .zstd:
            consumed = try zstd!.decompressAll(input, into: &output)
        case .lzma:
            guard case let .lzma(properties, uncompressedSize, endsWithMarker)? = format else { preconditionFailure("Raw LZMA's format") }
            if lzma2 == nil { lzma2 = LZMA2Decoder() }
            streamPending = true // A streaming call after this starts the stream over.
            consumed = try lzma2!.decompressAll(
                input, properties: properties, into: &output, decodedSize: uncompressedSize, endsWithMarker: endsWithMarker
            )
        case .xz:
            if lzma2 == nil { lzma2 = LZMA2Decoder() }
            streamPending = true
            if case let .lzma2(dictionarySize, _)? = format {
                consumed = try lzma2!.decompressAll(input, dictionarySize: dictionarySize, into: &output)
            } else {
                consumed = try lzma2!.decompressAll(input, into: &output)
                dataCheckVerified = lzma2!.xzDataVerified
            }
        case .lzfse:
            if lzfse == nil { lzfse = LZFSEDecoder() }
            streamPending = true // A streaming call after this starts the stream over.
            consumed = try lzfse!.decompressAll(input, into: &output)
        case .lzvn:
            consumed = try LZVNDecoder().decompressAll(input, into: &output)
        case .lz4Framed:
            streamPending = true
            consumed = try LZ4Decoder().decompressFramed(input, into: &output)
        case .lz4Frame:
            consumed = try lz4Frame!.decompressAll(input, into: &output)
        case .lzw:
            consumed = try lzw!.decompressAll(input, into: &output)
        case .lzip:
            if streamPending { try startStream() }
            lzip!.reset()
            let progress = try lzip!.transform(input, into: &output, flush: .finish)
            guard progress.status == .finished else { throw progress.status == .needsOutput ? .insufficientCapacity : .insufficientData }
            consumed = progress.consumed
        case .stuffIt:
            guard case let .stuffIt(coding, statedSize)? = format else { preconditionFailure("StuffIt's format") }
            stuffIt!.reset(coding, decodedSize: statedSize)
            let progress = try stuffIt!.transform(input, into: &output, flush: .finish)
            guard progress.status == .finished else { throw progress.status == .needsOutput ? .insufficientCapacity : .insufficientData }
            consumed = progress.consumed
        case .lha:
            guard case let .lha(coding, statedSize)? = format else { preconditionFailure("LHA's format") }
            try lha!.reset(coding, decodedSize: statedSize)
            consumed = try lha!.decompressAll(input, into: &output)
        case .pkzip:
            consumed = try pkzip!.decompressAll(input, into: &output)
        case .ppmd7z:
            guard case let .ppmd7z(parameters, statedSize)? = format else { preconditionFailure("7z PPMd's format") }
            try ppmd7z!.reset(parameters, decodedSize: statedSize ?? decodedSize)
            let progress = try ppmd7z!.transform(input, into: &output, flush: .finish)
            guard progress.status == .finished else { throw progress.status == .needsOutput ? .insufficientCapacity : .insufficientData }
            consumed = progress.consumed
        case .ppmdZip:
            guard case let .ppmdZip(parameters, statedSize)? = format else { preconditionFailure("ZIP PPMd's format") }
            try ppmdZip!.reset(parameters, decodedSize: statedSize ?? decodedSize)
            let progress = try ppmdZip!.transform(input, into: &output, flush: .finish)
            guard progress.status == .finished else { throw progress.status == .needsOutput ? .insufficientCapacity : .insufficientData }
            consumed = progress.consumed
        }
        if let decodedSize, output.byteCount &- start != decodedSize { throw .mismatch }
        return consumed
    }

    /// What ``decompressStart(_:count:into:)`` may write past the bytes it was asked for.
    public static var startSlack: Int { LZMA2Decoder.startSlack }

    /// Decodes the first bytes of a stream of the current format, raw LZMA2 or Brotli: `count` and up to ``startSlack`` more, or fewer where `input`, or
    /// LZMA2's first chunk, ends before. The other calls decode ahead of what they're asked for, up to 2 MiB, which is a lot to look at a few bytes.
    ///
    /// Nothing is checked beyond what's decoded. It discards any stream being decoded, as ``decompressAll(_:into:decodedSize:)`` does.
    ///
    /// - Parameters:
    ///   - input: The stream from its start (for LZMA2, or from any chunk that resets the dictionary), and as much of it as there is.
    ///   - count: The bytes wanted.
    ///   - output: Where to append them.
    /// - Throws: ``BytesError/unsupported`` for another format; ``BytesError/insufficientData`` for an LZMA2 stream that ends in the chunk's header;
    ///   ``BytesError/insufficientCapacity`` for an output without room for `count` and ``startSlack`` bytes; ``BytesError/invalidValue`` for corrupt data.
    public mutating func decompressStart(_ input: RawSpan, count: Int, into output: inout OutputRawSpan) throws(BytesError) {
        guard count >= 0, output.freeCapacity >= count, output.freeCapacity &- count >= Self.startSlack else { throw .insufficientCapacity }
        streamPending = true
        switch format {
        case let .lzma2(dictionarySize, _):
            if lzma2 == nil { lzma2 = LZMA2Decoder() }
            try lzma2!.decompressStart(input, dictionarySize: dictionarySize, count: count, into: &output)
        case .brotli:
            try brotli!.decompressStart(input, count: count &+ Self.startSlack, into: &output)
        default:
            throw .unsupported
        }
    }

    /// Decodes a whole stream into a new array, as ``decompressAll(_:into:decodedSize:)`` decodes into a buffer: at most
    /// `maximumSize` bytes, and exactly `decodedSize` when the container records it.
    ///
    /// ```swift
    /// var decompressor = try Decompressor(for: .deflate(.zlib))
    /// let toc = try decompressor.decompressAll(compressed, maximumSize: 64 << 20, decodedSize: tocSize)
    /// ```
    ///
    /// With `decodedSize`, the array is reserved once, for exactly that, and decoded into in place: nothing is zeroed or
    /// copied. Without it, `maximumSize` is only a limit, never the reservation: the array starts at a size the stream
    /// states (a Zstandard frame's content size, gzip's ISIZE, an xz index's total, framed LZ4's block sizes, a raw LZMA
    /// stream's or a format's size hint), believed only as far as the input can expand, or else at four times the
    /// input; at least 64 KiB (bzip2: its block size). If the stream decodes to more, it's decoded again from the start
    /// into four times the room, up to `maximumSize`. A failed try decodes at most what fits, so the retries cost at most
    /// about 4/3 of the decoded size more (and a bzip2 block more), and the array is at most four times the decoded size
    /// (plus 64 KiB).
    ///
    /// - Parameters:
    ///   - input: The stream, as ``decompressAll(_:into:decodedSize:)`` takes it.
    ///   - maximumSize: The most the stream may decode to: a limit the caller sets, so the input can't make it
    ///     allocate more.
    ///   - decodedSize: The size the container says the stream decodes to, if it does.
    /// - Returns: The decoded bytes.
    /// - Throws: As ``decompressAll(_:into:decodedSize:)``; ``BytesError/limitExceeded`` for a `decodedSize` above
    ///   `maximumSize`, or (without one) a stream that decodes to more than `maximumSize` bytes;
    ///   ``BytesError/invalidValue`` for a negative `maximumSize`.
    public mutating func decompressAll(_ input: RawSpan, maximumSize: Int, decodedSize: Int? = nil) throws(BytesError) -> [UInt8] {
        guard maximumSize >= 0 else { throw .invalidValue }
        if let decodedSize {
            guard decodedSize >= 0 else { throw .invalidValue }
            guard decodedSize <= maximumSize else { throw .limitExceeded }
            return try decompressAll(input, capacity: decodedSize, decodedSize: decodedSize)
        }
        guard let format else { throw .invalidValue }
        // A floor, so a stated size of 0 (BGZF's empty last member) still grows, and small streams decode in one try.
        let floor = min(maximumSize, max(64 << 10, Self.blockFloor(format, input)))
        var capacity = max(floor, min(maximumSize, Self.startingCapacity(format, input)))
        while true {
            do throws(BytesError) {
                return try decompressAll(input, capacity: capacity, decodedSize: nil)
            } catch .insufficientCapacity {
                // The room was the caller's maximum: the stream decodes to more than it allows.
                guard capacity < maximumSize else { throw .limitExceeded }
                capacity = capacity > maximumSize / 4 ? maximumSize : max(capacity &* 4, capacity &+ 1)
            }
        }
    }

    /// A size `input`, a stream of `format`, states it decodes to (capped by how far the format can expand the input), or
    /// four times the input: where ``decompressAll(_:maximumSize:decodedSize:)`` starts without a decoded size.
    static func startingCapacity(_ format: DecompressionFormat, _ input: RawSpan) -> Int {
        let count = input.byteCount
        // Saturating: a stated size is a starting point, never more than the input can become (DEFLATE expands at most
        // 1032:1, LZ4 about 255:1, a length byte of 255 a byte; the others' runs reach further, Zstandard's RLE blocks
        // 32,768:1).
        let expansion = switch format {
        case .deflate: 1032
        case .lz4Frame, .lz4: 256
        default: 1 << 15
        }
        let ceiling = count > Int.max / expansion ? Int.max : count &* expansion
        if let stated = statedSize(format, input) { return min(stated, ceiling) }
        return count > Int.max / 4 ? Int.max : count &* 4
    }

    /// The size `input` (a stream of `format`) or the format itself states the stream decodes to, if either does. Read
    /// without decoding: a frame or trailer field, an index, block headers. Untrusted: only a starting capacity.
    static func statedSize(_ format: DecompressionFormat, _ input: RawSpan) -> Int? {
        let count = input.byteCount
        switch format {
        case let .zstd(_, sizeHint):
            if let sizeHint { return sizeHint }
            guard let header = try? ZstdFrameHeader.parse(input), !header.isSkippable, let size = header.contentSize else { return nil }
            return size > UInt64(Int.max) ? Int.max : Int(size)
        case .deflate(.gzip):
            // ISIZE: the last member's size modulo 2^32 (all of a single member's, below 4 GiB).
            guard count >= 18 else { return nil }
            return Int(UInt32(littleEndian: input.load(fromByteOffset: count &- 4, as: UInt32.self)))
        case let .xz(sizeHint):
            if let sizeHint { return sizeHint }
            return XZ.lastStreamSize(input)
        case let .lzma(_, uncompressedSize, _):
            return uncompressedSize
        case let .ppmd7z(_, decodedSize), let .ppmdZip(_, decodedSize), let .lha(_, decodedSize), let .pkzip(_, decodedSize):
            return decodedSize
        case .lz4(framed: true):
            return LZ4Decoder.framedSize(input)
        case .lz4Frame:
            return LZ4FrameDecoder.statedSize(input)
        default:
            return nil
        }
    }

    /// The smallest room worth trying for a format that decodes in large blocks: bzip2's block size (the header's level
    /// × 100,000), since a block that doesn't fit is found only after it's decoded. 0 for the others.
    static func blockFloor(_ format: DecompressionFormat, _ input: RawSpan) -> Int {
        guard case .bzip2 = format, input.byteCount >= 4 else { return 0 }
        let level = Int(input.byte(at: 3)) &- 0x30
        return (1...9).contains(level) ? level &* 100_000 : 0
    }

    /// Decodes a whole stream into a new array of `capacity` bytes' room.
    private mutating func decompressAll(_ input: RawSpan, capacity: Int, decodedSize: Int?) throws(BytesError) -> [UInt8] {
        // An empty array appended to: the standard library's specialized `append(addingCapacity:)`, through Bytes'
        // `append(writingUpTo:)` (`init(capacity:initializingWith:)` goes through an unspecialized allocation, ~500
        // instructions more).
        var bytes: [UInt8] = []
        try bytes.append(writingUpTo: capacity) { (output: inout OutputRawSpan) throws(BytesError) in
            _ = try decompressAll(input, into: &output, decodedSize: decodedSize)
        }
        return bytes
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension Decompressor: @unchecked Sendable {}

extension Decompressor: ResettableByteTransform {
    public typealias Failure = BytesError

    /// The most unconsumed input a call may need before it can make progress, whatever the format: the largest of
    /// the formats' units (``DecompressionFormat/maximumUnitByteCount``), xz's 65,542 bytes. A client that knows its
    /// formats sizes its buffers by theirs.
    public static var maximumUnitByteCount: Int {
        // Pairwise: `max` of three or more arguments is variadic, an array per call.
        let lz = max(LZMADecoder.maximumUnitByteCount, XZDecoder.maximumUnitByteCount)
        let entropy = max(BZip2Decoder.maximumUnitByteCount, ZstdDecoder.maximumUnitByteCount)
        let huffman = max(DeflateDecoder.maximumUnitByteCount, BrotliDecoder.maximumUnitByteCount)
        return max(lz, max(entropy, huffman))
    }

    /// Starts the current format's stream again (``reset(for:)`` with the same format); before the first, does
    /// nothing.
    public mutating func reset() {
        guard let format else { return }
        // The format was accepted once, so it's accepted again.
        try? reset(for: format)
    }

    /// Decodes as the format's decoder's `transform(_:into:flush:)` does: at `.finish`, input that ends inside the
    /// stream throws ``BytesError/insufficientData``; for formats where another stream may follow (gzip members,
    /// Zstandard frames, xz and bzip2 streams), a stream's end reads as ``TransformStatus/needsInput`` until then.
    ///
    /// - Throws: As ``decompress(_:into:)``.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        if streamPending { try startStream() }
        return switch codec {
        case .deflate: try deflate!.transform(input, into: &output, flush: flush)
        case .deflate64: try deflate64!.transform(input, into: &output, flush: flush)
        case .brotli: try brotli!.transform(input, into: &output, flush: flush)
        case .zstd: try zstd!.transform(input, into: &output, flush: flush)
        case .bzip2: try bzip2!.transform(input, into: &output, flush: flush)
        case .lzma: try lzma!.transform(input, into: &output, flush: flush)
        case .xz: try xz!.transform(input, into: &output, flush: flush)
        case .lzfse: try Self.transformAppleFrames(&lzfseStream!, input, into: &output, flush: flush)
        case .lz4Framed: try Self.transformAppleFrames(&lz4Stream!, input, into: &output, flush: flush)
        case .lz4Frame: try lz4Frame!.transform(input, into: &output, flush: flush)
        case .lzw: try lzw!.transform(input, into: &output, flush: flush)
        case .lzip: try lzip!.transform(input, into: &output, flush: flush)
        case .stuffIt: try stuffIt!.transform(input, into: &output, flush: flush)
        case .lha: try lha!.transform(input, into: &output, flush: flush)
        case .pkzip: try pkzip!.transform(input, into: &output, flush: flush)
        case .ppmd7z: try ppmd7z!.transform(input, into: &output, flush: flush)
        case .ppmdZip: try ppmdZip!.transform(input, into: &output, flush: flush)
        case .lzvn, .lz4Raw, .lzbitmap, .lzraven: throw .unsupported
        case .none: throw .invalidValue
        }
    }

    /// Apple's frames end at their end block, so `.finished` stands before `.finish`; at `.finish`, input that ends
    /// before the end block throws ``BytesError/insufficientData``.
    private static func transformAppleFrames(
        _ stream: inout AppleFrameStream, _ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush
    ) throws(BytesError) -> TransformProgress {
        let progress = try stream.decompress(input, into: &output)
        if flush == .finish, progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}
