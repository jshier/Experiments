public import Bytes

// StuffIt's method 15 ("Arsenic", StuffIt 5's best compression): a block sorter. An adaptive arithmetic coder
// (26 bits, renormalized a bit at a time, most significant bit first) with 9 frequency models codes everything:
//
// - The stream: "As" (8 bits each, least significant first, from the 2-symbol model), the block size's exponent less
//   9 (4 bits: 2^9 through 2^24), and an end flag (1: no blocks).
// - Each block: a randomized flag, the transform's origin (as many bits as the size's exponent), then the
//   move-to-front indices of its bytes: a selector (11 symbols) says 0–1, a digit of a run of index 0 (bijective
//   base 2, as bzip2's RUNA and RUNB); 2, index 1; 3–9, an index from one of 7 models of 2, 4, … 128 symbols
//   (2–3, 4–7, …, 128–255); 10, the block's end. Then the selector's and index models are reset, and an end flag
//   follows; set, the CRC-32 of the whole output follows (32 bits), and the stream ends.
// - Each block's bytes are the transform's last column: the inverse BWT (``InverseBWT``) gives the text, whose bytes
//   are XORed with 1 at the positions bzip2's randomization table gives (if the block is randomized: StuffIt's own
//   table), then run-length decoded: 4 equal bytes, then a count of more.
//
// A model's frequencies start at its increment, grow by it with each symbol, and are halved (rounding up) when their
// total passes its limit. Written from the format as XADMaster 1.10.8's `XADStuffItArsenicHandle.m` reads it (format
// knowledge; the code is this module's own), checked against `unar` and the streams' CRC-32s.

/// StuffIt's method 15 decoder ("Arsenic"), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``:
///
/// ```swift
/// var decoder = StuffItArsenicDecoder()
/// decoder.reset(decodedSize: fork.size)
/// var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
/// repeat {
///     progress = try decoder.transform(packed[offset...], into: &room, flush: .finish)
///     offset += progress.consumed
///     // Write `progress.produced` bytes of `room`, then clear it.
/// } while progress.status != .finished
/// ```
///
/// The stream ends itself (its end flag), so it finishes without `.finish` once all its bits are given.
///
/// **The checksum.** The stream's CRC-32 covers its whole output and is checked when the stream ends:
/// ``BytesError/checksumMismatch`` if it differs. (StuffIt 5's CRC-16 in the fork's header isn't kept for this
/// method.)
///
/// **The stated size.** With a size, output stops there, as StuffIt's readers stop; the CRC-32 is checked only if
/// the stream ends there too. A stream ending first finishes short, for the container to judge.
///
/// **Memory.** About 67 KiB at creation (64 KiB of staged input, the models); a stream's block (5 bytes per byte of
/// its block size, up to 80 MiB for 2^24) when the first stream needing it starts, kept for later streams. Decoding
/// allocates nothing else.
public struct StuffItArsenicDecoder: ~Copyable {
    // MARK: Layout

    /// The arithmetic coder's width: the range starts at 2^25 and is renormalized to stay above 2^24.
    static var one: UInt32 { 1 << 25 }
    static var half: UInt32 { 1 << 24 }
    static var codeBits: Int { 26 }
    /// The models: 0, the initial (2 symbols); 1, the selector (11); 2–8, the move-to-front indices'.
    static var modelCount: Int { 9 }
    /// Each model's frequencies: up to 128 `UInt16`s.
    static var modelStride: Int { 256 }
    /// Input staged at once, and the slack past it the bit reader may load.
    static var stagingCapacity: Int { 1 << 16 }
    static var stagingSlack: Int { 64 }
    /// How far past its input's end a stream's last symbols may read (the coder's lookahead): zeros there.
    static var tailSlackBits: Int { 0 }

    enum Layout {
        static let staging = 0
        static let frequencies = (StuffItArsenicDecoder.stagingCapacity + StuffItArsenicDecoder.stagingSlack + 63) & ~63
        static let totals = frequencies + StuffItArsenicDecoder.modelCount * StuffItArsenicDecoder.modelStride
        static let moveToFront = (totals + 4 * StuffItArsenicDecoder.modelCount + 63) & ~63
        static let size = moveToFront + 256 + 16
    }

    /// Where the stream is.
    enum Phase: UInt8 {
        /// The coder's first 26 bits.
        case start
        /// "As".
        case signature
        /// The block size's exponent.
        case blockBits
        /// The end flag before the first block.
        case firstEnd
        /// A block's randomized flag (the move-to-front list reset).
        case randomized
        /// A block's origin.
        case origin
        /// A block's move-to-front indices.
        case symbols
        /// The end flag after a block.
        case blockEnd
        /// The CRC-32 after the last block.
        case checksum
        /// A block's bytes going out.
        case output
        /// The stream has ended.
        case finished
    }

    /// The arithmetic decoder: its range and code, and the reader in the staged input.
    struct Coder {
        var range: UInt32 = 0
        var code: UInt32 = 0
        var bits = BitRegister<MostSignificantFirst>()
    }

    /// A block's walk: the inverse BWT's row, the randomization's next position, and the run-length decoding.
    struct Walk {
        var row = 0
        /// The block's bytes walked.
        var walked = 0
        /// The next randomized position (`Int.max` if the block isn't randomized), and its table index.
        var randomPosition = Int.max
        var randomIndex = 0
        /// Equal bytes in a row (4: the next byte is a count), the last byte, and repeats of it still to write.
        var run = 0
        var last: UInt8 = 0
        var repeats = 0
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    var transform: InverseBWT
    /// Input: `stagingData` bytes at the start of the staging area.
    var stagingData = 0
    var coder = Coder()
    var phase = Phase.start
    /// A field being read a bit at a time (least significant first) from the initial model: bits so far.
    var field = 0
    var fieldBits = 0
    var blockBits = 0
    var blockSize = 0
    var endOfBlocks = false
    var expectedCRC: UInt32 = 0
    /// The block: randomized, its origin, its bytes so far.
    var randomized = false
    var origin = 0
    var blockCount = 0
    /// A selector (3–9) whose index is still to be read, or 0; a run of index 0 being read: its digits' next weight
    /// and its length so far.
    var pendingSelector = 0
    var zeroWeight = 1
    var zeroCount = 0
    var walk = Walk()
    var crc = CRC32()
    /// Bytes delivered, and the stated size.
    var produced = 0
    var decodedSize: Int?
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false
    /// A call threw: every call throws until a reset.
    var failed = false

    /// The largest block a stream may use: larger ones throw ``BytesError/limitExceeded`` before anything is
    /// allocated for them.
    public var maximumBlockSize: Int { transform.maximumBlockSize }

    /// Creates a decoder, allocating its fixed memory (about 67 KiB); a stream's block memory comes when it starts.
    ///
    /// - Parameter maximumBlockSize: The largest block allowed: 2^24 (the format's largest, 80 MiB of memory) by
    ///   default; streams declare 2^9 through 2^24.
    /// - Precondition: `maximumBlockSize` isn't negative.
    public init(maximumBlockSize: Int = 1 << 24) {
        precondition(maximumBlockSize >= 0, "A negative block limit")
        transform = InverseBWT(maximumBlockSize: min(maximumBlockSize, InverseBWT.largestBlock))
    }

    /// Starts a new stream (a fork) of `decodedSize` bytes, or of unknown size (ended by its end flag).
    ///
    /// - Parameter decodedSize: The fork's size, as its header states it; `nil` if unknown.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int?) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        stagingData = 0
        // Unsafe: zeroing the staging area's start. Safe: within it.
        unsafe workspace.pointer(Layout.staging).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        coder = Coder()
        phase = decodedSize == 0 ? .finished : .start
        field = 0
        fieldBits = 0
        endOfBlocks = false
        expectedCRC = 0
        walk = Walk()
        crc = CRC32()
        produced = 0
        isFinished = decodedSize == 0
        failed = false
        zeroCount = 0
        zeroWeight = 1
        pendingSelector = 0
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the fork's next compressed bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// A call given input or room makes progress unless it returns ``TransformStatus/needsInput`` with all of `input`
    /// consumed (staged): each symbol is decoded only once all its bits are staged.
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for a malformed stream; ``BytesError/limitExceeded`` for a block size
    ///   past ``maximumBlockSize``; ``BytesError/checksumMismatch`` for output whose CRC-32 isn't the stream's.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        try decode(input, inputEnded: false, into: &output)
    }

    /// ``decompress(_:into:)`` with `input` ending the fork's compressed data: ``transform(_:into:flush:)``'s
    /// `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let progress = try decode(input, inputEnded: true, into: &output)
        guard progress.status != .needsInput else { throw .insufficientData }
        return progress
    }

    /// Decodes until the input or the output runs out or the stream ends; after a failure, throws ``BytesError/invalidValue``
    /// until a reset (state left by the failing call, a zero run's count past the block, mustn't be used).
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
                consumed &+= stage(input.extracting(droppingFirst: consumed))
                // The input ends where the staged bytes do only once all of it is staged (staging holds 64 KiB).
                let allStaged = inputEnded && consumed == input.byteCount
                let limit = allStaged ? stagingData &<< 3 &+ Self.tailSlackBits : stagingData &<< 3
                if try !advance(limit: limit) {
                    if consumed < input.byteCount { continue }
                    if allStaged { throw .insufficientData }
                    return (.needsInput, written)
                }
            }
        }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Moves what's left of the staging area to its start once half is read (or it's full), then stages as much of
    /// `input` as fits.
    ///
    /// - Returns: The bytes of `input` staged.
    mutating func stage(_ input: RawSpan) -> Int {
        let staging = unsafe workspace.pointer(Layout.staging)
        let first = coder.bits.bitPosition &>> 3
        if first >= Self.stagingCapacity / 2 || (input.byteCount > 0 && first > 0 && stagingData == Self.stagingCapacity) {
            // Unsafe: a move within the staging area. Safe: `first..<stagingData` is staged; the register's loaded
            // bits don't move (`nextByte` does, by the same amount).
            unsafe staging.copyMemory(from: staging + first, byteCount: stagingData &- first)
            stagingData &-= first
            coder.bits.nextByte &-= first
            // Unsafe: zeroing the slack past the data. Safe: within the slack.
            unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        }
        let count = min(input.byteCount, Self.stagingCapacity &- stagingData)
        guard count > 0 else { return 0 }
        input.extracting(first: count).withUnsafeBytes { bytes in
            // Unsafe: copying into the staging area. Safe: `count` bytes fit before its capacity.
            unsafe (staging + stagingData).copyMemory(from: bytes.baseAddress!, byteCount: count)
        }
        let end = stagingData
        stagingData &+= count
        // Unsafe: zeroing the slack past the data. Safe: within the slack.
        unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        // The register loaded zeros past the old end: reload it from its position, so they become the new input.
        if coder.bits.nextByte > end {
            // Unsafe: a reload from the staging area. Safe: the position is within the data, slack past it.
            unsafe coder.bits.seek(toBitPosition: coder.bits.bitPosition, from: staging)
        }
        return count
    }

    // MARK: Fields

    /// Decodes until a block's bytes are ready to go out or the stream ends (`true`), or a symbol would read past
    /// `limit`, the staged input's end in bits (`false`, the coder where it was before that symbol).
    ///
    /// - Throws: As ``decompress(_:into:)``.
    mutating func advance(limit: Int) throws(BytesError) -> Bool {
        while true {
            switch phase {
            case .start:
                guard coder.bits.bitPosition &+ Self.codeBits <= limit else { return false }
                let staging = unsafe workspace.pointer(Layout.staging)
                unsafe coder.bits.refill(from: staging)
                coder.code = UInt32(truncatingIfNeeded: coder.bits.read(bitCount: Self.codeBits))
                coder.range = Self.one
                // The code is below the range in every stream an encoder makes; above it, the stream is corrupt.
                guard coder.code < coder.range else { throw .invalidValue }
                resetModels(all: true)
                phase = .signature
            case .signature:
                guard let value = try readField(16, limit: limit) else { return false }
                guard value == 0x7341 else { throw .invalidValue } // "As", least significant bit first.
                phase = .blockBits
            case .blockBits:
                guard let value = try readField(4, limit: limit) else { return false }
                blockBits = value &+ 9
                blockSize = 1 &<< blockBits
                try transform.reserve(blockSize: blockSize)
                phase = .firstEnd
            case .firstEnd:
                guard let value = try readField(1, limit: limit) else { return false }
                // An empty stream: no blocks and no CRC (the CRC-32 of nothing, 0, is the one expected).
                if value != 0 {
                    endOfBlocks = true
                    try verify()
                    phase = .finished
                    return true
                }
                startBlock()
            case .randomized:
                guard let value = try readField(1, limit: limit) else { return false }
                randomized = value != 0
                phase = .origin
            case .origin:
                guard let value = try readField(blockBits, limit: limit) else { return false }
                origin = value
                phase = .symbols
            case .symbols:
                guard try decodeSymbols(limit: limit) else { return false }
                guard origin < blockCount else { throw .invalidValue }
                resetModels(all: false)
                phase = .blockEnd
            case .blockEnd:
                guard let value = try readField(1, limit: limit) else { return false }
                if value != 0 {
                    phase = .checksum
                } else {
                    startOutput()
                    return true
                }
            case .checksum:
                guard let value = try readField(32, limit: limit) else { return false }
                expectedCRC = UInt32(truncatingIfNeeded: value)
                endOfBlocks = true
                startOutput()
                return true
            case .output, .finished:
                return true
            }
        }
    }

    /// Reads the rest of a `count`-bit field (least significant bit first) from the initial model, a symbol at a time.
    ///
    /// - Returns: The field, or `nil` if a symbol would read past `limit` (the bits so far kept).
    mutating func readField(_ count: Int, limit: Int) throws(BytesError) -> Int? {
        let staging = unsafe workspace.pointer(Layout.staging)
        let frequencies = unsafe workspace.pointer(Layout.frequencies, as: UInt16.self)
        let totals = unsafe workspace.pointer(Layout.totals, as: UInt32.self)
        while fieldBits < count {
            var coder = coder
            // Unsafe: the initial model's frequencies and total. Safe: model 0 of the layout.
            let symbol = unsafe Self.decodeSymbol(&coder, frequencies, total: totals[0], count: 2, staging)
            guard coder.bits.bitPosition <= limit else { return nil }
            self.coder = coder
            unsafe Self.update(frequencies, totals, model: 0, symbol: symbol)
            field |= symbol &<< fieldBits
            fieldBits &+= 1
        }
        defer {
            field = 0
            fieldBits = 0
        }
        return field
    }

    /// Resets the models to their starting frequencies: all, or only the selector's and the indices'.
    mutating func resetModels(all: Bool) {
        let frequencies = unsafe workspace.pointer(Layout.frequencies, as: UInt16.self)
        let totals = unsafe workspace.pointer(Layout.totals, as: UInt32.self)
        for model in (all ? 0 : 1)..<Self.modelCount {
            let (count, increment, _) = Self.parameters(model)
            // Unsafe: the model's frequencies and total. Safe: `count` is at most 128, the stride's room.
            unsafe (frequencies + model &* 128).initialize(repeating: UInt16(increment), count: count)
            unsafe totals[model] = UInt32(count &* increment)
        }
    }

    /// A model's symbol count, increment, and frequency limit.
    @inline(__always)
    static func parameters(_ model: Int) -> (count: Int, increment: Int, limit: Int) {
        switch model {
        case 0: (2, 1, 256)
        case 1: (11, 8, 1024)
        default: (2 &<< (model &- 2), model == 2 ? 8 : model < 6 ? 4 : model < 8 ? 2 : 1, 1024)
        }
    }

    /// A new block: the move-to-front list in order, the selector state cleared.
    mutating func startBlock() {
        let list = unsafe workspace.pointer(Layout.moveToFront, as: UInt8.self)
        for index in 0..<256 {
            unsafe list[index] = UInt8(truncatingIfNeeded: index)
        }
        blockCount = 0
        pendingSelector = 0
        zeroWeight = 1
        zeroCount = 0
        phase = .randomized
    }

    /// The block is decoded: link it and start its walk.
    mutating func startOutput() {
        transform.link(count: blockCount)
        walk.row = origin
        walk.walked = 0
        walk.randomPosition = randomized ? Int(Self.randomization[0]) : Int.max
        walk.randomIndex = 0
        walk.run = 0
        walk.last = 0
        phase = .output
    }

    /// The stream's end: its CRC-32 against the output's.
    func verify() throws(BytesError) {
        guard crc.value == expectedCRC else { throw .checksumMismatch }
    }

    // MARK: The arithmetic coder

    /// Decodes a symbol of a model (`count` symbols, frequencies at `frequencies`, their sum `total`), without updating
    /// the model.
    ///
    /// - Returns: The symbol's index in the model.
    @unsafe @inline(__always)
    static func decodeSymbol(
        _ coder: inout Coder, _ frequencies: UnsafePointer<UInt16>, total: UInt32, count: Int, _ staging: UnsafeRawPointer
    ) -> Int {
        let scale = coder.range / total
        // Below the total but at the last symbol, where the range's remainder rounds it up.
        let target = coder.code / scale
        var symbol = 0
        var cumulative: UInt32 = 0
        let last = count &- 1
        if count >= 16 {
            // The index models of 16–128 symbols: whole groups of 8 skipped by their sums (at most the total, 2^10, so
            // a `UInt16` sum doesn't wrap), short of the last group, which holds the last symbol.
            while symbol &+ 8 < count {
                // Unsafe: an 8-frequency load. Safe: `symbol + 8` is within the model's count.
                let group = unsafe UnsafeRawPointer(frequencies + symbol).loadUnaligned(as: SIMD8<UInt16>.self)
                let sum = UInt32(group.wrappedSum())
                if cumulative &+ sum > target { break }
                cumulative &+= sum
                symbol &+= 8
            }
        }
        while symbol < last {
            // Unsafe: a frequency load. Safe: `symbol` is below the model's count.
            let frequency = UInt32(unsafe frequencies[symbol])
            if cumulative &+ frequency > target { break }
            cumulative &+= frequency
            symbol &+= 1
        }
        let low = scale &* cumulative
        coder.code &-= low
        // The last symbol takes the range's remainder too.
        coder.range = symbol == last ? coder.range &- low : UInt32(unsafe frequencies[symbol]) &* scale
        // Renormalize: shift until the range is above 2^24 (it's at least 2^14: the scale is, with totals up to 2^10).
        let shift = max(0, (coder.range &- 1).leadingZeroBitCount &- 7)
        unsafe coder.bits.refill(from: staging)
        coder.code = coder.code &<< UInt32(truncatingIfNeeded: shift) | UInt32(truncatingIfNeeded: coder.bits.read(bitCount: shift))
        coder.range &<<= UInt32(truncatingIfNeeded: shift)
        return symbol
    }

    /// Counts a symbol of `model`: its frequency and the total grow by the model's increment; past the limit, every
    /// frequency is halved, rounding up.
    @unsafe @inline(__always)
    static func update(_ frequencies: UnsafeMutablePointer<UInt16>, _ totals: UnsafeMutablePointer<UInt32>, model: Int, symbol: Int) {
        let (count, increment, limit) = parameters(model)
        let base = unsafe frequencies + model &* 128
        // Unsafe: the model's frequency and total. Safe: `symbol` is below its count.
        unsafe base[symbol] &+= UInt16(truncatingIfNeeded: increment)
        let total = unsafe totals[model] &+ UInt32(truncatingIfNeeded: increment)
        unsafe totals[model] = total
        if total > UInt32(truncatingIfNeeded: limit) {
            unsafe totals[model] = halve(base, count: count)
        }
    }

    /// Halves a model's frequencies, rounding up: the new total.
    @unsafe @inline(never)
    static func halve(_ frequencies: UnsafeMutablePointer<UInt16>, count: Int) -> UInt32 {
        var total: UInt32 = 0
        for index in 0..<count {
            // Unsafe: a frequency's update. Safe: `index` is below the model's count.
            let frequency = (unsafe frequencies[index] &+ 1) &>> 1
            unsafe frequencies[index] = frequency
            total &+= UInt32(frequency)
        }
        return total
    }

    // MARK: Symbols

    /// Decodes a block's move-to-front indices into its bytes, until its end (`true`) or a symbol would read past
    /// `limit` (`false`, the coder before it; a selector already read waits in ``pendingSelector``).
    ///
    /// - Throws: ``BytesError/invalidValue`` for a block longer than its size.
    mutating func decodeSymbols(limit: Int) throws(BytesError) -> Bool {
        let staging = unsafe workspace.pointer(Layout.staging)
        let frequencies = unsafe workspace.pointer(Layout.frequencies, as: UInt16.self)
        let totals = unsafe workspace.pointer(Layout.totals, as: UInt32.self)
        let list = unsafe workspace.pointer(Layout.moveToFront)
        let block = unsafe transform.block
        let blockSize = blockSize
        var coder = coder
        var count = blockCount
        var pending = pendingSelector
        var zeroWeight = zeroWeight
        var zeroCount = zeroCount
        // The list's first 16 bytes in a register (`BZip2Stream.moveToFront`'s layout), stored back on the way out.
        var front = unsafe list.loadUnaligned(as: SIMD16<UInt8>.self)
        defer {
            self.coder = coder
            blockCount = count
            pendingSelector = pending
            self.zeroWeight = zeroWeight
            self.zeroCount = zeroCount
            unsafe list.storeBytes(of: front, as: SIMD16<UInt8>.self)
        }
        while true {
            var selector = pending
            if selector == 0 {
                var next = coder
                // Unsafe: the selector model's frequencies and total. Safe: model 1 of the layout.
                selector = unsafe Self.decodeSymbol(&next, frequencies + 128, total: totals[1], count: 11, staging)
                if next.bits.bitPosition > limit { return false }
                coder = next
                unsafe Self.update(frequencies, totals, model: 1, symbol: selector)
                if selector < 2 {
                    // A digit of a run of index 0: 1 or 2 times its weight.
                    zeroCount &+= zeroWeight &<< selector
                    zeroWeight &<<= 1
                    if zeroCount > blockSize &- count { throw .invalidValue }
                    continue
                }
                if zeroCount > 0 {
                    // Unsafe: filling the block. Safe: `count + zeroCount` is at most its size, checked as it grew.
                    unsafe (block + count).initialize(repeating: front[0], count: zeroCount)
                    count &+= zeroCount
                    zeroCount = 0
                    zeroWeight = 1
                }
                if selector == 10 { return true }
                if selector == 2 {
                    if count >= blockSize { throw .invalidValue }
                    unsafe block[count] = BZip2Stream.moveToFront(&front, list, index: 1)
                    count &+= 1
                    continue
                }
            }
            // An index from model `selector - 3`: 2^(selector - 2) of them from 2^(selector - 2).
            let model = selector &- 1
            var next = coder
            // Unsafe: the index model's frequencies and total. Safe: models 2–8 of the layout.
            let symbol = unsafe Self.decodeSymbol(
                &next, frequencies + model &* 128, total: totals[model], count: 2 &<< (model &- 2), staging
            )
            if next.bits.bitPosition > limit {
                pending = selector
                return false
            }
            coder = next
            pending = 0
            unsafe Self.update(frequencies, totals, model: model, symbol: symbol)
            if count >= blockSize { throw .invalidValue }
            // Unsafe: a block store. Safe: `count` is below its size.
            unsafe block[count] = BZip2Stream.moveToFront(&front, list, index: (2 &<< (model &- 2)) &+ symbol)
            count &+= 1
        }
    }

    // MARK: Output

    /// Writes the block's next bytes (at most `room`, and none past the stated size), then, at the block's end, moves
    /// on: to the next block, or the stream's end (its CRC-32 checked).
    ///
    /// - Returns: The bytes written.
    @unsafe
    mutating func deliver(into output: UnsafeMutablePointer<UInt8>, room: Int) throws(BytesError) -> Int {
        let room = decodedSize.map { min(room, $0 &- produced) } ?? room
        let written = unsafe Self.walk(&walk, transform.links, count: blockCount, output: output, room: room)
        // Unsafe: a view of the bytes just written. Safe: `written` bytes at `output`.
        unsafe crc.update(RawSpan(_unsafeStart: output, byteCount: written))
        produced &+= written
        let blockDone = walk.walked == blockCount && walk.repeats == 0
        if blockDone && endOfBlocks {
            try verify()
            phase = .finished
        } else if let decodedSize, produced == decodedSize {
            // The stated size is reached with more to come: the stream is cut there, its CRC unchecked.
            phase = .finished
        } else if blockDone {
            startBlock()
        }
        return written
    }

    /// The walk: the inverse BWT's links followed from `walk.row`, the randomization undone, the runs expanded.
    ///
    /// - Returns: The bytes written, at most `room`; when the room is used up, a count of 0 that writes nothing is
    ///   consumed too, so a block that ends with one ends here.
    @unsafe
    static func walk(_ state: inout Walk, _ links: UnsafePointer<UInt32>, count: Int, output: UnsafeMutablePointer<UInt8>, room: Int) -> Int {
        var walk = state
        defer { state = walk }
        var written = 0
        while true {
            if walk.repeats > 0 {
                let repeats = min(walk.repeats, room &- written)
                // Unsafe: a fill of the output. Safe: `repeats` fits its room.
                unsafe (output + written).initialize(repeating: walk.last, count: repeats)
                written &+= repeats
                walk.repeats &-= repeats
                if walk.repeats > 0 { return written }
            }
            guard walk.walked < count else { return written }
            if written == room {
                // Only a count of 0 (after 4 equal bytes) writes nothing.
                guard walk.run == 4 else { return written }
                var row = walk.row
                var byte = unsafe InverseBWT.next(links, row: &row)
                if walk.walked == walk.randomPosition { byte ^= 1 }
                guard byte == 0 else { return written }
            }
            var byte = unsafe InverseBWT.next(links, row: &walk.row)
            if walk.walked == walk.randomPosition {
                byte ^= 1
                Self.nextRandomPosition(&walk)
            }
            walk.walked &+= 1
            if walk.run == 4 {
                walk.run = 0
                walk.repeats = Int(byte)
                continue
            }
            if byte == walk.last {
                walk.run &+= 1
            } else {
                walk.run = 1
                walk.last = byte
            }
            // Unsafe: an output store. Safe: `written` is below `room`.
            unsafe output[written] = byte
            written &+= 1
        }
    }

    /// Moves the randomization to its next position. Out of line: once every 256 bytes or so, in randomized blocks.
    @inline(never)
    static func nextRandomPosition(_ walk: inout Walk) {
        walk.randomIndex = (walk.randomIndex &+ 1) & 255
        walk.randomPosition &+= Int(randomization[walk.randomIndex])
    }

    /// The randomization's steps: the gaps between the positions whose bytes are XORed with 1 (StuffIt's own table).
    static let randomization: [UInt16] = [
        0xEE, 0x56, 0xF8, 0xC3, 0x9D, 0x9F, 0xAE, 0x2C, 0xAD, 0xCD, 0x24, 0x9D, 0xA6, 0x101, 0x18, 0xB9,
        0xA1, 0x82, 0x75, 0xE9, 0x9F, 0x55, 0x66, 0x6A, 0x86, 0x71, 0xDC, 0x84, 0x56, 0x96, 0x56, 0xA1,
        0x84, 0x78, 0xB7, 0x32, 0x6A, 0x03, 0xE3, 0x02, 0x11, 0x101, 0x08, 0x44, 0x83, 0x100, 0x43, 0xE3,
        0x1C, 0xF0, 0x86, 0x6A, 0x6B, 0x0F, 0x03, 0x2D, 0x86, 0x17, 0x7B, 0x10, 0xF6, 0x80, 0x78, 0x7A,
        0xA1, 0xE1, 0xEF, 0x8C, 0xF6, 0x87, 0x4B, 0xA7, 0xE2, 0x77, 0xFA, 0xB8, 0x81, 0xEE, 0x77, 0xC0,
        0x9D, 0x29, 0x20, 0x27, 0x71, 0x12, 0xE0, 0x6B, 0xD1, 0x7C, 0x0A, 0x89, 0x7D, 0x87, 0xC4, 0x101,
        0xC1, 0x31, 0xAF, 0x38, 0x03, 0x68, 0x1B, 0x76, 0x79, 0x3F, 0xDB, 0xC7, 0x1B, 0x36, 0x7B, 0xE2,
        0x63, 0x81, 0xEE, 0x0C, 0x63, 0x8B, 0x78, 0x38, 0x97, 0x9B, 0xD7, 0x8F, 0xDD, 0xF2, 0xA3, 0x77,
        0x8C, 0xC3, 0x39, 0x20, 0xB3, 0x12, 0x11, 0x0E, 0x17, 0x42, 0x80, 0x2C, 0xC4, 0x92, 0x59, 0xC8,
        0xDB, 0x40, 0x76, 0x64, 0xB4, 0x55, 0x1A, 0x9E, 0xFE, 0x5F, 0x06, 0x3C, 0x41, 0xEF, 0xD4, 0xAA,
        0x98, 0x29, 0xCD, 0x1F, 0x02, 0xA8, 0x87, 0xD2, 0xA0, 0x93, 0x98, 0xEF, 0x0C, 0x43, 0xED, 0x9D,
        0xC2, 0xEB, 0x81, 0xE9, 0x64, 0x23, 0x68, 0x1E, 0x25, 0x57, 0xDE, 0x9A, 0xCF, 0x7F, 0xE5, 0xBA,
        0x41, 0xEA, 0xEA, 0x36, 0x1A, 0x28, 0x79, 0x20, 0x5E, 0x18, 0x4E, 0x7C, 0x8E, 0x58, 0x7A, 0xEF,
        0x91, 0x02, 0x93, 0xBB, 0x56, 0xA1, 0x49, 0x1B, 0x79, 0x92, 0xF3, 0x58, 0x4F, 0x52, 0x9C, 0x02,
        0x77, 0xAF, 0x2A, 0x8F, 0x49, 0xD0, 0x99, 0x4D, 0x98, 0x101, 0x60, 0x93, 0x100, 0x75, 0x31, 0xCE,
        0x49, 0x20, 0x56, 0x57, 0xE2, 0xF5, 0x26, 0x2B, 0x8A, 0xBF, 0xDE, 0xD0, 0x83, 0x34, 0xF4, 0x17,
    ]
}

extension StuffItArsenicDecoder: @unchecked Sendable {}

extension StuffItArsenicDecoder: ByteTransform {
    /// What decoding throws: a malformed, cut-short, or corrupt stream, or one needing more memory than allowed.
    public typealias Failure = BytesError

    /// 1: the decoder stages its input itself (up to 64 KiB), so it never asks to be given more than it was.
    public static var maximumUnitByteCount: Int { 1 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the fork's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The fork's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the fork's compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    @inlinable
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        guard flush == .finish else { return try decompress(input, into: &output) }
        return try finish(input, into: &output)
    }
}

extension StuffItArsenicDecoder: ResettableByteTransform {}
