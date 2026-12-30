internal import Bytes

/// What a PPMd stream's container says of its model.
protocol PPMdStreamParameters: Sendable {
    var order: Int { get }
    /// In bytes: at most `UInt32.max`, once checked.
    var memorySize: Int { get }
}

/// A PPMd model with its range decoder, as ``PPMdStream`` drives it.
protocol PPMdStreamModel: ~Copyable {
    associatedtype Coder: PPMdRangeDecoder
    associatedtype Parameters: PPMdStreamParameters

    var coder: Coder { get set }

    init(memorySize: UInt32)
    mutating func resize(memorySize: UInt32)
    /// Starts an empty model of the order `parameters` have, in the block it's been made with or resized to.
    mutating func start(_ parameters: Parameters)
    mutating func decode(into output: inout OutputRawSpan, count: Int, stoppingAt limit: Int) -> PPMdRun
}

/// One PPMd stream at a time through a model that can't stop in the middle of a symbol: what ``PPMd7zDecoder`` and ``PPMdZipDecoder`` have in common, which is all but their
/// parameters. Input is staged, and a symbol decoded only while the staged bytes hold the most one can read, or the input has ended.
struct PPMdStream<Model: PPMdStreamModel & ~Copyable>: ~Copyable {
    static var stagingCapacity: Int { 1 << 16 }

    /// Made by the first reset; `nil` after ``releaseMemory()``.
    private var model: Model?
    /// The staged input: `stagingData` bytes, read up to `position`.
    private let staging = CodecWorkspace(byteCount: Self.stagingCapacity, zeroed: false)
    private var stagingData = 0
    private var position = 0

    /// The current stream's parameters and size, kept for ``reset()``.
    private var parameters: Model.Parameters?
    private var decodedSize: Int?
    private var produced = 0
    /// The range decoder and the model are started (after the stream's first bytes).
    private var started = false
    /// What the stream threw: thrown again by every call until the next reset.
    private var failure: BytesError?
    private(set) var isFinished = false

    init() {}

    // MARK: Streams

    /// Starts a new stream, its model made or the last one's block kept if it's large enough.
    ///
    /// - Parameter parameters: Checked by the caller, against its format and its limit.
    mutating func reset(_ parameters: Model.Parameters, decodedSize: Int?) {
        let memorySize = UInt32(parameters.memorySize)
        if model == nil {
            model = Model(memorySize: memorySize)
        } else {
            model!.resize(memorySize: memorySize)
        }
        self.parameters = parameters
        self.decodedSize = decodedSize
        restart()
    }

    /// Starts a new stream with the last one's parameters and size; nothing without a model.
    mutating func reset() {
        guard parameters != nil, model != nil else { return }
        restart()
    }

    mutating func releaseMemory() {
        model = nil
        started = false
        isFinished = false
        failure = nil
        stagingData = 0
        position = 0
    }

    private mutating func restart() {
        produced = 0
        started = false
        isFinished = false
        failure = nil
        stagingData = 0
        position = 0
    }

    // MARK: Decoding

    /// Decodes until the input or the output runs out or the stream ends, keeping the first error.
    ///
    /// - Throws: ``BytesError/insufficientData`` for a stream cut short, if `inputEnded`; ``BytesError/invalidValue`` for no stream, and for a damaged one.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if let failure { throw failure }
        guard model != nil, let parameters else { throw .invalidValue }
        let before = output.byteCount
        let consumed: Int
        let status: TransformStatus
        do throws(BytesError) {
            (consumed, status) = try decodeStream(input, inputEnded: inputEnded, parameters, into: &output)
        } catch {
            failure = error
            throw error
        }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// ``decode(_:inputEnded:into:)``'s loop: stage, start, then runs of symbols.
    private mutating func decodeStream(
        _ input: RawSpan, inputEnded: Bool, _ parameters: Model.Parameters, into output: inout OutputRawSpan
    ) throws(BytesError) -> (Int, TransformStatus) {
        let symbolInput = Model.Coder.symbolInput(maxOrder: parameters.order)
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
            // Unsafe: the staging area as the range decoder's input. Safe: it lives as long as this, which owns the
            // model; reads stop at the staged count.
            unsafe model!.coder.setInput(UnsafeRawPointer(staging.base), count: stagingData)
            model!.coder.position = position
            if !started {
                if !allStaged && available < Model.Coder.startByteCount {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                let valid = model!.coder.start()
                position = model!.coder.position
                if model!.coder.overrun { throw .insufficientData }
                guard valid else { throw .invalidValue }
                model!.start(parameters)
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

    /// Stages `input` (``InputStaging``).
    ///
    /// - Returns: The bytes of `input` staged.
    private mutating func stage(_ input: RawSpan) -> Int {
        // Unsafe: the staging area. Safe: it has `stagingCapacity` bytes, and `stagingData` of them are staged. (No slack: the reader stops at the count it's given.)
        let (taken, moved) = unsafe InputStaging.stage(
            input, position: position, in: staging.base, count: &stagingData, capacity: Self.stagingCapacity, slack: 0
        )
        position &-= moved
        return taken
    }
}
