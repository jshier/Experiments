public import Bytes

// StuffIt X's compression 6 ("Iron"): a block sorter. A stream starts with bit fields (least significant first): the
// inverse transform (1: Schindler's order-4 sort, ST4; 0: the BWT), the move-to-front variant (1: a ranking by recent
// counts; 0: plain), and nine P2 integers: three frequency limits' exponents, three byte shifts, three count shifts.
// Then blocks, each at a byte boundary: an end bit (1: the stream ends), the size (P2), a stored bit (1: the block's
// bytes follow, at the next byte), else the transform's origin (P2), then at the next byte one skipped byte and a
// range coder (32 bits, no low: renormalized a byte at a time to keep the range at 2^24 or more) coding runs:
//
// - A symbol of 4 from three frequency tables summed (one fixed, one per last byte, one per the last runs' lengths
//   and values): 0–2 are values, 3 a larger one: a bit length (up to 6, from adaptive bit weights of 12 bits shifted
//   by the stream's shifts, two averaged) and that many bits plus 1 (each with its own weight).
// - The value plus 1 (mod 256) is a move-to-front index, giving a byte; then the run's length: a bit length (up to
//   23) and its bits after a leading 1.
//
// The runs fill the transform's last column; the inverse BWT (``InverseBWT``) or ST4 gives the block's bytes. Written
// from the format as XADMaster 1.10.8's `XADStuffItXIronHandle.m` and `BWT.c` read it (format knowledge; the code is
// this module's own), checked against the streams' CRC-32s.

/// StuffIt X's compression 6 decoder ("Iron"), for one data stream at a time.
///
/// Start each stream with ``reset(decodedSize:)``, then push its bytes (its blocks' contents, in order, without the
/// container's P2 sizes) through ``transform(_:into:flush:)``.
///
/// The stream ends itself (its end bit); with a size, output stops there, as StuffIt X's readers stop. A stream
/// ending first finishes short, for the container to judge. The container checks its CRC-32.
///
/// **Memory.** About 200 KiB at creation (65 KiB of staged input, the models and their checkpoint); a stream's block
/// (5 bytes per byte of its size, up to 80 MiB for 2^24) when the first stream needing it starts, and 256 KiB more
/// for the first ST4 block, kept for later streams. Decoding allocates nothing else.
public struct StuffItIronDecoder: ~Copyable {
    // MARK: Layout

    enum Layout {
        /// Frequencies (`UInt32`): the fixed table (4), per last byte (256 × 4), per history (4 × 256 × 4).
        static let fixed = 0
        static let byLastByte = fixed + 4 * 4
        static let byHistory = byLastByte + 256 * 4 * 4
        static let frequencyEnd = byHistory + 4 * 256 * 4 * 4
        /// Bit weights (`UInt32`): the byte lengths' (8, and 8 × 8 by the last length), the bytes' bits (8 × 128),
        /// the counts' lengths (4 × 16 × 24, and 256 × 24 by byte), the counts' bits (24 × 24).
        static let byteLength = frequencyEnd
        static let byteLength2 = byteLength + 8 * 4
        static let byteBits = byteLength2 + 64 * 4
        static let countLength = byteBits + 8 * 128 * 4
        static let countLength2 = countLength + 4 * 16 * 24 * 4
        static let countBits = countLength2 + 256 * 24 * 4
        static let weightEnd = countBits + 24 * 24 * 4
        /// The ranking move-to-front's list (257 `UInt32`), places (257), and scores (257).
        static let order = (weightEnd + 63) & ~63
        static let places = order + 260 * 4
        static let scores = places + 260 * 4
        /// The last 4096 runs' bytes, for the ranking's decay (which reaches 2048 back: one more than a ring of 2048).
        static let history = scores + 260 * 4
        /// The plain move-to-front list (256 and 16 of slack).
        static let list = history + 4096
        /// ST4's byte counts (2 × 256 `UInt32`) and last-seen positions (256 `Int32`).
        static let counts = list + 256 + 64
        static let counts2 = counts + 256 * 4
        static let seen = counts2 + 256 * 4
        static let size = seen + 256 * 4
    }

    /// Where the stream is.
    enum Phase: UInt8 {
        /// The stream's fields.
        case start
        /// A block's header, or the end bit.
        case header
        /// A stored block's bytes.
        case stored
        /// A block's runs.
        case symbols
        /// A block's bytes going out.
        case output
        /// The stream has ended.
        case finished
    }

    /// The range decoder: a code and range, renormalized to keep the range at 2^24 or more.
    struct Coder {
        var code: UInt32 = 0
        var range: UInt32 = .max
        /// The next byte in the staged input.
        var position = 0
    }

    /// The stream's fields.
    struct Parameters {
        var st4 = false
        var ranking = false
        var limits: (UInt32, UInt32, UInt32) = (0, 0, 0)
        var byteShifts: (UInt32, UInt32, UInt32) = (0, 0, 0)
        var countShifts: (UInt32, UInt32, UInt32) = (0, 0, 0)
    }

    /// A block's runs so far and their context.
    struct Runs {
        var count = 0
        var runs = 0
        var valueHistory = 0
        var lengthHistory = 0
        var lastBits = 0
        var lastByte = 0
    }

    /// The ST4 walk's state.
    struct ST4Walk {
        var index = 0
        var value: UInt32 = 0
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    /// The models as before runs decoded on trial.
    let checkpoint = CodecWorkspace(byteCount: Layout.counts, zeroed: false)
    var staging = StuffItXStaging()
    var transform: InverseBWT
    /// ST4's pair counts (65536 `UInt32`) and bit vector, from the first ST4 block on.
    var st4Memory = GrowableWorkspace()
    var parameters = Parameters()
    var coder = Coder()
    var phase = Phase.start
    var blockSize = 0
    var origin = 0
    var runs = Runs()
    /// The walk: the inverse BWT's row (or ST4's state), and the bytes walked (or stored bytes copied).
    var row = 0
    var st4 = ST4Walk()
    var walked = 0
    /// Bytes delivered, and the stated size.
    var produced = 0
    var decodedSize: Int?
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false
    /// A call threw: later ones throw too, until a reset (the failing call's state mustn't be used).
    var failed = false

    /// The largest block a stream may use: larger ones throw ``BytesError/limitExceeded`` before anything is
    /// allocated for them.
    public var maximumBlockSize: Int { transform.maximumBlockSize }

    /// Creates a decoder, allocating its fixed memory (about 200 KiB); a stream's block memory comes when it starts.
    ///
    /// - Parameter maximumBlockSize: The largest block allowed: 2^24 (80 MiB of memory) by default, the most this
    ///   decoder takes (ST4 blocks take at most 2^23).
    /// - Precondition: `maximumBlockSize` isn't negative.
    public init(maximumBlockSize: Int = 1 << 24) {
        precondition(maximumBlockSize >= 0, "A negative block limit")
        transform = InverseBWT(maximumBlockSize: min(maximumBlockSize, InverseBWT.largestBlock))
    }

    /// Starts a new stream of `decodedSize` bytes, or of unknown size (ended by its end bit).
    ///
    /// - Parameter decodedSize: The stream's size, as its element states it; `nil` if unknown.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int?) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        staging.reset()
        parameters = Parameters()
        coder = Coder()
        phase = decodedSize == 0 ? .finished : .start
        blockSize = 0
        origin = 0
        runs = Runs()
        row = 0
        st4 = ST4Walk()
        walked = 0
        produced = 0
        isFinished = decodedSize == 0
        failed = false
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the stream's next bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// A call given input or room makes progress unless it returns ``TransformStatus/needsInput`` with all of `input`
    /// consumed (staged).
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the stream's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for a malformed stream; ``BytesError/limitExceeded`` for a block size
    ///   past ``maximumBlockSize``.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        try decode(input, inputEnded: false, into: &output)
    }

    /// ``decompress(_:into:)`` with `input` ending the stream: ``transform(_:into:flush:)``'s `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let progress = try decode(input, inputEnded: true, into: &output)
        guard progress.status != .needsInput else { throw .insufficientData }
        return progress
    }

    /// Decodes until the input or the output runs out or the stream ends; after a failure, throws
    /// ``BytesError/invalidValue`` until a reset.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !failed else { throw .invalidValue }
        do throws(BytesError) {
            return try decodeUnlatched(input, inputEnded: inputEnded, into: &output)
        } catch {
            failed = true
            throw error
        }
    }

    /// ``decode(_:inputEnded:into:)`` without the failure latch.
    mutating func decodeUnlatched(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        var consumed = 0
        let status = try unsafe LZBuffers.with(input, &output) { _, _, out, capacity throws(BytesError) -> (TransformStatus, Int) in
            var written = 0
            while true {
                if phase == .output {
                    // Unsafe: the output's free capacity. Safe: `written` is at most `capacity`.
                    written &+= try unsafe deliver(into: out.assumingMemoryBound(to: UInt8.self) + written, room: capacity &- written)
                    if phase == .output { return (.needsOutput, written) }
                    continue
                }
                if phase == .finished {
                    isFinished = true
                    return (.finished, written)
                }
                consumed &+= staging.stage(input.extracting(droppingFirst: consumed))
                staging.ended = inputEnded && consumed == input.byteCount
                if phase == .stored {
                    // Unsafe: the output's free capacity. Safe: `written` is at most `capacity`.
                    let copied = unsafe copyStored(into: out.assumingMemoryBound(to: UInt8.self) + written, room: capacity &- written)
                    written &+= copied
                    if phase == .stored {
                        if written == capacity { return (.needsOutput, written) }
                        if consumed < input.byteCount { continue }
                        if staging.ended { throw .insufficientData }
                        return (.needsInput, written)
                    }
                    continue
                }
                if try !advance() {
                    if consumed < input.byteCount { continue }
                    if staging.ended { throw .insufficientData }
                    return (.needsInput, written)
                }
            }
        }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes steps until a block's bytes are ready to go out, a stored block starts, or the stream ends (`true`), or
    /// a step could need input not yet staged (`false`).
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a step that read past the input's
    ///   end (whatever else it found wrong).
    mutating func advance() throws(BytesError) -> Bool {
        do throws(BytesError) {
            return try advanceSteps()
        } catch {
            if staging.overran { throw .insufficientData }
            throw error
        }
    }

    mutating func advanceSteps() throws(BytesError) -> Bool {
        while true {
            switch phase {
            case .start, .header:
                let mark = staging.mark
                do throws(BytesError) {
                    if phase == .start {
                        try readParameters()
                    } else {
                        try readHeader()
                    }
                } catch {
                    // Fields past what's staged: again with more input.
                    guard staging.overran, !staging.ended else { throw error }
                    staging.restore(mark)
                    return false
                }
            case .symbols:
                guard try decodeRuns() else { return false }
                // The next header starts after the coder's bytes.
                staging.alignToByte()
                try startOutput()
                return true
            case .stored, .output, .finished:
                return true
            }
        }
    }

    /// The stream's fields.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a frequency limit past 2^30.
    mutating func readParameters() throws(BytesError) {
        var parameters = Parameters()
        parameters.st4 = staging.bit() == 1
        parameters.ranking = staging.bit() == 1
        func limit(_ staging: inout StuffItXStaging) throws(BytesError) -> UInt32 {
            let exponent = try staging.p2()
            guard exponent <= 30 else { throw .invalidValue }
            return 1 &<< UInt32(exponent)
        }
        func shift(_ staging: inout StuffItXStaging) throws(BytesError) -> UInt32 {
            // Shifts past 31 leave nothing, as 31 does of weights below 2^12.
            try UInt32(min(staging.p2(), 31))
        }
        parameters.limits = try (limit(&staging), limit(&staging), limit(&staging))
        parameters.byteShifts = try (shift(&staging), shift(&staging), shift(&staging))
        parameters.countShifts = try (shift(&staging), shift(&staging), shift(&staging))
        try staging.checkEnd()
        self.parameters = parameters
        phase = .header
    }

    /// A block's header (then, for a coded block, its coder's first bytes), or the end bit.
    mutating func readHeader() throws(BytesError) {
        staging.alignToByte()
        if staging.bit() == 1 {
            try staging.checkEnd()
            phase = .finished
            return
        }
        let size = try staging.p2()
        guard size <= UInt64(transform.maximumBlockSize) else {
            try staging.checkEnd()
            throw .limitExceeded
        }
        blockSize = Int(size)
        if staging.bit() == 1 {
            staging.alignToByte()
            try staging.checkEnd()
            walked = 0
            // An empty block ends the stream, as XADMaster's block stream ends at a length of 0.
            phase = blockSize == 0 ? .finished : .stored
            return
        }
        let origin = try staging.p2()
        staging.alignToByte()
        _ = staging.byte()
        coder = Coder()
        coder.code = staging.bigEndian32()
        try staging.checkEnd()
        guard origin < size else { throw .invalidValue }
        // ST4's links hold 23-bit positions.
        guard !parameters.st4 || size <= 1 << 23 else { throw .invalidValue }
        try transform.reserve(blockSize: blockSize)
        self.origin = Int(origin)
        resetModels()
        runs = Runs()
        phase = .symbols
    }

    /// The models at a block's start: frequencies 1 (fixed) and 0, weights one half, the move-to-front lists in order.
    mutating func resetModels() {
        let frequencies = unsafe workspace.pointer(Layout.fixed, as: UInt32.self)
        // Unsafe: the frequency and weight regions. Safe: within the layout.
        unsafe frequencies.initialize(repeating: 1, count: 4)
        unsafe (frequencies + 4).initialize(repeating: 0, count: (Layout.frequencyEnd &- Layout.byLastByte) / 4)
        unsafe workspace.pointer(Layout.byteLength, as: UInt32.self)
            .initialize(repeating: 0x800, count: (Layout.weightEnd &- Layout.byteLength) / 4)
        let order = unsafe workspace.pointer(Layout.order, as: UInt32.self)
        let places = unsafe workspace.pointer(Layout.places, as: UInt32.self)
        let scores = unsafe workspace.pointer(Layout.scores, as: UInt32.self)
        let list = unsafe workspace.pointer(Layout.list, as: UInt8.self)
        for index in 0..<256 {
            // Unsafe: the lists' entries. Safe: 256 of each in the layout.
            unsafe order[index] = UInt32(index)
            unsafe places[index] = UInt32(index)
            unsafe scores[index] = 0
            unsafe list[index] = UInt8(truncatingIfNeeded: index)
        }
    }

    // MARK: The range coder

    /// Renormalizes: bytes in until the range is 2^24 or more.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a range of 0 (a weight of 0 or 4096 coded against: corrupt input).
    @unsafe @inline(__always)
    static func normalize(_ coder: inout Coder, _ staging: UnsafePointer<UInt8>) throws(BytesError) {
        while coder.range < 1 << 24 {
            guard coder.range != 0 else { throw .invalidValue }
            // Unsafe: a staged byte or the zeros after. Safe: a step reads within the staging's slack.
            coder.code = coder.code &<< 8 | UInt32(unsafe staging[coder.position])
            coder.position &+= 1
            coder.range &<<= 8
        }
    }

    /// A bit with probability `weight` / 4096 of 0.
    @unsafe @inline(__always)
    static func bit(_ coder: inout Coder, weight: UInt32, _ staging: UnsafePointer<UInt8>) throws(BytesError) -> UInt32 {
        let scale = coder.range &>> 12
        let threshold = scale &* weight
        let bit: UInt32
        if coder.code < threshold {
            bit = 0
            coder.range = threshold
        } else {
            bit = 1
            coder.code &-= threshold
            coder.range = scale &* (0x1000 &- weight)
        }
        try unsafe normalize(&coder, staging)
        return bit
    }

    /// A bit from one adaptive weight, which moves toward it by `shift`.
    @unsafe @inline(__always)
    static func bit(
        _ coder: inout Coder, _ weight: UnsafeMutablePointer<UInt32>, shift: UInt32, _ staging: UnsafePointer<UInt8>
    ) throws(BytesError) -> UInt32 {
        // Unsafe: the weight's load and update. Safe: the caller's weight is in the layout.
        let value = unsafe weight.pointee
        let bit = try unsafe Self.bit(&coder, weight: value, staging)
        unsafe weight.pointee = bit == 0 ? value &+ (0x1000 &- value) &>> shift : value &- value &>> shift
        return bit
    }

    /// A bit from two adaptive weights averaged, each moving toward it by its shift.
    @unsafe @inline(__always)
    static func bit(
        _ coder: inout Coder, _ first: UnsafeMutablePointer<UInt32>, shift firstShift: UInt32,
        _ second: UnsafeMutablePointer<UInt32>, shift secondShift: UInt32, _ staging: UnsafePointer<UInt8>
    ) throws(BytesError) -> UInt32 {
        // Unsafe: the weights' loads and updates. Safe: the caller's weights are in the layout.
        let a = unsafe first.pointee
        let b = unsafe second.pointee
        let bit = try unsafe Self.bit(&coder, weight: (a &+ b) &>> 1, staging)
        if bit == 0 {
            unsafe first.pointee = a &+ (0x1000 &- a) &>> firstShift
            unsafe second.pointee = b &+ (0x1000 &- b) &>> secondShift
        } else {
            unsafe first.pointee = a &- a &>> firstShift
            unsafe second.pointee = b &- b &>> secondShift
        }
        return bit
    }

    // MARK: Runs

    /// Decodes the block's runs into its last column, until its size (`true`) or the staged input may not hold the
    /// next run (`false`).
    ///
    /// - Throws: ``BytesError/invalidValue`` for corrupt input.
    mutating func decodeRuns() throws(BytesError) -> Bool {
        let tables = unsafe Tables(
            staging: UnsafePointer(staging.base), base: workspace.base, block: transform.block, blockSize: blockSize,
            parameters: parameters
        )
        let stagedCount = staging.count
        let blockSize = blockSize
        let list = unsafe workspace.pointer(Layout.list)
        // The coder reads from the staging's position (which moves when the staging compacts) and leaves it after
        // its bytes.
        var coder = coder
        coder.position = staging.position
        var state = runs
        var front = unsafe list.loadUnaligned(as: SIMD16<UInt8>.self)
        defer {
            self.coder = coder
            staging.position = coder.position
            runs = state
            unsafe list.storeBytes(of: front, as: SIMD16<UInt8>.self)
        }
        while state.count < blockSize && coder.position &+ StuffItXStaging.lookahead <= stagedCount {
            try unsafe Self.step(&coder, &state, &front, tables)
        }
        if state.count == blockSize { return true }
        if staging.ended {
            while state.count < blockSize {
                guard coder.position <= stagedCount else { throw .insufficientData }
                try unsafe Self.step(&coder, &state, &front, tables)
            }
            guard coder.position <= stagedCount else { throw .insufficientData }
            return true
        }
        // On trial, from a checkpoint of the models (the ST4 scratch after them isn't touched).
        unsafe list.storeBytes(of: front, as: SIMD16<UInt8>.self)
        // Unsafe: copying the workspace's models. Safe: both workspaces hold `Layout.counts` bytes.
        unsafe checkpoint.base.copyMemory(from: workspace.base, byteCount: Layout.counts)
        let (startCoder, startState) = (coder, state)
        var decoded = 0
        while state.count < blockSize {
            var overran = false
            do throws(BytesError) {
                try unsafe Self.step(&coder, &state, &front, tables)
                overran = coder.position > stagedCount
            } catch {
                guard coder.position > stagedCount else { throw error }
                overran = true
            }
            if overran {
                // Unsafe: restoring the models. Safe: as the copy above.
                unsafe workspace.base.copyMemory(from: checkpoint.base, byteCount: Layout.counts)
                (coder, state) = (startCoder, startState)
                front = unsafe list.loadUnaligned(as: SIMD16<UInt8>.self)
                for _ in 0..<decoded {
                    try unsafe Self.step(&coder, &state, &front, tables)
                }
                return false
            }
            decoded &+= 1
        }
        return true
    }

    /// The memory a run's decoding uses, and the stream's fields.
    @unsafe
    struct Tables {
        let staging: UnsafePointer<UInt8>
        let base: UnsafeMutableRawPointer
        let block: UnsafeMutablePointer<UInt8>
        let blockSize: Int
        let parameters: Parameters
    }

    /// Decodes a run: its value, its byte, its length.
    ///
    /// - Throws: ``BytesError/invalidValue`` for corrupt input.
    @unsafe @inline(__always)
    static func step(_ coder: inout Coder, _ state: inout Runs, _ front: inout SIMD16<UInt8>, _ tables: Tables) throws(BytesError) {
        let (staging, base, block, blockSize, parameters) = unsafe (
            tables.staging, tables.base, tables.block, tables.blockSize, tables.parameters
        )
        let list = unsafe base + Layout.list
        // Unsafe: the layout's `UInt32` tables. Safe: offsets of the layout above.
        let fixed = unsafe (base + Layout.fixed).assumingMemoryBound(to: UInt32.self)
        let byLastByte = unsafe (base + Layout.byLastByte).assumingMemoryBound(to: UInt32.self)
        let byHistory = unsafe (base + Layout.byHistory).assumingMemoryBound(to: UInt32.self)
        let byteLength = unsafe (base + Layout.byteLength).assumingMemoryBound(to: UInt32.self)
        let byteLength2 = unsafe (base + Layout.byteLength2).assumingMemoryBound(to: UInt32.self)
        let byteBits = unsafe (base + Layout.byteBits).assumingMemoryBound(to: UInt32.self)
        let countLength = unsafe (base + Layout.countLength).assumingMemoryBound(to: UInt32.self)
        let countLength2 = unsafe (base + Layout.countLength2).assumingMemoryBound(to: UInt32.self)
        let countBits = unsafe (base + Layout.countBits).assumingMemoryBound(to: UInt32.self)
        // Unsafe: the three frequency tables' entries. Safe: the last byte is below 256, the history's index
        // below 4 × 256.
        let first = unsafe fixed
        let second = unsafe byLastByte + state.lastByte &* 4
        let third = unsafe byHistory + ((state.lengthHistory & 3) &* 256 &+ state.valueHistory) &* 4
        let symbol = try unsafe Self.decodeSymbol(&coder, first, second, third, staging)
        unsafe Self.count(symbol, first, limit: parameters.limits.0, roundingUp: true)
        unsafe Self.count(symbol, second, limit: parameters.limits.1, roundingUp: false)
        unsafe Self.count(symbol, third, limit: parameters.limits.2, roundingUp: false)
        var value = symbol
        if symbol == 3 {
            var bits = 0
            while bits < 6 {
                // Unsafe: the length weights. Safe: `bits` is below 6, the last length below 7.
                let bit = try unsafe Self.bit(
                    &coder, byteLength + bits, shift: parameters.byteShifts.0,
                    byteLength2 + (state.lastBits &* 8 &+ bits), shift: parameters.byteShifts.1, staging
                )
                if bit == 0 { break }
                bits &+= 1
            }
            value = 1
            for _ in 0...bits {
                // Unsafe: a bit's weight. Safe: `value` is below 2^(bits + 1), at most 128.
                let bit = try unsafe Self.bit(&coder, byteBits + (bits &* 128 &+ value), shift: parameters.byteShifts.2, staging)
                value = value &<< 1 | Int(bit)
            }
            value &+= 1
            state.lastBits = bits
        }
        let index = (value &+ 1) & 0xFF
        let byte: Int = if parameters.ranking {
            unsafe Self.rank(index: index, runs: state.runs, base)
        } else {
            Int(unsafe BZip2Stream.moveToFront(&front, list, index: index))
        }
        state.runs &+= 1
        let short = min(value, 3)
        var bits = 0
        while true {
            // Unsafe: the length weights. Safe: `short` is below 4, the length history below 16, `bits` below 24,
            // the byte below 256.
            let bit = try unsafe Self.bit(
                &coder, countLength + ((short &* 16 &+ state.lengthHistory) &* 24 &+ bits), shift: parameters.countShifts.0,
                countLength2 + (byte &* 24 &+ bits), shift: parameters.countShifts.1, staging
            )
            if bit == 0 { break }
            bits &+= 1
            guard bits < 24 else { throw .invalidValue }
        }
        var count = 1
        for place in 0..<bits {
            // Unsafe: a bit's weight. Safe: `bits` and `place` are below 24.
            let bit = try unsafe Self.bit(&coder, countBits + (bits &* 24 &+ place), shift: parameters.countShifts.2, staging)
            count = count &<< 1 | Int(bit)
        }
        guard count <= blockSize &- state.count else { throw .invalidValue }
        // Unsafe: the run's bytes. Safe: `count` fits what's left of the block.
        unsafe (block + state.count).initialize(repeating: UInt8(truncatingIfNeeded: byte), count: count)
        state.count &+= count
        state.valueHistory = (state.valueHistory &<< 2 | short) & 0xFF
        state.lengthHistory = state.lengthHistory &<< 1 & 0x0E | (bits > 1 ? 1 : 0)
        state.lastByte = byte
    }

    /// Decodes a symbol of 4 from three frequency tables summed.
    @unsafe @inline(__always)
    static func decodeSymbol(
        _ coder: inout Coder, _ first: UnsafePointer<UInt32>, _ second: UnsafePointer<UInt32>, _ third: UnsafePointer<UInt32>,
        _ staging: UnsafePointer<UInt8>
    ) throws(BytesError) -> Int {
        // Unsafe: 4 frequencies of each table. Safe: the caller's tables hold 4.
        let sum = unsafe SIMD4<UInt32>(first[0], first[1], first[2], first[3])
            &+ SIMD4<UInt32>(second[0], second[1], second[2], second[3])
            &+ SIMD4<UInt32>(third[0], third[1], third[2], third[3])
        let total = sum[0] &+ sum[1] &+ sum[2] &+ sum[3]
        guard total != 0 else { throw .invalidValue }
        let scale = coder.range / total
        guard scale != 0 else { throw .invalidValue }
        // The symbol's cumulative frequency is the largest at or below `code / scale`: compared as products, which
        // stay below the range.
        var symbol = 0
        var cumulative: UInt32 = 0
        while symbol < 3 && coder.code >= scale &* (cumulative &+ sum[symbol]) {
            cumulative &+= sum[symbol]
            symbol &+= 1
        }
        coder.code &-= scale &* cumulative
        coder.range = scale &* sum[symbol]
        try unsafe normalize(&coder, staging)
        return symbol
    }

    /// Counts `symbol` in a table: 2 more, then halved (rounding up or down) if its total passed `limit`.
    @unsafe @inline(__always)
    static func count(_ symbol: Int, _ table: UnsafeMutablePointer<UInt32>, limit: UInt32, roundingUp: Bool) {
        // Unsafe: the table's 4 entries. Safe: `symbol` is below 4.
        unsafe table[symbol] &+= 2
        let total = unsafe table[0] &+ table[1] &+ table[2] &+ table[3]
        guard total > limit else { return }
        let round: UInt32 = roundingUp ? 1 : 0
        for index in 0..<4 {
            unsafe table[index] = (table[index] &+ round) &>> 1
        }
    }

    /// The ranking move-to-front: the byte at `index` of a list ordered by score, moved to the front with its score up
    /// by 2^14; then the bytes of the runs 1, 2, 4, … 2048 back lose part of theirs (the same 2^14 in all, so a run's
    /// gain is gone 2048 runs later) and move back past higher scores.
    ///
    /// - Returns: The byte.
    @unsafe
    static func rank(index: Int, runs: Int, _ base: UnsafeMutableRawPointer) -> Int {
        let order = unsafe (base + Layout.order).assumingMemoryBound(to: UInt32.self)
        let places = unsafe (base + Layout.places).assumingMemoryBound(to: UInt32.self)
        let scores = unsafe (base + Layout.scores).assumingMemoryBound(to: UInt32.self)
        let history = unsafe (base + Layout.history).assumingMemoryBound(to: UInt8.self)
        // Unsafe: the lists' entries, all indexed by bytes or places below 256. Safe: 256 of each in the layout.
        let byte = Int(unsafe order[index] & 0xFF)
        unsafe history[runs & 4095] = UInt8(truncatingIfNeeded: byte)
        unsafe scores[byte] &+= 0x4000
        var place = Int(unsafe places[byte])
        while place > 0 {
            let before = unsafe order[place &- 1]
            unsafe order[place] = before
            unsafe places[Int(before & 0xFF)] = UInt32(place)
            place &-= 1
        }
        unsafe order[0] = UInt32(byte)
        unsafe places[byte] = 0
        for step in 0..<12 {
            let distance = 1 &<< step
            guard distance <= runs else { break }
            let earlier = Int(unsafe history[(runs &- distance) & 4095])
            unsafe scores[earlier] &-= step == 0 ? 0x3801 : 0x800 &>> UInt32(step)
            guard earlier != byte else { continue }
            var at = Int(unsafe places[earlier])
            let score = unsafe scores[earlier]
            while at < 255, unsafe scores[Int(order[at &+ 1] & 0xFF)] > score {
                let next = unsafe order[at &+ 1]
                unsafe order[at] = next
                unsafe places[Int(next & 0xFF)] = UInt32(at)
                at &+= 1
            }
            unsafe order[at] = UInt32(earlier)
            unsafe places[earlier] = UInt32(at)
        }
        return byte
    }

    // MARK: Output

    /// The block is decoded: link it (BWT) or build ST4's links, and start its walk.
    ///
    /// - Throws: ``BytesError/invalidValue`` for an ST4 origin that leads outside the block.
    mutating func startOutput() throws(BytesError) {
        walked = 0
        if parameters.st4 {
            st4Memory.reserve(65536 &* 4 &+ blockSize / 8 &+ 16, zeroed: false)
            st4 = unsafe Self.linkST4(
                transform.block, count: blockSize, links: transform.links, pairs: st4Memory.base!,
                counts: workspace.pointer(Layout.counts, as: UInt32.self),
                counts2: workspace.pointer(Layout.counts2, as: UInt32.self),
                seen: workspace.pointer(Layout.seen, as: Int32.self), origin: origin
            )
        } else {
            transform.link(count: blockSize)
            row = origin
        }
        phase = .output
    }

    /// Copies a stored block's bytes (at most `room`, and none past the stated size) from the staged input.
    ///
    /// - Returns: The bytes copied.
    @unsafe
    mutating func copyStored(into output: UnsafeMutablePointer<UInt8>, room: Int) -> Int {
        var count = min(room, blockSize &- walked, max(0, staging.count &- staging.position))
        if let decodedSize { count = min(count, decodedSize &- produced) }
        // Unsafe: a copy from the staged input. Safe: `count` bytes are staged past the position and fit the room.
        unsafe output.update(from: staging.base + staging.position, count: count)
        staging.position &+= count
        walked &+= count
        produced &+= count
        if let decodedSize, produced == decodedSize {
            phase = .finished
        } else if walked == blockSize {
            phase = .header
        }
        return count
    }

    /// Writes the block's next bytes (at most `room`, and none past the stated size), then, at the block's end, moves
    /// on to the next header.
    ///
    /// - Returns: The bytes written.
    /// - Throws: ``BytesError/invalidValue`` for an ST4 walk that leaves the block.
    @unsafe
    mutating func deliver(into output: UnsafeMutablePointer<UInt8>, room: Int) throws(BytesError) -> Int {
        var count = min(room, blockSize &- walked)
        if let decodedSize { count = min(count, decodedSize &- produced) }
        if parameters.st4 {
            try unsafe Self.walkST4(&st4, transform.links, blockSize: blockSize, output: output, count: count)
        } else {
            let links = unsafe UnsafePointer(transform.links)
            var row = row
            for index in 0..<count {
                // Unsafe: a link and an output store. Safe: rows are positions below the block's size; `index` is
                // below the room.
                unsafe output[index] = InverseBWT.next(links, row: &row)
            }
            self.row = row
        }
        walked &+= count
        produced &+= count
        if let decodedSize, produced == decodedSize {
            phase = .finished
        } else if walked == blockSize {
            phase = .header
        }
        return count
    }

    // MARK: ST4

    /// Builds ST4's links for the last column `block` (`count` bytes): each position's entry is its byte (top 8 bits)
    /// and either the next position in its context (bit 23 clear) or, flagged, an earlier entry of its context's run
    /// whose position counts up as it's used.
    ///
    /// - Returns: The walk's start.
    /// - Throws: Nothing; an origin outside the block is checked by the walk.
    @unsafe
    static func linkST4(
        _ block: UnsafeMutablePointer<UInt8>, count: Int, links: UnsafeMutablePointer<UInt32>, pairs: UnsafeMutableRawPointer,
        counts: UnsafeMutablePointer<UInt32>, counts2: UnsafeMutablePointer<UInt32>, seen: UnsafeMutablePointer<Int32>, origin: Int
    ) -> ST4Walk {
        // Unsafe: every access below is to the block and links (`count` each, positions below `count`), the pair
        // counts (65536, indexed by two bytes), the bit vector (`count / 8 + 1` bytes after them), and 256-entry
        // tables indexed by bytes. Safe: positions come from counts that sum to `count`.
        let pairCounts = unsafe pairs.assumingMemoryBound(to: UInt32.self)
        let bits = unsafe (pairs + 65536 * 4).assumingMemoryBound(to: UInt8.self)
        unsafe counts.initialize(repeating: 0, count: 256)
        unsafe pairCounts.initialize(repeating: 0, count: 65536)
        for index in 0..<count {
            unsafe counts[Int(block[index])] &+= 1
        }
        var total = 0
        for byte in 0..<256 {
            let byteCount = Int(unsafe counts[byte])
            unsafe counts[byte] = UInt32(total)
            for offset in 0..<byteCount {
                unsafe pairCounts[Int(block[total &+ offset]) &<< 8 | byte] &+= 1
            }
            total &+= byteCount
        }
        unsafe bits.initialize(repeating: 0, count: count / 8 &+ 1)
        unsafe seen.initialize(repeating: -1, count: 256)
        unsafe counts2.update(from: counts, count: 256)
        total = 0
        for pair in 0..<65536 {
            let pairCount = Int(unsafe pairCounts[pair])
            for offset in 0..<pairCount {
                let byte = Int(unsafe block[total &+ offset])
                if unsafe seen[byte] != Int32(truncatingIfNeeded: total) {
                    unsafe seen[byte] = Int32(truncatingIfNeeded: total)
                    let position = Int(unsafe counts[byte])
                    unsafe bits[position &>> 3] |= 1 &<< UInt8(position & 7)
                }
                unsafe counts[byte] &+= 1
            }
            total &+= pairCount
        }
        unsafe seen.initialize(repeating: 0, count: 256)
        var start = 0
        for index in 0..<count {
            if unsafe bits[index &>> 3] & 1 &<< UInt8(index & 7) != 0 { start = index }
            let byte = Int(unsafe block[index])
            var link: UInt32
            if start < Int(unsafe seen[byte]) {
                link = UInt32(truncatingIfNeeded: unsafe seen[byte] &- 1) | 0x80_0000
            } else {
                link = unsafe counts2[byte]
                unsafe seen[byte] = Int32(truncatingIfNeeded: index &+ 1)
            }
            unsafe counts2[byte] &+= 1
            unsafe links[index] = link | UInt32(byte) &<< 24
        }
        let value = origin < count ? unsafe links[origin] : 0
        return ST4Walk(index: origin, value: value)
    }

    /// Follows ST4's links for `count` bytes.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a link outside the block.
    @unsafe
    static func walkST4(
        _ walk: inout ST4Walk, _ links: UnsafeMutablePointer<UInt32>, blockSize: Int, output: UnsafeMutablePointer<UInt8>, count: Int
    ) throws(BytesError) {
        var index = walk.index
        var value = walk.value
        defer {
            walk.index = index
            walk.value = value
        }
        for offset in 0..<count {
            // Unsafe: link loads and updates, and an output store. Safe: every index is checked against the block's
            // size first; `offset` is below the room.
            if value & 0x80_0000 != 0 {
                let target = Int(value & 0x7F_FFFF)
                guard target < blockSize else { throw .invalidValue }
                index = Int(unsafe links[target] & 0x7F_FFFF)
                unsafe links[target] &+= 1
            } else {
                guard index < blockSize else { throw .invalidValue }
                unsafe links[index] &+= 1
                index = Int(value & 0x7F_FFFF)
            }
            guard index < blockSize else { throw .invalidValue }
            value = unsafe links[index]
            unsafe output[offset] = UInt8(truncatingIfNeeded: value &>> 24)
        }
    }
}

extension StuffItIronDecoder: @unchecked Sendable {}

extension StuffItIronDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream, or one needing more memory than allowed.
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

extension StuffItIronDecoder: ResettableByteTransform {}
