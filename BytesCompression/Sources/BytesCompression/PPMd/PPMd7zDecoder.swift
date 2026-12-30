public import Bytes

/// A 7z PPMd coder's parameters (method 030401): the model's order and memory, from its five property bytes.
///
/// ```swift
/// let parameters = try PPMd7zParameters(properties: coderProperties)
/// try decoder.reset(parameters, decodedSize: unpackSize)
/// ```
public struct PPMd7zParameters: Hashable, Sendable {
    /// The orders 7-Zip decodes: 2–64.
    public static var orders: ClosedRange<Int> { 2...64 }
    /// The model sizes 7-Zip decodes: 2 KiB to 4 GiB − 36 bytes.
    public static var memorySizes: ClosedRange<Int> { (1 << 11)...(0xFFFF_FFFF - 12 * 3) }

    /// The model's maximum order.
    public var order: Int
    /// The model's memory in bytes: allocated whole whatever the data.
    public var memorySize: Int

    /// Parameters from their values (checked by ``PPMd7zDecoder/reset(_:decodedSize:)``).
    ///
    /// - Parameters:
    ///   - order: The model's maximum order.
    ///   - memorySize: The model's memory in bytes.
    @inlinable
    public init(order: Int, memorySize: Int) {
        self.order = order
        self.memorySize = memorySize
    }

    /// Reads a coder's properties: the order (1 byte), then the memory size (32 bits, little-endian). Bytes past the
    /// fifth are ignored, as 7-Zip ignores them.
    ///
    /// - Parameter properties: The coder's properties.
    /// - Throws: ``BytesError/invalidValue`` for fewer than five bytes; ``BytesError/unsupported`` for an order or
    ///   memory size outside ``orders`` and ``memorySizes`` (7-Zip's `E_NOTIMPL`).
    public init(properties: RawSpan) throws(BytesError) {
        guard properties.byteCount >= 5 else { throw .invalidValue }
        order = Int(properties.byte(at: 0))
        var size = 0
        for index in 0..<4 {
            size |= Int(properties.byte(at: 1 &+ index)) << (8 &* index)
        }
        memorySize = size
        guard isSupported else { throw .unsupported }
    }

    /// Whether 7-Zip decodes these: the order and memory size within ``orders`` and ``memorySizes``.
    public var isSupported: Bool {
        Self.orders.contains(order) && Self.memorySizes.contains(memorySize)
    }
}

extension PPMd7zParameters: PPMdStreamParameters {}

extension PPMdH: PPMdStreamModel where Coder == SevenZipPPMdRangeDecoder {
    mutating func start(_ parameters: PPMd7zParameters) { startModel(order: parameters.order) }
}

/// PPMd variant H as 7z codes it (method 030401): the model with 7-Zip's range decoder (`Ppmd7.c`, `Ppmd7Dec.c`), for
/// one stream at a time.
///
/// Start each stream with ``reset(_:decodedSize:)``, then push its bytes through ``transform(_:into:flush:)``, the last
/// with `.finish` (or ``decompress(_:into:)``, which never ends the input).
///
/// **Input.** The decoder stages its input itself (up to 64 KiB a call) and decodes a symbol only while the staged
/// bytes hold the most one can read (``symbolInput(order:)``, a few hundred bytes), so a stream's last bytes wait for
/// `.finish`. Staged bytes count as consumed: bytes after a stream's end that were given with it are taken too (7z's
/// pack streams end where the stream does).
///
/// **Memory.** Limits are set at creation: a stream whose model is larger than ``maximumMemorySize`` throws
/// ``BytesError/limitExceeded`` before anything is allocated. The model's block is allocated by the first stream's
/// reset and kept for later streams that fit in it (it grows only); ``releaseMemory()`` gives it back. The tables
/// (about 18 KiB) come with the model, the 64 KiB staging area with the decoder. Decoding allocates nothing.
///
/// **The stated size.** With a decoded size, the stream decodes to exactly that many bytes, then is finished (the
/// end marker 7-Zip may write after them isn't read); an end marker before it throws ``BytesError/invalidValue``, as
/// LZMA's does. Without one, the end marker ends the stream.
@safe
public struct PPMd7zDecoder: ~Copyable {
    /// The largest model allowed by default: 7-Zip's largest, 4 GiB − 36 bytes.
    public static var defaultMaximumMemorySize: Int { PPMd7zParameters.memorySizes.upperBound }

    /// The largest model a stream may ask for.
    public let maximumMemorySize: Int

    private var stream = PPMdStream<PPMdH<SevenZipPPMdRangeDecoder>>()

    /// Whether the stream has ended and all its output has been delivered.
    public var isFinished: Bool { stream.isFinished }

    /// A decoder with no stream: ``reset(_:decodedSize:)`` starts one. Allocates the 64 KiB staging area.
    ///
    /// - Parameter maximumMemorySize: The largest model a stream may ask for.
    /// - Precondition: `maximumMemorySize` isn't negative.
    public init(maximumMemorySize: Int = PPMd7zDecoder.defaultMaximumMemorySize) {
        precondition(maximumMemorySize >= 0, "A negative PPMd memory limit")
        self.maximumMemorySize = maximumMemorySize
    }

    /// The most input one symbol of a model of `order` reads: two bytes per range decoder step, a step per context it
    /// escapes through and one more, and 4 bytes of slack.
    ///
    /// - Parameter order: The model's maximum order.
    /// - Returns: The bytes.
    public static func symbolInput(order: Int) -> Int {
        SevenZipPPMdRangeDecoder.symbolInput(maxOrder: order)
    }

    // MARK: Streams

    /// Starts a new stream with `parameters`, of `decodedSize` bytes or ended by its end marker. Makes the model, or
    /// keeps the last one's block when it's large enough.
    ///
    /// - Parameters:
    ///   - parameters: The coder's order and memory.
    ///   - decodedSize: The stream's size as its container states it; `nil` if unknown.
    /// - Throws: ``BytesError/unsupported`` for parameters outside 7-Zip's (``PPMd7zParameters/isSupported``);
    ///   ``BytesError/limitExceeded`` for a model larger than ``maximumMemorySize``, before allocating;
    ///   ``BytesError/invalidValue`` for a negative size.
    public mutating func reset(_ parameters: PPMd7zParameters, decodedSize: Int?) throws(BytesError) {
        guard (decodedSize ?? 0) >= 0 else { throw .invalidValue }
        guard parameters.isSupported else { throw .unsupported }
        guard parameters.memorySize <= maximumMemorySize else { throw .limitExceeded }
        stream.reset(parameters, decodedSize: decodedSize)
    }

    /// Starts a new stream with the last stream's parameters and size, allocating nothing. Before any
    /// ``reset(_:decodedSize:)``, or after ``releaseMemory()``, it does nothing: decoding throws until one.
    public mutating func reset() {
        stream.reset()
    }

    /// Gives back the model's block and tables, keeping the staging area. Decoding then throws
    /// ``BytesError/invalidValue`` until ``reset(_:decodedSize:)`` starts a stream.
    public mutating func releaseMemory() {
        stream.releaseMemory()
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the stream's next bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// It returns having staged all of `input` and needing more (``TransformStatus/needsInput``), with `output` full
    /// (``TransformStatus/needsOutput``), or with the stream done and all of it delivered (``TransformStatus/finished``).
    /// A call given input or room makes progress unless it returns `.needsInput` with all of `input` consumed.
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the decoded bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for data no model state explains, a first byte that can't start the range
    ///   decoder, an end marker before the stated size, or no stream (before ``reset(_:decodedSize:)``, or after
    ///   ``releaseMemory()``). After an error, every call throws it until the next reset.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        try stream.decode(input, inputEnded: false, into: &output)
    }

    /// ``decompress(_:into:)`` with `input` ending the stream: ``transform(_:into:flush:)``'s `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        try stream.decode(input, inputEnded: true, into: &output)
    }
}

extension PPMd7zDecoder: @unchecked Sendable {}

extension PPMd7zDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream.
    public typealias Failure = BytesError

    /// 1: the decoder stages its input itself (up to 64 KiB), so it never asks to be given more than it was.
    public static var maximumUnitByteCount: Int { 1 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the stream ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The stream's next bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the stream: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    @inlinable
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        guard flush == .finish else { return try decompress(input, into: &output) }
        return try finish(input, into: &output)
    }
}

extension PPMd7zDecoder: ResettableByteTransform {}
