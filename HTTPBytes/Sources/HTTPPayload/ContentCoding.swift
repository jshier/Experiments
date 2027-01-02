public import Bytes
public import BytesCompression
public import HTTP1
internal import HTTPBytes

/// A content coding (RFC 9110 §8.4.1): how a representation's bytes are compressed.
@frozen
public enum HTTPContentCoding: Sendable, Hashable {
    /// No coding.
    case identity
    /// `gzip` (and `x-gzip`): DEFLATE in gzip's container.
    case gzip
    /// `deflate`: DEFLATE in zlib's container (RFC 9110 §8.4.1.2). Raw DEFLATE, which some servers send under this
    /// name, is accepted when decoding.
    case deflate
    /// `br`: Brotli (RFC 7932).
    case brotli
    /// `zstd`: Zstandard (RFC 8878), with RFC 9659's window limit of 8 MB.
    case zstd

    /// The coding named `token` (any case), or `nil` for codings this module doesn't decode (`compress`, `dcb`, …).
    @inlinable
    public init?(token: RawSpan) {
        if token.equalsIgnoringASCIICase("gzip") || token.equalsIgnoringASCIICase("x-gzip") { self = .gzip }
        else if token.equalsIgnoringASCIICase("br") { self = .brotli }
        else if token.equalsIgnoringASCIICase("zstd") { self = .zstd }
        else if token.equalsIgnoringASCIICase("deflate") { self = .deflate }
        else if token.equalsIgnoringASCIICase("identity") { self = .identity }
        else { return nil }
    }

    /// The coding's name, as `Content-Encoding` spells it.
    public var token: StaticString {
        switch self {
        case .identity: "identity"
        case .gzip: "gzip"
        case .deflate: "deflate"
        case .brotli: "br"
        case .zstd: "zstd"
        }
    }

    /// The format the coding's streams decode as, where the coding alone decides it: the one mapping from content
    /// codings to BytesCompression's `DecompressionFormat`. gzip is DEFLATE in gzip's container, br Brotli, zstd
    /// Zstandard with RFC 9659's 8 MB window. `nil` for identity (nothing to decode), and for deflate, which is zlib or
    /// raw DEFLATE by its first two bytes (`DeflateFormat(zlibOrRaw:)`, once they've arrived). Whether a stream's end
    /// can be followed by another (gzip members, zstd frames) is the format's (`allowsConcatenation`).
    @inlinable var decompressionFormat: DecompressionFormat? {
        switch self {
        case .gzip: .deflate(.gzip)
        case .brotli: .brotli
        // RFC 9659 §3: a zstd content coding's window is at most 8 MB; larger ones are refused.
        case .zstd: .zstdForHTTP
        case .deflate, .identity: nil
        }
    }
}

/// Why a body couldn't be decoded or encoded.
@frozen
public enum HTTPPayloadError: Error, Sendable, Hashable {
    /// `Content-Encoding` names a coding this module doesn't decode (a server answers 415), or the coded bytes use a
    /// part of the coding its decoder doesn't do (a zstd frame needing a dictionary).
    case unsupportedCoding
    /// More than five codings applied in turn.
    case tooManyCodings
    /// The coded bytes are malformed, or end before the stream does.
    case malformed
    /// The decoded body would pass the decoder's limit: a decompression bomb, or a body larger than allowed. Or a server-sent event is larger than that
    /// (``ServerSentEventParser``).
    case tooLarge
    /// The output had no room.
    case outOfRoom
    /// The body's chunked transfer coding is malformed (``HTTPBodyDecoder``).
    case chunked(HTTP1Error)
    /// The connection closed before the body's framing ended (``HTTPBodyDecoder``).
    case incompleteBody
}

/// One decoding stage: a coding's decoder.
@usableFromInline
struct ContentDecodingStage: ~Copyable {
    @usableFromInline var coding: HTTPContentCoding
    @usableFromInline var decompressor = Decompressor()
    /// For `deflate`: whether the stream's container has been decided (zlib, or raw DEFLATE).
    @usableFromInline var decided = false
    /// At the end of a stream: for gzip and zstd, the end of a member or frame (more may follow: RFC 1952 §2.2, RFC
    /// 8878 §3); for the others, the end of the stream.
    @usableFromInline var finished = false

    /// Whether the coding's streams may be concatenated (gzip members, zstd frames): data after an end is the next one.
    /// The format's to say (deflate's zlib and raw streams don't, so its undecided `nil` reads right).
    @inlinable var continuesAfterEnd: Bool { coding.decompressionFormat?.allowsConcatenation ?? false }

    /// At an end after which no more data may come: the body's data must end here.
    @inlinable var isClosed: Bool { finished && !continuesAfterEnd }

    /// Whether the body may end here: one without a coding may anywhere.
    var mayEnd: Bool { finished || coding == .identity }

    @inlinable
    init(_ coding: HTTPContentCoding) throws(HTTPPayloadError) {
        self.coding = coding
        try reset(coding)
    }

    /// Prepares for a new stream coded with `coding`, keeping the codecs' state made for earlier streams (one decoder
    /// per format: gzip's and deflate's streams share `Decompressor`'s DEFLATE decoder).
    @inlinable
    mutating func reset(_ coding: HTTPContentCoding) throws(HTTPPayloadError) {
        self.coding = coding
        decided = false
        finished = false
        guard let format = coding.decompressionFormat else { return }
        do throws(BytesError) {
            try decompressor.reset(for: format)
        } catch {
            throw .unsupportedCoding
        }
    }

    @inlinable
    mutating func decode(_ input: RawSpan, into output: inout OutputRawSpan) throws(HTTPPayloadError) -> TransformProgress {
        if finished {
            // More data after a member or frame begins the next one; after any other stream's end, nothing does.
            if input.byteCount == 0 || !continuesAfterEnd { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
            finished = false
        }
        do throws(BytesError) {
            let progress: TransformProgress
            switch coding {
            case .identity:
                let take = Swift.min(input.byteCount, output.freeCapacity)
                output.append(copying: input.extracting(0..<take))
                return TransformProgress(consumed: take, produced: take, status: take < input.byteCount ? .needsOutput : .needsInput)
            case .deflate where !decided:
                // zlib or raw DEFLATE (which browsers accept under this name), by the first two bytes.
                guard let container = DeflateFormat(zlibOrRaw: input) else { return TransformProgress(consumed: 0, produced: 0, status: .needsInput) }
                try decompressor.reset(for: .deflate(container))
                decided = true
                progress = try decompressor.decompress(input, into: &output)
            default:
                progress = try decompressor.decompress(input, into: &output)
            }
            if progress.status == .finished { finished = true }
            return progress
        } catch {
            switch error {
            // A decoder's own limit (zstd's window above RFC 9659's 8 MB): not `outOfRoom`, which would send a caller
            // that drains the output round forever.
            case .limitExceeded: throw .tooLarge
            case .insufficientCapacity: throw .outOfRoom
            // Valid data in the coding, using what no decoder here does (a zstd dictionary, a zlib preset dictionary).
            case .unsupported: throw .unsupportedCoding
            default: throw .malformed
            }
        }
    }
}

/// A body's content codings undone, as the bytes arrive (RFC 9110 §8.4): `Content-Encoding` lists the codings in the
/// order they were applied, so they're decoded in reverse. One coding decodes straight from the input into the output;
/// of several (rare: `Content-Encoding: gzip, br`), up to five, each decodes into a 64 KiB buffer that the next reads from.
///
/// ```swift
/// var decoder = try HTTPContentDecoder(contentEncoding: fields.firstValue(of: .contentEncoding)!)
/// let progress = try decoder.decode(chunkData, into: &output)   // from HTTP1ChunkedDecoder's .data slices, say
/// … then, when the body has ended: try decoder.finish()
/// ```
///
/// Decoders are those of BytesCompression (no zlib or Compression framework): DEFLATE, Brotli, Zstandard. A limit on the
/// decoded size guards against decompression bombs (a few KB that decode to gigabytes, perhaps only between two codings).
///
/// Input may arrive in any pieces, each passed once: a body's pieces aren't contiguous (chunked data between size
/// lines), so bytes a codec can't use yet (a symbol cut by a piece's end) are kept in a carry buffer, made the first
/// time it's needed, and continued from with the next piece. `consumed` is less than a piece only when the output is
/// full; pass the rest of that piece again after draining the output.
public struct HTTPContentDecoder: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// The most decoded bytes allowed: ``HTTPPayloadError/tooLarge`` past it.
    public let maximumDecodedByteCount: Int
    /// Decoded bytes so far.
    public private(set) var decodedByteCount = 0
    /// The coding applied first, so undone last.
    @usableFromInline var stage: ContentDecodingStage
    /// The one applied after it, if there is one.
    @usableFromInline var outer: OuterCoding?
    /// Input a codec left unconsumed at the end of a piece, kept for the next piece (made the first time it's needed).
    @usableFromInline var carry: ByteBuffer?
    /// The carry buffer's size: twice the most unconsumed input any codec here needs before it can make progress
    /// (`DecompressionFormat.maximumUnitByteCount`), so a unit it holds back and the bytes that complete it fit. That's
    /// Brotli's 451 bytes (a command tree's prefix code: a meta-block's header is read a code at a time); DEFLATE's is 289
    /// (a dynamic block's header), and Zstandard keeps partial units itself. 902 bytes.
    @inlinable static var carryCapacity: Int {
        // The formats HTTP's codings decode as (gzip and deflate are DEFLATE's containers).
        let deflate = DecompressionFormat.deflate(.raw).maximumUnitByteCount ?? 0
        let brotli = DecompressionFormat.brotli.maximumUnitByteCount ?? 0
        let zstd = DecompressionFormat.zstd().maximumUnitByteCount ?? 0
        return 2 &* Swift.max(brotli, Swift.max(deflate, zstd))
    }

    /// The most codings that are undone in turn: curl's limit.
    static var maximumCodingCount: Int { 5 }

    /// A decoder for `contentEncoding`, a `Content-Encoding` field value (a comma-separated list of codings).
    ///
    /// - Throws: ``HTTPPayloadError/unsupportedCoding`` for a coding this module doesn't decode,
    ///   ``HTTPPayloadError/tooManyCodings`` for more than five (not counting `identity`).
    public init(contentEncoding: RawSpan, maximumDecodedByteCount: Int = 1 << 30) throws(HTTPPayloadError) {
        try self.init(Self.codings(contentEncoding), maximumDecodedByteCount)
    }

    /// The codings a `Content-Encoding` value lists, in the order applied (`identity` left out), and how many: of the rest nothing is said.
    private static func codings(_ contentEncoding: RawSpan) throws(HTTPPayloadError) -> Codings {
        var codings = Codings(names: .init(repeating: .identity), count: 0)
        var unsupported = false, tooMany = false
        HTTPList.forEachElement(of: contentEncoding) { token in
            guard let coding = HTTPContentCoding(token: token) else { unsupported = true; return }
            guard coding != .identity else { return }
            guard codings.count < maximumCodingCount else { tooMany = true; return }
            codings.names[codings.count] = coding
            codings.count &+= 1
        }
        if unsupported { throw .unsupportedCoding }
        if tooMany { throw .tooManyCodings }
        return codings
    }

    /// (``maximumCodingCount`` of them at most.)
    typealias Codings = (names: InlineArray<5, HTTPContentCoding>, count: Int)

    private static func codings(_ coding: HTTPContentCoding, _ then: HTTPContentCoding?) -> Codings {
        var codings = Codings(names: .init(repeating: .identity), count: 1)
        codings.names[0] = coding
        if let then { (codings.names[1], codings.count) = (then, 2) }
        return codings
    }

    /// Those in use.
    var codings: Codings {
        var codings = Self.codings(stage.coding, nil), next = outer
        while let coding = next {
            codings.names[codings.count] = coding.coding
            codings.count &+= 1
            next = coding.outer
        }
        return codings
    }

    /// Prepares to decode another body (the next message on a connection), coded as `contentEncoding` says, keeping the
    /// codecs and buffers made for earlier bodies: after the first body of each coding, decoding allocates nothing.
    ///
    /// - Throws: As ``init(contentEncoding:maximumDecodedByteCount:)``; the decoder is then unusable until a reset
    ///   succeeds.
    public mutating func reset(contentEncoding: RawSpan) throws(HTTPPayloadError) {
        try reset(Self.codings(contentEncoding))
    }

    /// Prepares to decode another body coded with `coding`, then (if not `nil`) with `then`, keeping the codecs and
    /// buffers made for earlier bodies.
    public mutating func reset(applied coding: HTTPContentCoding, then: HTTPContentCoding? = nil) throws(HTTPPayloadError) {
        try reset(Self.codings(coding, then))
    }

    mutating func reset(_ codings: Codings) throws(HTTPPayloadError) {
        decodedByteCount = 0
        carry?.removeAll()
        try stage.reset(codings.names[0])
        // (Compared first: nearly every body has one coding, and the decoder had none around it before.)
        if codings.count > 1 || outer != nil { outer = try Self.outer(codings, 1, reusing: outer) }
    }

    /// The codings from `index` on, each around the one before it, in the stages of `old` as far as there are any.
    private static func outer(_ codings: Codings, _ index: Int, reusing old: OuterCoding?) throws(HTTPPayloadError) -> OuterCoding? {
        guard index < codings.count else { return nil }
        let around = try outer(codings, index &+ 1, reusing: old?.detach())
        guard let old else { return try OuterCoding(codings.names[index], outer: around) }
        try old.reset(codings.names[index], outer: around)
        return old
    }

    /// A decoder for a body coded with `coding`, then (if not `nil`) with `then`.
    public init(applied coding: HTTPContentCoding, then: HTTPContentCoding? = nil, maximumDecodedByteCount: Int = 1 << 30) throws(HTTPPayloadError) {
        try self.init(Self.codings(coding, then), maximumDecodedByteCount)
    }

    private init(_ codings: Codings, _ maximumDecodedByteCount: Int) throws(HTTPPayloadError) {
        self.maximumDecodedByteCount = maximumDecodedByteCount
        // Decoding runs in reverse: the coding applied last is undone first, and each has the one after it.
        outer = try Self.outer(codings, 1, reusing: nil)
        stage = try ContentDecodingStage(codings.names[0])
    }

    /// Whether the coded stream is at an end: the body may end here (for gzip and zstd, the end of a member or frame,
    /// which more may follow).
    public var isFinished: Bool { stage.finished && outer?.isFinished ?? true }

    /// Whether the coded stream has ended for good: no more body data may follow (after a gzip member or a zstd frame,
    /// the next one may). Of several codings the outermost says so, whose stream the body is.
    @inlinable var isClosed: Bool { outer?.isClosed ?? stage.isClosed }

    /// What may go between two codings: as much as the body, and what coding can add to bytes that don't get smaller.
    private var maximumCodedByteCount: Int {
        let (sum, overflows) = maximumDecodedByteCount.addingReportingOverflow(maximumDecodedByteCount &>> 3 &+ 64 << 10)
        return overflows ? .max : sum
    }

    /// Decodes as much of `input` as it can into `output`.
    ///
    /// - Returns: The input consumed (pass the rest again with more) and the output produced; `.finished` once the
    ///   coded stream has ended.
    public mutating func decode(_ input: RawSpan, into output: inout OutputRawSpan) throws(HTTPPayloadError) -> TransformProgress {
        let before = output.byteCount
        var progress = carriedByteCount == 0 ? try decodeDirect(input, into: &output) : try decodeCarried(input, into: &output)
        decodedByteCount &+= output.byteCount &- before
        guard decodedByteCount <= maximumDecodedByteCount else { throw .tooLarge }
        // A member or frame that ends where the carried bytes do: what's left of the piece begins the next one.
        if progress.status == .finished, progress.consumed < input.byteCount, !isClosed { progress.status = .needsInput }
        return progress
    }

    /// Whether bytes came after the end that nothing follows, and were kept as what completes a unit would be: the body is malformed then. (Others that came after it
    /// are left: ``decode(_:into:)`` has finished without having consumed them.)
    public var hasBytesAfterEnd: Bool { isClosed && carriedByteCount > 0 }

    /// Decodes straight from `input`. When the codecs stop short of its end wanting more input (a symbol or a unit cut by
    /// the piece's end: they ask for the rest again with what follows), the rest is kept in the carry buffer and reported
    /// consumed: a body's pieces aren't contiguous (chunk data between size lines), so a caller can't pass it again with
    /// more. The common case, a piece decoded to its end, copies nothing.
    @usableFromInline
    mutating func decodeDirect(_ input: RawSpan, into output: inout OutputRawSpan) throws(HTTPPayloadError) -> TransformProgress {
        var progress = if let outer {
            try outer.decode(input, before: &stage, into: &output, limit: maximumCodedByteCount)
        } else {
            try stage.decode(input, into: &output)
        }
        if progress.status == .needsInput, progress.consumed < input.byteCount {
            try stash(input.extracting(droppingFirst: progress.consumed))
            progress.consumed = input.byteCount
        }
        return progress
    }

    /// Decodes from the carried bytes, topped up from `input` (as much as fits). Reports the bytes of `input` it took.
    @usableFromInline
    mutating func decodeCarried(_ input: RawSpan, into output: inout OutputRawSpan) throws(HTTPPayloadError) -> TransformProgress {
        let take = Swift.min(input.byteCount, Self.carryCapacity &- carriedByteCount)
        carry!.append(copying: input.extracting(0..<take))
        let progress: TransformProgress, limit = maximumCodedByteCount
        // A `~Copyable` optional: borrowed with `switch` (`carry!` would consume it). The stages are other stored
        // properties, so they can change while the carry buffer is borrowed.
        switch carry {
        case let .some(buffer):
            progress = if let outer {
                try outer.decode(buffer.unread, before: &stage, into: &output, limit: limit)
            } else {
                try stage.decode(buffer.unread, into: &output)
            }
        case .none: preconditionFailure("Carried bytes have a carry buffer")
        }
        carry!.consume(progress.consumed)
        let left = carriedByteCount
        if left == Self.carryCapacity, progress.consumed == 0, progress.produced == 0, progress.status == .needsInput {
            // The codec wants more than the carry buffer holds without having used any of it: not a stream it can decode.
            throw .malformed
        }
        return TransformProgress(consumed: take, produced: progress.produced,
                                 status: progress.status == .finished || left == 0 ? progress.status : progress.status == .needsOutput ? .needsOutput : .needsInput)
    }

    /// The bytes waiting in the carry buffer: 0 when there's none.
    @usableFromInline var carriedByteCount: Int {
        switch carry {
        case let .some(buffer): buffer.unreadByteCount
        case .none: 0
        }
    }

    @usableFromInline
    mutating func stash(_ rest: RawSpan) throws(HTTPPayloadError) {
        guard rest.byteCount <= Self.carryCapacity else { throw .malformed }
        if carry == nil { carry = ByteBuffer(capacity: Self.carryCapacity) }
        carry!.removeAll()
        carry!.append(copying: rest)
    }

    /// Checks that the coded stream ended (call when the body has): throws ``HTTPPayloadError/malformed`` if it was
    /// cut short. Identity bodies end anywhere.
    public func finish() throws(HTTPPayloadError) {
        // Every stage: an outer stream can be cut short after the inner one happened to end.
        guard stage.mayEnd, outer?.mayEnd ?? true else { throw .malformed }
    }
}

/// A coding applied after another, so undone before it. (On the heap: nearly every body has one coding or none.)
@usableFromInline
final class OuterCoding {
    private var state: State

    /// What's kept of it: its decoder, what that has made for the next stage to read, and the coding applied after this one.
    fileprivate struct State: ~Copyable {
        var stage: ContentDecodingStage
        var decoded = ByteBuffer(capacity: 64 << 10)
        var decodedByteCount = 0
        var outer: OuterCoding?
    }

    init(_ coding: HTTPContentCoding, outer: OuterCoding?) throws(HTTPPayloadError) { state = try State(stage: ContentDecodingStage(coding), outer: outer) }

    /// As ``ContentDecodingStage/reset(_:)``.
    func reset(_ coding: HTTPContentCoding, outer: OuterCoding?) throws(HTTPPayloadError) {
        state.decoded.removeAll()
        state.decodedByteCount = 0
        state.outer = outer
        try state.stage.reset(coding)
    }

    var coding: HTTPContentCoding { state.stage.coding }
    var outer: OuterCoding? { state.outer }

    /// The codings around this one, which then has none.
    func detach() -> OuterCoding? {
        defer { state.outer = nil }
        return state.outer
    }

    /// Whether this stream is at its end, and those around it; whether the outermost has ended for good; and whether the body may end here.
    var isFinished: Bool { state.stage.finished && state.decoded.isEmpty && state.outer?.isFinished ?? true }
    @usableFromInline var isClosed: Bool { state.outer?.isClosed ?? state.stage.isClosed }
    var mayEnd: Bool { state.stage.mayEnd && state.outer?.mayEnd ?? true }

    /// Decodes `input`, as it was sent, and what comes of that by `next`, the coding applied before this one, into `output`.
    ///
    /// - Parameter limit: The most bytes that may go between two codings.
    func decode(
        _ input: RawSpan, before next: inout ContentDecodingStage, into output: inout OutputRawSpan, limit: Int
    ) throws(HTTPPayloadError) -> TransformProgress {
        try state.decode(input, before: &next, into: &output, limit: limit)
    }
}

private extension OuterCoding.State {
    mutating func decode(
        _ input: RawSpan, before next: inout ContentDecodingStage, into output: inout OutputRawSpan, limit: Int
    ) throws(HTTPPayloadError) -> TransformProgress {
        var consumed = 0, isStalled = false
        let before = output.byteCount
        while true {
            // More for the next stage when it has used up what there was, or has stalled on a partial unit at its end: what's left moves to
            // the front, and more is appended after it. Without more input too: this stream may hold more than there was room for, and has a
            // trailer to read, or its next member, when that one is at its end.
            var wentOn = true
            if decoded.isEmpty || isStalled {
                decoded.compact()
                guard !decoded.isFull else { throw .malformed }
                let used = try decodeMore(input.extracting(droppingFirst: consumed), limit: limit)
                consumed &+= used.consumed
                wentOn = used.consumed > 0 || used.produced > 0
            }
            if next.isClosed, !decoded.isEmpty { throw .malformed }
            let used = try next.decode(decoded.unread, into: &output)
            decoded.consume(used.consumed)
            isStalled = used.consumed == 0 && used.produced == 0
            if used.status == .needsOutput || output.freeCapacity == 0 && (wentOn || !isStalled) {
                return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: .needsOutput)
            }
            if !wentOn, decoded.isEmpty || isStalled {
                let isFinished = next.finished && stage.finished && decoded.isEmpty && outer?.isFinished ?? true
                return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: isFinished ? .finished : .needsInput)
            }
        }
    }

    /// Decodes what it can of `input` to the end of `decoded`.
    private mutating func decodeMore(_ input: RawSpan, limit: Int) throws(HTTPPayloadError) -> TransformProgress {
        let progress = try decoded.fill { (output: inout OutputRawSpan) throws(HTTPPayloadError) in
            if let outer { return try outer.decode(input, before: &stage, into: &output, limit: limit) }
            return try stage.decode(input, into: &output)
        }
        decodedByteCount &+= progress.produced
        guard decodedByteCount <= limit else { throw .tooLarge }
        return progress
    }
}

/// A body coded with one content coding, as it's produced: BytesCompression's `Compressor` (its DEFLATE (gzip, zlib),
/// Brotli, and Zstandard encoders), the coding mapped to its `CompressionFormat`.
public struct HTTPContentEncoder: ~Copyable {
    /// The coding.
    public let coding: HTTPContentCoding
    @usableFromInline var compressor = Compressor()

    /// An encoder for `coding` at `level` (DEFLATE 1–9, or 0 for stored blocks; Brotli quality 0–11, 0 running as 1;
    /// Zstandard libzstd's levels 1–4, or 0 for its default, 3, with a 512 KiB window: RFC 9659 limits a `zstd` content
    /// coding's window to 8 MB, and a smaller one keeps memory per response down, at 0–4% in size).
    ///
    /// - Throws: ``HTTPPayloadError/unsupportedCoding`` for a negative level (higher levels than a coding has run as its
    ///   highest: DEFLATE's above 9 as 9, Brotli's 10 and 11 as 9, Zstandard's above 4 as 4).
    public init(_ coding: HTTPContentCoding, level: Int? = nil) throws(HTTPPayloadError) {
        self.coding = coding
        do throws(BytesError) {
            switch coding {
            case .gzip: try compressor.reset(for: .deflate(.gzip, level: level ?? 6))
            case .deflate: try compressor.reset(for: .deflate(.zlib, level: level ?? 6))
            case .brotli: try compressor.reset(for: .brotli(quality: level ?? 5))
            case .identity: break
            case .zstd: try compressor.reset(for: .zstdForHTTP(level: level ?? 3))
            }
        } catch {
            throw .unsupportedCoding
        }
    }

    /// Starts another body with the same coding and level, keeping the encoder's memory.
    public mutating func reset() {
        compressor.reset()
    }

    /// Encodes as much of `input` as fits into `output`; `flush` `.finish` ends the stream (`.flush` makes everything so
    /// far decodable, for streaming responses).
    public mutating func encode(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(HTTPPayloadError) -> TransformProgress {
        do {
            switch coding {
            case .gzip, .deflate, .brotli, .zstd: return try compressor.compress(input, into: &output, flush: flush)
            default:
                let take = Swift.min(input.byteCount, output.freeCapacity)
                output.append(copying: input.extracting(0..<take))
                return TransformProgress(consumed: take, produced: take,
                                         status: take < input.byteCount ? .needsOutput : flush == .finish ? .finished : .needsInput)
            }
        } catch {
            throw .outOfRoom
        }
    }
}
