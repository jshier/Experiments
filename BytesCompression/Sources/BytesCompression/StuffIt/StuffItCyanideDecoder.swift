public import Bytes

// StuffIt X's compression 1 ("Cyanide"): a block sorter. A stream is a byte the readers skip, then blocks, each a
// marker (0x77; 0xFF ends the stream), its size and the transform's origin (32 bits each, big-endian), and the number of
// move-to-front indices above 2 its coder may name (8 bits); then a carry-less range coder (Subbotin's: 32 bits, low and
// range, renormalized a byte at a time to keep the range at 2^16 or more) codes the block's indices:
//
// - A ternary symbol from one of 14 frequency triples picked by the last three ternary symbols: 0 and 1 are the
//   indices 0 and 1; 2 means a larger index: a high bit (a model of up to 9 symbols, coded twice: updated with limits
//   of 256 and 65536) gives 2 (high bit 0) or, with low bits from the high bit's model, 2^h + 1 + low bits.
// - The triples' frequencies grow by 2 per symbol and halve past 4096 (in a run of zeros) or 128; a zero ending a run
//   of non-zeros in the first triple starts one: halved, plus 3.
// - The models keep frequencies in ascending order with a symbol map, the counted symbol swapped to the last place
//   of its frequency (`BumpFrequencyInModel`), halved (rounding up) when their total reaches a limit.
//
// The indices are a move-to-front variant (M1FF2: index 1 moves to the front only two or more symbols after the last
// index 0; larger indices move to place 1), giving the BWT's last column; the inverse BWT (``InverseBWT``) gives the
// block's bytes. Written from the format as XADMaster 1.10.8's `XADStuffItXCyanideHandle.m` reads it (format knowledge;
// the code is this module's own), checked against the streams' CRC-32s.

/// StuffIt X's compression 1 decoder ("Cyanide"), for one data stream at a time.
///
/// Start each stream with ``reset(decodedSize:)``, then push its bytes (its blocks' contents, in order, without the
/// container's P2 sizes) through ``transform(_:into:flush:)``.
///
/// The stream ends itself (its end marker); with a size, output stops there, as StuffIt X's readers stop. A stream
/// ending first finishes short, for the container to judge. The container checks its CRC-32.
///
/// **Memory.** About 90 KiB at creation (65 KiB of staged input, the models and their checkpoint); a stream's block
/// (5 bytes per byte of its size, up to 80 MiB for 2^24) when the first stream needing it starts, kept for later
/// streams. Decoding allocates nothing else.
public struct StuffItCyanideDecoder: ~Copyable {
    // MARK: Layout

    /// The models: 0–7 the low bits' (after high bits 1–8), 8 the high bit's; each up to 256 symbols.
    static var modelCount: Int { 9 }

    enum Layout {
        /// 9 models' frequencies (`UInt32`, 256 each), symbol maps (`UInt8`, 256 each), totals and sizes (`UInt32`).
        static let frequencies = 0
        static let maps = frequencies + 9 * 256 * 4
        static let totals = maps + 9 * 256
        static let sizes = totals + 64
        /// 14 frequency triples (`UInt32`).
        static let triples = sizes + 64
        /// The move-to-front list after its first byte (255 bytes; 256 and 16 of slack for 16-byte moves).
        static let list = (triples + 14 * 3 * 4 + 63) & ~63
        static let size = list + 256 + 32
    }

    /// Where the stream is.
    enum Phase: UInt8 {
        /// The byte before the first block.
        case start
        /// A block's header, or the end marker.
        case header
        /// A block's indices.
        case symbols
        /// A block's bytes going out.
        case output
        /// The stream has ended.
        case finished
    }

    /// The range decoder: Subbotin's carry-less coder, low and range, renormalized to keep the range at 2^16 or more.
    struct Coder {
        var low: UInt32 = 0
        var code: UInt32 = 0
        var range: UInt32 = .max
        /// The next byte in the staged input.
        var position = 0
    }

    /// A block's indices so far: the ternary symbols' context and run flag, and the move-to-front state (the list's
    /// first byte, and symbols since the last index 0).
    struct Indices {
        var count = 0
        var context = 0
        var zeroRun = true
        var head: UInt8 = 0
        var sinceZero = 1
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    /// The workspace as before symbols decoded on trial.
    let checkpoint = CodecWorkspace(byteCount: Layout.size, zeroed: false)
    var staging = StuffItXStaging()
    var transform: InverseBWT
    var coder = Coder()
    var phase = Phase.start
    var blockSize = 0
    var origin = 0
    var indices = Indices()
    /// The walk: the inverse BWT's row, and the bytes walked.
    var row = 0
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

    /// Creates a decoder, allocating its fixed memory (about 90 KiB); a stream's block memory comes when it starts.
    ///
    /// - Parameter maximumBlockSize: The largest block allowed: 2^24 (80 MiB of memory) by default, the most this
    ///   decoder takes (the format's sizes are 32-bit).
    /// - Precondition: `maximumBlockSize` isn't negative.
    public init(maximumBlockSize: Int = 1 << 24) {
        precondition(maximumBlockSize >= 0, "A negative block limit")
        transform = InverseBWT(maximumBlockSize: min(maximumBlockSize, InverseBWT.largestBlock))
    }

    /// Starts a new stream of `decodedSize` bytes, or of unknown size (ended by its end marker).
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
        coder = Coder()
        phase = decodedSize == 0 ? .finished : .start
        blockSize = 0
        origin = 0
        indices = Indices()
        row = 0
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
                    written &+= unsafe deliver(into: out.assumingMemoryBound(to: UInt8.self) + written, room: capacity &- written)
                    if phase == .output { return (.needsOutput, written) }
                    continue
                }
                if phase == .finished {
                    isFinished = true
                    return (.finished, written)
                }
                consumed &+= staging.stage(input.extracting(droppingFirst: consumed))
                staging.ended = inputEnded && consumed == input.byteCount
                if try !advance() {
                    if consumed < input.byteCount { continue }
                    if staging.ended { throw .insufficientData }
                    return (.needsInput, written)
                }
            }
        }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes steps until a block's bytes are ready to go out or the stream ends (`true`), or a step needs input not
    /// yet staged (`false`, everything as before that step).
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
                        _ = staging.byte()
                        try staging.checkEnd()
                        phase = .header
                    } else {
                        try readHeader()
                    }
                } catch {
                    // A header past what's staged: again with more input.
                    guard staging.overran, !staging.ended else { throw error }
                    staging.restore(mark)
                    return false
                }
            case .symbols:
                guard try decodeSymbols() else { return false }
                // An empty block ends the stream, as XADMaster's block stream ends at a length of 0.
                if blockSize == 0 {
                    phase = .finished
                    return true
                }
                transform.link(count: blockSize)
                row = origin
                walked = 0
                phase = .output
                return true
            case .output, .finished:
                return true
            }
        }
    }

    /// A block's header (then its coder's first 4 bytes), or the end marker.
    mutating func readHeader() throws(BytesError) {
        let marker = staging.byte()
        if marker == 0xFF {
            try staging.checkEnd()
            phase = .finished
            return
        }
        guard marker == 0x77 else { throw .invalidValue }
        let size = Int(staging.bigEndian32())
        let origin = Int(staging.bigEndian32())
        let symbolCount = Int(staging.byte())
        try staging.checkEnd()
        guard size == 0 || origin < size else { throw .invalidValue }
        // At least 1: an empty block still needs the memory its pointers come from.
        try transform.reserve(blockSize: max(size, 1))
        blockSize = size
        self.origin = origin
        coder = Coder()
        coder.code = staging.bigEndian32()
        try staging.checkEnd()
        resetModels(symbolCount: symbolCount)
        indices = Indices()
        phase = .symbols
    }

    /// The models for a block whose indices above 2 number `symbolCount`: the low bits' of 2, 4, 8, … symbols (the
    /// last taking what's left once less than 3 times the next power remains), the high bit's of one per low-bit model
    /// and one more; the triples zero; the move-to-front list in order.
    mutating func resetModels(symbolCount: Int) {
        var remaining = symbolCount
        var shift = 1
        while remaining > 0 {
            let size = remaining < 3 &<< shift ? remaining : 1 &<< shift
            initializeModel(shift &- 1, size: size)
            remaining &-= size
            shift &+= 1
        }
        initializeModel(8, size: shift)
        let triples = unsafe workspace.pointer(Layout.triples, as: UInt32.self)
        // Unsafe: zeroing the triples. Safe: 14 × 3 of them in the layout.
        unsafe triples.initialize(repeating: 0, count: 14 * 3)
        let list = unsafe workspace.pointer(Layout.list, as: UInt8.self)
        for index in 0..<256 {
            // Unsafe: the list's bytes. Safe: 256 of them in the layout.
            unsafe list[index] = UInt8(truncatingIfNeeded: index &+ 1)
        }
    }

    /// A model of `size` symbols: frequencies 1, the map reversed.
    mutating func initializeModel(_ model: Int, size: Int) {
        let frequencies = unsafe workspace.pointer(Layout.frequencies, as: UInt32.self) + model &* 256
        let map = unsafe workspace.pointer(Layout.maps, as: UInt8.self) + model &* 256
        for index in 0..<size {
            // Unsafe: the model's entries. Safe: `size` is at most 256 (a block's 255 indices above 2 at most).
            unsafe frequencies[index] = 1
            unsafe map[index] = UInt8(truncatingIfNeeded: size &- 1 &- index)
        }
        // Unsafe: the model's total and size. Safe: model 0–8 of 16 slots.
        unsafe workspace.pointer(Layout.totals, as: UInt32.self)[model] = UInt32(size)
        unsafe workspace.pointer(Layout.sizes, as: UInt32.self)[model] = UInt32(size)
    }

    // MARK: The range coder

    /// Renormalizes: a byte in while the range's top byte and the low's agree, or the range is below 2^16 (then cut
    /// to the low's next multiple of 2^16).
    ///
    /// - Throws: ``BytesError/invalidValue`` for a range of 0 or a renormalization past 8 bytes (corrupt input).
    @unsafe @inline(__always)
    static func normalize(_ coder: inout Coder, _ staging: UnsafePointer<UInt8>) throws(BytesError) {
        var steps = 0
        while true {
            if coder.low ^ (coder.low &+ coder.range) >= 1 << 24 {
                if coder.range >= 1 << 16 { return }
                coder.range = (0 &- coder.low) & 0xFFFF
            }
            guard coder.range != 0, steps < 8 else { throw .invalidValue }
            // Unsafe: a staged byte or the zeros after. Safe: a step reads within the staging's slack.
            coder.code = coder.code &<< 8 | UInt32(unsafe staging[coder.position])
            coder.position &+= 1
            coder.range &<<= 8
            coder.low &<<= 8
            steps &+= 1
        }
    }

    /// Decodes a symbol of a model (`count` frequencies, ascending, their sum `total`): its index.
    @unsafe @inline(__always)
    static func decodeIndex(
        _ coder: inout Coder, _ frequencies: UnsafePointer<UInt32>, total: UInt32, count: Int, _ staging: UnsafePointer<UInt8>
    ) throws(BytesError) -> Int {
        let scale = coder.range / total
        guard scale != 0 else { throw .invalidValue }
        let target = (coder.code &- coder.low) / scale
        // The last symbol whose cumulative frequency is at most the target (the last takes the range's remainder
        // too): found from the top, where the frequencies, kept in ascending order, are largest.
        var index = count &- 1
        // Unsafe: frequency loads. Safe: `index` stays within the model's count.
        var cumulative = unsafe total &- frequencies[index]
        while index > 0 && cumulative > target {
            index &-= 1
            cumulative &-= unsafe frequencies[index]
        }
        coder.low &+= scale &* cumulative
        // Unsafe: the symbol's frequency. Safe: `index` is below the model's count.
        coder.range = unsafe scale &* frequencies[index]
        try unsafe normalize(&coder, staging)
        return index
    }

    /// Counts the symbol at `index` of a model: halved first (rounding up) if the total has reached `limit`; then the
    /// last symbol with its frequency takes its place in the map, and that frequency grows by 1.
    ///
    /// - Returns: The index counted.
    @unsafe @inline(__always)
    static func bump(
        _ frequencies: UnsafeMutablePointer<UInt32>, _ map: UnsafeMutablePointer<UInt8>, _ total: UnsafeMutablePointer<UInt32>,
        count: Int, index: Int, limit: UInt32
    ) -> Int {
        if unsafe total.pointee >= limit {
            unsafe total.pointee = halve(frequencies, count: count)
        }
        // Unsafe: the model's entries. Safe: `index` and `last` are below its count.
        let frequency = unsafe frequencies[index]
        var last = index
        while unsafe last &+ 1 < count && frequencies[last &+ 1] == frequency {
            last &+= 1
        }
        if last != index {
            unsafe swap(&map[index], &map[last])
        }
        unsafe frequencies[last] = frequency &+ 1
        unsafe total.pointee &+= 1
        return last
    }

    /// Halves a model's frequencies, rounding up: the new total.
    @unsafe @inline(never)
    static func halve(_ frequencies: UnsafeMutablePointer<UInt32>, count: Int) -> UInt32 {
        var total: UInt32 = 0
        for index in 0..<count {
            // Unsafe: a frequency's update. Safe: `index` is below the model's count.
            let frequency = (unsafe frequencies[index] &+ 1) &>> 1
            unsafe frequencies[index] = frequency
            total &+= frequency
        }
        return total
    }

    /// The triple for a context (the last three ternary symbols, base 3, the oldest most significant): 27 groups of 4
    /// bits in two constants.
    @inline(__always)
    static func group(_ context: Int) -> Int {
        // 0,1,2,3,4,5,6,7,8,3,9,10,3,4,5,11 | 11,8,6,2,5,6,7,8,12,12,13
        let low: UInt64 = 0xB543_A938_7654_3210
        let high: UInt64 = 0xD_CC87_6526_8B
        return context < 16
            ? Int(truncatingIfNeeded: low &>> UInt64(truncatingIfNeeded: context &<< 2) & 15)
            : Int(truncatingIfNeeded: high &>> UInt64(truncatingIfNeeded: (context &- 16) &<< 2) & 15)
    }

    // MARK: Indices

    /// The memory a symbol's decoding uses.
    @unsafe
    struct Tables {
        let staging: UnsafePointer<UInt8>
        let frequencies: UnsafeMutablePointer<UInt32>
        let maps: UnsafeMutablePointer<UInt8>
        let totals: UnsafeMutablePointer<UInt32>
        let sizes: UnsafeMutablePointer<UInt32>
        let triples: UnsafeMutablePointer<UInt32>
        let list: UnsafeMutableRawPointer
        let block: UnsafeMutablePointer<UInt8>
        let highSize: Int
    }

    /// Decodes the block's indices into its bytes (the move-to-front list applied), until its size (`true`) or a
    /// symbol needs input not yet staged (`false`, the state as after the symbols before it).
    ///
    /// Symbols that can't run out (``StuffItXStaging/lookahead`` bytes staged) are decoded directly; near the staged
    /// input's end, before it's all given, they're decoded on trial: from a checkpoint of the models, and if one
    /// reads past what's staged, the checkpoint is restored and the symbols before it decoded again.
    ///
    /// - Throws: ``BytesError/invalidValue`` for corrupt input; ``BytesError/insufficientData`` for a symbol past the
    ///   input's end.
    mutating func decodeSymbols() throws(BytesError) -> Bool {
        let tables = unsafe Tables(
            staging: UnsafePointer(staging.base),
            frequencies: workspace.pointer(Layout.frequencies, as: UInt32.self),
            maps: workspace.pointer(Layout.maps, as: UInt8.self),
            totals: workspace.pointer(Layout.totals, as: UInt32.self),
            sizes: workspace.pointer(Layout.sizes, as: UInt32.self),
            triples: workspace.pointer(Layout.triples, as: UInt32.self),
            list: workspace.pointer(Layout.list),
            block: transform.block,
            highSize: Int(workspace.pointer(Layout.sizes, as: UInt32.self)[8])
        )
        let stagedCount = staging.count
        let blockSize = blockSize
        // The coder reads from the staging's position (which moves when the staging compacts) and leaves it after
        // its bytes.
        var coder = coder
        coder.position = staging.position
        var state = indices
        // The list's first 16 bytes after its head in a register (`BZip2Stream.moveToFront`'s layout).
        var front = unsafe tables.list.loadUnaligned(as: SIMD16<UInt8>.self)
        defer {
            self.coder = coder
            staging.position = coder.position
            indices = state
            unsafe tables.list.storeBytes(of: front, as: SIMD16<UInt8>.self)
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
        // On trial, from a checkpoint.
        unsafe tables.list.storeBytes(of: front, as: SIMD16<UInt8>.self)
        // Unsafe: copying the workspace. Safe: both are `Layout.size` bytes.
        unsafe checkpoint.base.copyMemory(from: workspace.base, byteCount: Layout.size)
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
                // Unsafe: restoring the workspace. Safe: as the copy above.
                unsafe workspace.base.copyMemory(from: checkpoint.base, byteCount: Layout.size)
                (coder, state) = (startCoder, startState)
                front = unsafe tables.list.loadUnaligned(as: SIMD16<UInt8>.self)
                for _ in 0..<decoded {
                    try unsafe Self.step(&coder, &state, &front, tables)
                }
                return false
            }
            decoded &+= 1
        }
        return true
    }

    /// Decodes a symbol: its ternary symbol, its index, its byte.
    ///
    /// - Throws: ``BytesError/invalidValue`` for corrupt input.
    @unsafe @inline(__always)
    static func step(_ coder: inout Coder, _ state: inout Indices, _ front: inout SIMD16<UInt8>, _ tables: Tables) throws(BytesError) {
        let (staging, frequencies, maps, totals, sizes, triples, list, highSize) = unsafe (
            tables.staging, tables.frequencies, tables.maps, tables.totals, tables.sizes, tables.triples, tables.list,
            tables.highSize
        )
        // The ternary symbol: the triple's frequencies (plus 1) in ascending order, `meanings` their symbols.
        let group = Self.group(state.context)
        // Unsafe: the context's triple. Safe: groups are below 14.
        let triple = unsafe triples + group &* 3
        let (a, b, c) = unsafe (triple[0], triple[1], triple[2])
        let meanings: (Int, Int, Int) = if a < b {
            a < c ? (b < c ? (0, 1, 2) : (0, 2, 1)) : (2, 0, 1)
        } else {
            b < c ? (c < a ? (1, 2, 0) : (1, 0, 2)) : (2, 1, 0)
        }
        let f0 = unsafe triple[meanings.0] &+ 1
        let f1 = unsafe triple[meanings.1] &+ 1
        let f2 = unsafe triple[meanings.2] &+ 1
        let total = f0 &+ f1 &+ f2
        let scale = coder.range / total
        guard scale != 0 else { throw .invalidValue }
        let offset = coder.code &- coder.low
        let ternary: Int
        if offset < scale &* f0 {
            ternary = meanings.0
            coder.range = scale &* f0
        } else if offset < scale &* (f0 &+ f1) {
            ternary = meanings.1
            coder.low &+= scale &* f0
            coder.range = scale &* f1
        } else {
            ternary = meanings.2
            coder.low &+= scale &* (f0 &+ f1)
            coder.range = scale &* f2
        }
        try unsafe Self.normalize(&coder, staging)
        var value = ternary
        if ternary == 0 && !state.zeroRun && group == 0 {
            state.zeroRun = true
            unsafe triple[0] = triple[0] &>> 1 &+ 3
            unsafe triple[1] &>>= 1
            unsafe triple[2] &>>= 1
        } else {
            if ternary != 0 { state.zeroRun = false }
            if total > (state.zeroRun ? 4096 : 128) {
                unsafe triple[0] &>>= 1
                unsafe triple[1] &>>= 1
                unsafe triple[2] &>>= 1
            }
            unsafe triple[ternary] &+= 2
            if ternary == 2 {
                value = try unsafe Self.decodeLarge(
                    &coder, frequencies, maps, totals, sizes, highSize: highSize, staging
                )
            }
        }
        state.context = state.context % 9 &* 3 &+ ternary
        // M1FF2: index 0 is the head; 1 the list's first (moved to the front only 2 or more symbols after an
        // index 0); larger ones move to the list's front, after the head.
        let byte: UInt8
        if value == 0 {
            byte = state.head
            state.sinceZero = 0
        } else if value == 1 {
            byte = front[0]
            if state.sinceZero >= 2 {
                front[0] = state.head
                state.head = byte
            }
        } else {
            byte = unsafe BZip2Stream.moveToFront(&front, list, index: value &- 1)
        }
        state.sinceZero &+= 1
        // Unsafe: a block store. Safe: `count` is below the block's size.
        unsafe tables.block[state.count] = byte
        state.count &+= 1
    }

    /// An index above 1: the high bit (2 for 0), then the low bits from its model.
    ///
    /// - Throws: ``BytesError/invalidValue`` for an index past 255 (a model larger than the indices need).
    @unsafe @inline(__always)
    static func decodeLarge(
        _ coder: inout Coder, _ frequencies: UnsafeMutablePointer<UInt32>, _ maps: UnsafeMutablePointer<UInt8>,
        _ totals: UnsafeMutablePointer<UInt32>, _ sizes: UnsafeMutablePointer<UInt32>, highSize: Int,
        _ staging: UnsafePointer<UInt8>
    ) throws(BytesError) -> Int {
        // Unsafe: model 8's entries. Safe: the layout's last model; `index` is below its size.
        let high = unsafe frequencies + 8 &* 256
        let highMap = unsafe maps + 8 &* 256
        let index = try unsafe decodeIndex(&coder, high, total: totals[8], count: highSize, staging)
        let highBit = Int(unsafe highMap[index])
        let moved = unsafe bump(high, highMap, totals + 8, count: highSize, index: index, limit: 0x100)
        _ = unsafe bump(high, highMap, totals + 8, count: highSize, index: moved, limit: 0x10000)
        if highBit == 0 { return 2 }
        // Unsafe: model `highBit - 1`'s entries. Safe: the high bit is below the high model's size, which is one more
        // than the low-bit models made.
        let model = highBit &- 1
        let low = unsafe frequencies + model &* 256
        let lowMap = unsafe maps + model &* 256
        let size = Int(unsafe sizes[model])
        let lowIndex = try unsafe decodeIndex(&coder, low, total: totals[model], count: size, staging)
        let lowBits = Int(unsafe lowMap[lowIndex])
        _ = unsafe bump(low, lowMap, totals + model, count: size, index: lowIndex, limit: UInt32(min(size &* 128, 0x4000)))
        let value = 1 &<< highBit &+ lowBits &+ 1
        guard value <= 255 else { throw .invalidValue }
        return value
    }

    // MARK: Output

    /// Writes the block's next bytes (at most `room`, and none past the stated size), then, at the block's end, moves
    /// on to the next header.
    ///
    /// - Returns: The bytes written.
    @unsafe
    mutating func deliver(into output: UnsafeMutablePointer<UInt8>, room: Int) -> Int {
        var count = min(room, blockSize &- walked)
        if let decodedSize { count = min(count, decodedSize &- produced) }
        let links = unsafe UnsafePointer(transform.links)
        var row = row
        for index in 0..<count {
            // Unsafe: a link and an output store. Safe: rows are positions below the block's size; `index` is below
            // the room.
            unsafe output[index] = InverseBWT.next(links, row: &row)
        }
        self.row = row
        walked &+= count
        produced &+= count
        if let decodedSize, produced == decodedSize {
            phase = .finished
        } else if walked == blockSize {
            phase = .header
        }
        return count
    }
}

extension StuffItCyanideDecoder: @unchecked Sendable {}

extension StuffItCyanideDecoder: ByteTransform {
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

extension StuffItCyanideDecoder: ResettableByteTransform {}
