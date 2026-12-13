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
        order = Int(properties.load(fromByteOffset: 0, as: UInt8.self))
        var size = 0
        for index in 0..<4 {
            size |= Int(properties.load(fromByteOffset: 1 &+ index, as: UInt8.self)) << (8 &* index)
        }
        memorySize = size
        guard isSupported else { throw .unsupported }
    }

    /// Whether 7-Zip decodes these: the order and memory size within ``orders`` and ``memorySizes``.
    public var isSupported: Bool {
        Self.orders.contains(order) && Self.memorySizes.contains(memorySize)
    }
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

    static var stagingCapacity: Int { 1 << 16 }

    /// The largest model a stream may ask for.
    public let maximumMemorySize: Int

    /// The model (and its range decoder), made by the first reset; `nil` after ``releaseMemory()``.
    var model: PPMdH<SevenZipPPMdRangeDecoder>?
    /// The staged input: `stagingData` bytes, read up to `position`.
    let staging: CodecWorkspace
    var stagingData = 0
    var position = 0

    /// The current stream's parameters and size, kept for ``reset()``.
    var parameters: PPMd7zParameters?
    var decodedSize: Int?
    var produced = 0
    /// The range decoder and the model are started (after the stream's first five bytes).
    var started = false
    /// What the stream threw: thrown again by every call until the next reset.
    var failure: BytesError?

    /// Whether the stream has ended and all its output has been delivered.
    public private(set) var isFinished = false

    /// A decoder with no stream: ``reset(_:decodedSize:)`` starts one. Allocates the 64 KiB staging area.
    ///
    /// - Parameter maximumMemorySize: The largest model a stream may ask for.
    /// - Precondition: `maximumMemorySize` isn't negative.
    public init(maximumMemorySize: Int = PPMd7zDecoder.defaultMaximumMemorySize) {
        precondition(maximumMemorySize >= 0, "A negative PPMd memory limit")
        self.maximumMemorySize = maximumMemorySize
        staging = CodecWorkspace(byteCount: Self.stagingCapacity, zeroed: false)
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
        let memorySize = UInt32(parameters.memorySize)
        if model == nil {
            model = PPMdH(memorySize: memorySize)
        } else {
            model!.resize(memorySize: memorySize)
        }
        self.parameters = parameters
        self.decodedSize = decodedSize
        restart()
    }

    /// Starts a new stream with the last stream's parameters and size, allocating nothing. Before any
    /// ``reset(_:decodedSize:)``, or after ``releaseMemory()``, it does nothing: decoding throws until one.
    public mutating func reset() {
        guard parameters != nil, model != nil else { return }
        restart()
    }

    /// Gives back the model's block and tables, keeping the staging area. Decoding then throws
    /// ``BytesError/invalidValue`` until ``reset(_:decodedSize:)`` starts a stream.
    public mutating func releaseMemory() {
        model = nil
        started = false
        isFinished = false
        stagingData = 0
        position = 0
    }

    /// Empties the staging area and points the range decoder at it, for the stream to start again.
    mutating func restart() {
        produced = 0
        started = false
        isFinished = false
        failure = nil
        stagingData = 0
        position = 0
        // Unsafe: the staging area as the range decoder's input. Safe: it lives as long as the decoder, which owns the
        // model; reads stop at the staged count it's given before each use.
        unsafe model!.coder.input.base = UnsafeRawPointer(staging.base)
        model!.coder.input.count = 0
        model!.coder.input.position = 0
        model!.coder.input.overrun = false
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
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: false, into: &output)
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// ``decompress(_:into:)`` with `input` ending the stream: ``transform(_:into:flush:)``'s `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: true, into: &output)
        guard status != .needsInput else { throw .insufficientData }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes until the input or the output runs out or the stream ends, keeping the first error.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        if let failure { throw failure }
        guard model != nil, let parameters else { throw .invalidValue }
        do throws(BytesError) {
            return try decodeStream(input, inputEnded: inputEnded, order: parameters.order, into: &output)
        } catch {
            failure = error
            throw error
        }
    }

    /// ``decode(_:inputEnded:into:)``'s loop: stage, start, then runs of symbols, each only while the staged bytes
    /// hold the most a symbol reads (or the input has ended).
    mutating func decodeStream(_ input: RawSpan, inputEnded: Bool, order: Int, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        let symbolInput = Self.symbolInput(order: order)
        var consumed = 0
        while true {
            if isFinished { return (consumed, .finished) }
            if let decodedSize, produced >= decodedSize {
                isFinished = true
                return (consumed, .finished)
            }
            consumed &+= stage(input.extracting(droppingFirst: consumed))
            let allStaged = inputEnded && consumed == input.byteCount
            let available = stagingData &- position
            model!.coder.input.count = stagingData
            model!.coder.input.position = position
            if !started {
                // The range decoder's five bytes: a zero, then the code.
                if !allStaged && available < 5 {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                let valid = model!.coder.start()
                position = model!.coder.position
                if model!.coder.overrun { throw .insufficientData }
                guard valid else { throw .invalidValue }
                model!.start(order: order)
                started = true
                continue
            }
            if output.freeCapacity == 0 { return (consumed, .needsOutput) }
            if !allStaged && available < symbolInput {
                if consumed < input.byteCount { continue }
                return (consumed, .needsInput)
            }
            // A symbol starts only while `symbolInput` bytes are staged past the position (the run stops at `limit`).
            let limit = allStaged ? Int.max : stagingData &- symbolInput &+ 1
            var count = output.freeCapacity
            if let decodedSize { count = min(count, decodedSize &- produced) }
            let run = model!.decode(into: &output, count: count, stoppingAt: limit)
            produced &+= run.produced
            position = run.position
            switch run.status {
            case .done, .refill:
                continue
            case .overrun:
                throw .insufficientData
            case .endMarker:
                // Short of a stated size: corrupt, as LZMA's early end marker.
                guard decodedSize == nil else { throw .invalidValue }
                isFinished = true
                return (consumed, .finished)
            case .invalid:
                throw .invalidValue
            }
        }
    }

    /// Moves what's left of the staging area to its start once half is read (or it's full and some is read), then
    /// stages as much of `input` as fits.
    ///
    /// - Returns: The bytes of `input` staged.
    mutating func stage(_ input: RawSpan) -> Int {
        // Unsafe: the staging area's start, which the decoder owns for its life.
        let base = unsafe staging.base
        if position >= Self.stagingCapacity / 2 || (input.byteCount > 0 && position > 0 && stagingData == Self.stagingCapacity) {
            // Unsafe: a move within the staging area. Safe: `position..<stagingData` is staged.
            unsafe base.copyMemory(from: base + position, byteCount: stagingData &- position)
            stagingData &-= position
            position = 0
        }
        let count = min(input.byteCount, Self.stagingCapacity &- stagingData)
        guard count > 0 else { return 0 }
        input.extracting(first: count).withUnsafeBytes { bytes in
            // Unsafe: copying into the staging area. Safe: `count` bytes fit before its capacity.
            unsafe (base + stagingData).copyMemory(from: bytes.baseAddress!, byteCount: count)
        }
        stagingData &+= count
        return count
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
