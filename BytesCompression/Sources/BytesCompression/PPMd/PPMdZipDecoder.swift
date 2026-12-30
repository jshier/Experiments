public import Bytes

/// A ZIP PPMd entry's parameters (method 98): the model's order and memory, and what it does when that's full, from the payload's first two bytes.
///
/// ```swift
/// let parameters = try PPMdZipParameters(zipHeader: payload)
/// try decoder.reset(parameters, decodedSize: entrySize)
/// // The stream is what follows the first `PPMdZipParameters.zipHeaderSize` bytes.
/// ```
public struct PPMdZipParameters: Hashable, Sendable {
    /// What a model does when its memory is full.
    public enum Restoration: Hashable, Sendable {
        /// It starts again, empty (7-Zip's up to `-mx=6`).
        case restart
        /// Its highest orders are cut off until a quarter of the memory is free (7-Zip's from `-mx=7`).
        case cutOff
    }

    /// The size of the header before the stream: 2 bytes.
    public static var zipHeaderSize: Int { 2 }
    /// The orders there can be: 2 to 16.
    public static var orders: ClosedRange<Int> { 2...16 }
    /// The model sizes there can be: 1 to 256 MiB.
    public static var memorySizes: ClosedRange<Int> { (1 << 20)...(256 << 20) }

    /// The model's maximum order.
    public var order: Int
    /// The model's memory in bytes: a whole number of MiB.
    public var memorySize: Int
    /// What the model does when its memory is full.
    public var restoration: Restoration

    /// Parameters from their values (checked by ``PPMdZipDecoder/reset(_:decodedSize:)``).
    ///
    /// - Parameters:
    ///   - order: The model's maximum order.
    ///   - memorySize: The model's memory in bytes.
    ///   - restoration: What the model does when its memory is full.
    @inlinable
    public init(order: Int, memorySize: Int, restoration: Restoration) {
        self.order = order
        self.memorySize = memorySize
        self.restoration = restoration
    }

    /// Reads an entry's header (APPNOTE 5.10): 16 bits, little-endian, of the order less 1 (4 bits), the memory in MiB less 1 (8), and the restoration method (4).
    ///
    /// - Parameter header: At least ``zipHeaderSize`` bytes: the payload's first.
    /// - Throws: ``BytesError/insufficientData`` for fewer bytes; ``BytesError/unsupported`` for a model that's frozen when it's full (method 2), whose coding differs between
    ///   revisions of the variant, so that 7-Zip refuses it too; ``BytesError/invalidValue`` for an order of 1 or another method.
    public init(zipHeader header: RawSpan) throws(BytesError) {
        guard header.byteCount >= Self.zipHeaderSize else { throw .insufficientData }
        let value = Int(header.byte(at: 0)) | Int(header.byte(at: 1)) << 8
        order = (value & 0xF) + 1
        memorySize = ((value >> 4 & 0xFF) + 1) << 20
        guard order >= Self.orders.lowerBound else { throw .invalidValue }
        switch value >> 12 {
        case 0: restoration = .restart
        case 1: restoration = .cutOff
        case 2: throw .unsupported
        default: throw .invalidValue
        }
    }

    /// Whether a header can say these: the order within ``orders``, and the memory a whole number of MiB within ``memorySizes``.
    public var isSupported: Bool {
        Self.orders.contains(order) && Self.memorySizes.contains(memorySize) && memorySize & ((1 << 20) - 1) == 0
    }
}

extension PPMdZipParameters: PPMdStreamParameters {}

extension PPMdI: PPMdStreamModel {
    mutating func start(_ parameters: PPMdZipParameters) {
        start(order: parameters.order, restoration: parameters.restoration == .restart ? .restart : .cutOff)
    }
}

/// PPMd as ZIP codes it (method 98): variant I, revision 1, with a carry-less range decoder (7-Zip's `Ppmd8.c`, `Ppmd8Dec.c`), for one stream at a time.
///
/// Start each stream with ``reset(_:decodedSize:)``, then push its bytes, those after the header (``PPMdZipParameters/init(zipHeader:)``), through ``transform(_:into:flush:)``,
/// the last with `.finish` (or ``decompress(_:into:)``, which never ends the input).
///
/// **Input.** The decoder stages its input itself (up to 64 KiB a call) and decodes a symbol only while the staged bytes hold the most one can read (76 bytes at order 16), so
/// a stream's last bytes wait for `.finish`. Staged bytes count as consumed, those after the stream's end too.
///
/// **Memory.** Limits are set at creation: a stream whose model is larger than ``maximumMemorySize`` throws ``BytesError/limitExceeded`` before anything is allocated. The
/// model's block is allocated by the first stream's reset and kept for later ones that fit in it (it only grows), though the system gives it memory only as the model fills;
/// ``releaseMemory()`` gives it back. The tables (about 8 KiB) come with the model, the 64 KiB staging area with the decoder. Decoding allocates nothing.
///
/// **The stated size.** With a decoded size, the stream decodes to exactly that many bytes, then is finished (the end marker 7-Zip writes after them isn't read); an end marker
/// before it throws ``BytesError/invalidValue``. Without one, the end marker ends the stream.
@safe
public struct PPMdZipDecoder: ~Copyable {
    /// The largest model allowed by default: the largest there is, 256 MiB.
    public static var defaultMaximumMemorySize: Int { PPMdZipParameters.memorySizes.upperBound }

    /// The largest model a stream may ask for.
    public let maximumMemorySize: Int

    private var stream = PPMdStream<PPMdI>()

    /// Whether the stream has ended and all its output has been delivered.
    public var isFinished: Bool { stream.isFinished }

    /// A decoder with no stream: ``reset(_:decodedSize:)`` starts one. Allocates the 64 KiB staging area.
    ///
    /// - Parameter maximumMemorySize: The largest model a stream may ask for.
    /// - Precondition: `maximumMemorySize` isn't negative.
    public init(maximumMemorySize: Int = PPMdZipDecoder.defaultMaximumMemorySize) {
        precondition(maximumMemorySize >= 0, "A negative PPMd memory limit")
        self.maximumMemorySize = maximumMemorySize
    }

    /// Starts a new stream with `parameters`, of `decodedSize` bytes or ended by its end marker. Makes the model, or
    /// keeps the last one's block when it's large enough.
    ///
    /// - Parameters:
    ///   - parameters: The entry's order, memory, and restoration.
    ///   - decodedSize: The stream's size as its container states it; `nil` if unknown.
    /// - Throws: ``BytesError/unsupported`` for parameters no header can say (``PPMdZipParameters/isSupported``);
    ///   ``BytesError/limitExceeded`` for a model larger than ``maximumMemorySize``, before allocating;
    ///   ``BytesError/invalidValue`` for a negative size.
    public mutating func reset(_ parameters: PPMdZipParameters, decodedSize: Int?) throws(BytesError) {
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
    /// - Throws: ``BytesError/invalidValue`` for data no model state explains, first bytes that can't start the range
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

extension PPMdZipDecoder: @unchecked Sendable {}

extension PPMdZipDecoder: ByteTransform {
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

extension PPMdZipDecoder: ResettableByteTransform {}
