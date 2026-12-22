public import Bytes

// RAR5's LZ decoder: compression algorithm 0 (RAR 5.0–6.x) and 1 (RAR 7: 80 distance codes for dictionaries up to
// 64 GiB, fractional window sizes). One decoder decodes a file's packed data, or a solid stream's files in turn (state
// carried across them), pushed in chunks of any size; output comes out in chunks the caller's buffer can take.
//
// The stream: byte-aligned blocks, each a header (flags, a check byte, 1–3 size bytes; the flags give the last byte's
// bit count, whether tables follow, and whether it's the file's last block), then optionally the tables (20 level code
// lengths, then 306 main, 64 or 80 distance, 16 align, 44 length code lengths, run-length coded), then symbols:
// literals; 256 a filter; 257 the last match again; 258–261 a previous distance with a length; 262–305 a length slot,
// then a distance slot, its extra bits (the low 4 through the align code when there are 4 or more).
//
// Data is decoded into a ring window and copied out to the caller; filters (delta, E8, E8E9, ARM) are applied to their
// blocks as they're copied out, never in the window (later matches read the unfiltered bytes). The write-out follows
// unrar's `UnpWriteBuf`: what's written, when a filter waits, and the file offset each filter sees.
//
// Derived from unrar's `unpack50.cpp`, `unpackinline.cpp`, and `unpack.cpp`. The unRAR licence: "UnRAR source code may
// be used in any software to handle RAR archives without limitations free of charge, but cannot be used to develop RAR
// (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary. Distribution of
// modified UnRAR source code in separate form or as a part of other software is permitted, provided that full text of
// this paragraph, starting from "UnRAR source code" words, is included in license, or in documentation if license is
// not available, and in source code comments of resulting package."

/// A RAR5 filter waiting for its block to be written out.
struct RAR5Filter {
    enum Kind: UInt8 { case delta = 0, e8 = 1, e8e9 = 2, arm = 3, unknown = 254, done = 255 }
    var kind: Kind
    var channels: UInt8
    /// Whether the start, wrapped around the window, belongs to the window's next pass.
    var nextWindow: Bool
    /// The block's start in the window.
    var start: Int
    /// Its length: at most 4 MiB; 0 for a filter whose length was out of range (it's dropped when reached).
    var length: Int
}

/// RAR5's (and RAR7's) LZ decoder, for the archive layer: one file's packed data at a time, a solid stream's files in
/// turn.
///
/// Start each file with ``reset(for:solid:decodedSize:)`` (its header's ``RAR5Parameters``), then push its packed
/// data through ``transform(_:into:flush:)``, as a ``ByteTransform``, the last piece with `.finish`:
///
/// ```swift
/// var decoder = RAR5Decoder()
/// try decoder.reset(for: RAR5Parameters(compressionInfo: info), solid: false, decodedSize: size)
/// var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
/// repeat {
///     progress = try decoder.transform(packed[offset...], into: &room, flush: .finish)
///     offset += progress.consumed
///     // Write `progress.produced` bytes of `room`, then clear it.
/// } while progress.status != .finished
/// ```
///
/// ``decompress(_:into:)`` is the same without the end. The stream marks its own last block, so a file whose packed
/// data has all arrived finishes without `.finish`; `.finish` decodes a file with no packed data (empty, stored
/// compressed) and turns a stream cut short into ``BytesError/insufficientData``. Input is taken as exactly the file's
/// packed data: `consumed` counts what the decoder stages (up to 256 KiB ahead), bytes after the data included.
///
/// **The stated size.** Output stops where unrar's does, not at `decodedSize`: unrar writes a filtered block whole
/// (`unpack50.cpp`'s `UnpWriteBuf`), so a file whose last write-out has filters may produce up to a write-out's worth
/// past its size; decoding stops at the first write-out past it (unrar's check), and the window then matches unrar's
/// for the next solid file. A file shorter than its size isn't an error here (unrar's rule: its checksum decides).
/// unrar checksums all it writes, past the size included.
///
/// Made once and reused: a solid stream's files continue its window, and a new stream reuses its memory (the window
/// grows to the largest dictionary seen, mapped from 9 MiB, so only the pages a stream reaches cost memory;
/// ``releaseMemory()`` gives it back). Decoding allocates nothing once the window is there, except a filter's block
/// buffer the first time one is applied.
public struct RAR5Decoder: ~Copyable {
    // MARK: Limits and layout

    static var mainSymbols: Int { 306 }
    static var lengthSymbols: Int { 44 }
    static var alignSymbols: Int { 16 }
    static var levelSymbols: Int { 20 }
    static var maximumDistanceSymbols: Int { 80 }
    /// The longest match, length adjustments included: unrar's `MAX_INC_LZ_MATCH`.
    static var maximumMatch: Int { 0x1004 }
    /// The smallest window unrar allocates (`MinAllocSize`), which distances past the dictionary may still reach.
    static var minimumWindow: Int { 0x40000 }
    /// The bytes a block (or a file's first, what's left of the file) needs for its main table to get literal pairs.
    static var pairsMinimum: Int { 64 << 10 }
    /// The most data decoded before it's written out: unrar's `UNPACK_MAX_WRITE`.
    static var maximumWrite: Int { 0x40_0000 }
    /// The longest filter block: unrar's `MAX_FILTER_BLOCK_SIZE`.
    static var maximumFilterBlock: Int { 0x40_0000 }
    /// Filters waiting at once: unrar's `MAX_UNPACK_FILTERS`.
    static var maximumFilters: Int { 8192 }
    /// The largest window: unrar's `UNPACK_MAX_DICT`.
    static var maximumDictionary: Int { 1 << 36 }
    /// Input staged at once, and the zeros past it the bit reader may load.
    static var stagingCapacity: Int { 1 << 18 }
    static var stagingSlack: Int { 64 }
    /// The most input a block header and its tables take (20 level lengths, 450 code lengths of up to 15 + 7 bits).
    static var tablesInput: Int { 2048 }
    /// The input one symbol, its extra bits, and a filter take at most: unrar's `ReadBorder` margin.
    static var symbolInput: Int { 30 }

    static var mainBits: Int { 11 }
    static var distanceBits: Int { 10 }
    static var alignBits: Int { 7 }
    static var lengthBits: Int { 9 }
    static var levelBits: Int { 7 }

    enum Layout {
        static let level = 0
        static let main = level + RARCodeTable.byteCount(bits: RAR5Decoder.levelBits, symbolCount: RAR5Decoder.levelSymbols)
        static let distance = main + RARCodeTable.byteCount(bits: RAR5Decoder.mainBits, symbolCount: RAR5Decoder.mainSymbols)
        static let align = distance
            + RARCodeTable.byteCount(bits: RAR5Decoder.distanceBits, symbolCount: RAR5Decoder.maximumDistanceSymbols)
        static let length = align + RARCodeTable.byteCount(bits: RAR5Decoder.alignBits, symbolCount: RAR5Decoder.alignSymbols)
        static let staging = length
            + RARCodeTable.byteCount(bits: RAR5Decoder.lengthBits, symbolCount: RAR5Decoder.lengthSymbols)
        static let filters = (staging + RAR5Decoder.stagingCapacity + RAR5Decoder.stagingSlack + 63) & ~63
        static let size = filters + MemoryLayout<RAR5Filter>.stride * RAR5Decoder.maximumFilters
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size)
    /// The window, with `maximumMatch` + 64 bytes of slack past `windowSize` for copies that run over.
    var window = GrowableWorkspace()
    /// A filter's block copied out of the window (and delta's output after it): made when the first filter is applied.
    var filterMemory = GrowableWorkspace()

    var windowSize = 0
    var extendedDistances = false
    /// The distance codes of the tables read last.
    var distanceSymbols = 64
    /// Where the next byte is decoded to.
    var position = 0
    /// Where write-out continues from (unrar's `WrPtr`).
    var written = 0
    /// The position decoding stops at to write out (`maximumWrite` ahead, or `written` when the window is full).
    var writeBorder = 0
    /// Whether the window has wrapped since the stream began: before it, a distance past `position` reaches before the
    /// stream and gives zeros.
    var firstWindowDone = false

    /// The four previous distances, most recent first: before any, past every window (a match there gives zeros).
    var distances: (Int, Int, Int, Int) = (Int.max, Int.max, Int.max, Int.max)
    var lastLength = 0
    var tablesRead = false
    /// Where the last tables were read (the window position), or -1 before a file's first: whether the main table gets
    /// literal pairs.
    var tablePosition = -1
    /// Every align code is 4 bits long: each is its symbol, read as plain bits (7-Zip's `_useAlignBits`, inverted).
    var alignFlat = false

    /// The file's bytes written out so far (the filters' file offset), and how many it has (`nil`: unknown).
    var fileWritten = 0
    var fileSize: Int?

    /// Input: `stagingData` bytes at the start of the staging area, the reader in it.
    var stagingData = 0
    var bits = BitRegister<MostSignificantFirst>()
    /// The current block: its data's first byte and its size, its last byte's bit count, whether it's the file's last.
    var blockStart = 0
    var blockSize = 0
    var blockBitSize = 0
    var lastBlock = false
    var headerPending = true
    /// The last block is decoded.
    var fileDone = false
    /// Everything decoded is written out and the file is done.
    public private(set) var isFinished = false

    var filterCount = 0
    /// A filter read when the queue was full, added once the write-out that makes room is done (unrar's `AddFilter`).
    var heldFilter: RAR5Filter?

    /// Why a write-out (unrar's `UnpWriteBuf`) runs, and what follows it.
    enum WriteReason { case border, queueFull, end }
    /// The write-out in progress: its decisions are unrar's, made in its order; only copying to the caller's output
    /// waits for room, and nothing is decoded until it's done.
    var writing: WriteReason?
    /// The write-out's place: the next filter, the unwritten start and size when it began (unrar's `WrPtr` and
    /// `FullWriteSize`), and whether a filter whose block isn't all decoded stopped it.
    var writeIndex = 0
    var writeEntry = 0
    var writeFull = 0
    var writeStopped = false
    /// The data after the last filter is written (copying it may wait for room).
    var writeTail = false
    /// The border's write-out is done for the symbol at `position` (unrar decodes the symbol after it, at the border
    /// or not).
    var borderWritten = false
    /// The largest window made (unrar's `AllocWinSize`): a solid file may use any dictionary up to it.
    var allocatedWindow = 0

    /// Window bytes written out but not yet copied to the caller: `copyCount` from `copyFrom`, wrapping.
    var copyFrom = 0
    var copyCount = 0
    /// A filtered block being copied out: its bytes in `filterMemory` at `pendingStart`, `pendingCount` left.
    var pendingStart = 0
    var pendingCount = 0

    /// The largest dictionary a file may state (``reset(for:solid:decodedSize:)`` refuses more).
    public let maximumDictionarySize: Int
    /// The last stream's parameters and size, for ``reset()``.
    var parameters: RAR5Parameters?
    var decodedSize: Int?
    /// ``releaseMemory()`` dropped the window: a solid file can't continue it.
    var memoryReleased = false

    /// The default ``maximumDictionarySize``: 4 GiB, unrar's default limit (it asks before going past it). RAR7 archives
    /// may state up to 64 GiB; the window is mapped, so only the pages a stream reaches cost memory.
    public static var defaultMaximumDictionarySize: Int { 1 << 32 }

    /// A decoder with no memory yet: the first ``reset(for:solid:decodedSize:)`` makes it.
    ///
    /// - Parameter maximumDictionarySize: The largest dictionary a file may state, from 0 to 64 GiB (the most RAR7
    ///   states): a file stating more fails with ``BytesError/limitExceeded`` before its window is made.
    public init(maximumDictionarySize: Int = RAR5Decoder.defaultMaximumDictionarySize) {
        precondition((0...Self.maximumDictionary).contains(maximumDictionarySize), "a dictionary limit outside 0...64 GiB")
        self.maximumDictionarySize = maximumDictionarySize
    }

    // MARK: Pointers

    // Unsafe: the regions of the workspace's layout and the window. Safe: each lives as long as `self`; every access
    // through them is checked against the region's size by the code that makes it.
    var staging: UnsafeMutableRawPointer { unsafe workspace.pointer(Layout.staging) }
    var windowBase: UnsafeMutableRawPointer { unsafe window.base! }
    var filters: UnsafeMutablePointer<RAR5Filter> { unsafe workspace.pointer(Layout.filters, as: RAR5Filter.self) }
    func table(_ offset: Int, bits: Int, symbols: Int) -> RARCodeTable {
        unsafe RARCodeTable(workspace.pointer(offset), bits: bits, symbolCount: symbols)
    }

    var levelTable: RARCodeTable { table(Layout.level, bits: Self.levelBits, symbols: Self.levelSymbols) }
    var mainTable: RARCodeTable { table(Layout.main, bits: Self.mainBits, symbols: Self.mainSymbols) }
    var distanceTable: RARCodeTable {
        table(Layout.distance, bits: Self.distanceBits, symbols: distanceSymbols)
    }

    var alignTable: RARCodeTable { table(Layout.align, bits: Self.alignBits, symbols: Self.alignSymbols) }
    var lengthTable: RARCodeTable { table(Layout.length, bits: Self.lengthBits, symbols: Self.lengthSymbols) }

    // MARK: Starting a file

    /// Starts a file's packed data, making or growing the window as its dictionary needs.
    ///
    /// - Parameters:
    ///   - parameters: The file header's dictionary size and algorithm (``RAR5Parameters/init(compressionInfo:)``).
    ///   - solid: Whether the file continues the previous one's stream (window, distances, tables). On a decoder with no
    ///     stream yet, it starts one, as unrar's does.
    ///   - decodedSize: The file's size, or `nil` if the header says it's unknown. Output stops at the first write-out
    ///     past it (the type's "stated size").
    /// - Throws: ``BytesError/limitExceeded`` for a dictionary over ``maximumDictionarySize`` (before anything is
    ///   allocated); ``BytesError/invalidValue`` for a negative dictionary or size, a solid file's dictionary larger than
    ///   the window its stream made (unrar's `Init`: a solid stream keeps its first file's window), or a solid file after
    ///   ``releaseMemory()``.
    public mutating func reset(for parameters: RAR5Parameters, solid: Bool, decodedSize: Int?) throws(BytesError) {
        guard parameters.dictionarySize >= 0, (decodedSize ?? 0) >= 0 else { throw .invalidValue }
        guard parameters.dictionarySize <= maximumDictionarySize else { throw .limitExceeded }
        guard !(solid && memoryReleased) else { throw .invalidValue }
        let size = max(parameters.dictionarySize, Self.minimumWindow)
        let continuing = solid && windowSize > 0
        if continuing && size > allocatedWindow { throw .invalidValue }
        self.parameters = parameters
        self.decodedSize = decodedSize
        memoryReleased = false
        let extendedDistances = parameters.algorithm == .rar7
        let unpackedSize = decodedSize
        if !continuing {
            windowSize = size
            if size > allocatedWindow {
                window.reserve(size &+ Self.maximumMatch &+ 64, zeroed: false)
                allocatedWindow = size
            }
            distances = (Int.max, Int.max, Int.max, Int.max)
            lastLength = 0
            position = 0
            written = 0
            firstWindowDone = false
            tablesRead = false
            writeBorder = min(windowSize, Self.maximumWrite)
        }
        self.extendedDistances = extendedDistances
        filterCount = 0
        heldFilter = nil
        writing = nil
        borderWritten = false
        copyCount = 0
        pendingCount = 0
        fileWritten = 0
        fileSize = unpackedSize
        tablePosition = -1
        stagingData = 0
        bits = BitRegister<MostSignificantFirst>()
        blockStart = 0
        blockSize = 0
        headerPending = true
        lastBlock = false
        fileDone = false
        isFinished = false
        // Unsafe: zeroing the slack at the staging area's start. Safe: within the workspace.
        unsafe staging.initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
    }

    /// Starts a new stream with the last file's parameters and size (not solid), allocating nothing. Before any
    /// ``reset(for:solid:decodedSize:)``, or after ``releaseMemory()``, it does nothing: decoding throws until one.
    public mutating func reset() {
        guard let parameters, !memoryReleased else { return }
        // Accepted once, so accepted again: the window is there.
        try? reset(for: parameters, solid: false, decodedSize: decodedSize)
    }

    /// Gives back the window and the filters' block buffer (a window of 9 MiB or more goes back to the system at once),
    /// keeping the fixed tables and staging (about 0.5 MB). Decoding then throws ``BytesError/invalidValue`` until
    /// ``reset(for:solid:decodedSize:)`` starts a stream; a solid file can't continue the released one.
    public mutating func releaseMemory() {
        window.free()
        filterMemory.free()
        windowSize = 0
        allocatedWindow = 0
        isFinished = false
        memoryReleased = true
    }

    // MARK: Window arithmetic (fractional sizes: compares, not masks)

    @inline(__always) func wrapUp(_ value: Int) -> Int { value >= windowSize ? value &- windowSize : value }
    /// `value` (a difference that may be negative) brought into the window.
    @inline(__always) func wrapDown(_ value: Int) -> Int { value < 0 ? value &+ windowSize : value }

    /// Whether decoding must stop for a write-out: the window has room for less than the longest match before the
    /// write border.
    @inline(__always) func atWriteBorder(_ position: Int) -> Bool {
        wrapDown(writeBorder &- position) <= Self.maximumMatch && writeBorder != position
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the file's next packed bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// It returns having staged all of `input` and needing more (``TransformStatus/needsInput``), with `output` full
    /// (``TransformStatus/needsOutput``), or with the file done and all of it delivered (``TransformStatus/finished``).
    /// A call given input or room makes progress unless it returns `.needsInput` with all of `input` consumed. The last
    /// block decodes once it's all staged; until then, the last 2 KiB of a stream wait for more input or `.finish`.
    ///
    /// - Parameters:
    ///   - input: Packed data; what isn't consumed must be passed again.
    ///   - output: Receives the file's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for corrupt data, or with no stream started (before
    ///   ``reset(for:solid:decodedSize:)``, or after ``releaseMemory()``); ``BytesError/insufficientData`` for a block
    ///   that ends past the data staged.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: false, into: &output)
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// ``decompress(_:into:)`` with `input` ending the file's packed data: ``transform(_:into:flush:)``'s `.finish`.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: true, into: &output)
        // Never: every path at the input's end finishes, fills the output, or throws.
        assert(status != .needsInput, "RAR5Decoder asked for input after its end")
        guard status != .needsInput else { throw .insufficientData }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes from `input` into `output` until one of them runs out, the file ends, or (`inputEnded` false) the input
    /// it has isn't enough to go on.
    ///
    /// - Returns: How many of `input`'s bytes were consumed, and why it returned (never `.needsInput` when
    ///   `inputEnded`).
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        guard windowSize > 0 else { throw .invalidValue }
        var consumed = 0
        while !isFinished {
            if let reason = writing {
                // A write-out, continued where the output filled.
                guard write(into: &output) else { return (consumed, .needsOutput) }
                writing = nil
                switch reason {
                case .border:
                    // unrar's check after the border's write-out: past the file's size, the file is done.
                    if let fileSize, fileWritten > fileSize {
                        isFinished = true
                        return (consumed, .finished)
                    }
                case .queueFull:
                    if filterCount >= Self.maximumFilters { filterCount = 0 }
                    if let filter = heldFilter { addFilter(filter, at: position) }
                    heldFilter = nil
                case .end:
                    isFinished = true
                    return (consumed, .finished)
                }
                continue
            }
            if heldFilter != nil {
                // The filter queue is full: write out first.
                beginWrite(.queueFull)
                continue
            }
            if fileDone {
                beginWrite(.end)
                continue
            }
            // unrar's loop top: the window's wrap, the read border, the write border.
            if position >= windowSize {
                position &-= windowSize
                firstWindowDone = true
            }
            consumed &+= stage(input.extracting(droppingFirst: consumed))
            var single = false
            let byte = bits.bitPosition &>> 3
            if headerPending || byte >= readBorder {
                if inputEnded && stagingData == 0 && bits.bitPosition == 0 {
                    // No packed data at all (an empty file stored compressed): unrar's `Unpack5` reads no block
                    // header and returns, writing nothing.
                    isFinished = true
                    return (consumed, .finished)
                }
                if !inputEnded && stagingData &- byte < Self.tablesInput && !lastBlockStaged {
                    // More input first (the staging area makes room once it's half read). The file's last block,
                    // all staged, needs none: it decodes as at the input's end.
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                switch try advanceBlock() {
                case .bulk: break
                case .single: single = true
                case .again, .fileDone: continue
                }
            }
            if atWriteBorder(position) {
                if !borderWritten {
                    borderWritten = true
                    beginWrite(.border)
                    continue
                }
                // Written: the next symbol is decoded alone, so the border is checked again after it.
                single = true
            }
            try decodeSymbols(single: single)
            borderWritten = false
        }
        return (consumed, .finished)
    }

    /// Whether the file's last block is all staged, and every block before it from the reader on: decoding them needs
    /// nothing after it, so it goes on as at the input's end. It follows the staged blocks' headers (at most 2 KiB of
    /// them: it's checked only when less than that is left, so the walk is short).
    var lastBlockStaged: Bool {
        var start: Int
        if headerPending {
            // The next header, byte-aligned at the reader.
            start = (bits.bitPosition &+ 7) &>> 3
        } else {
            guard blockStart &+ blockSize <= stagingData else { return false }
            if lastBlock { return true }
            start = blockStart &+ blockSize
        }
        while true {
            // A header: flags, check, 1-3 size bytes.
            guard start &+ 2 < stagingData else { return false }
            // Unsafe: the staged headers' bytes. Safe: each is before `stagingData`, checked before it's read.
            let flags = Int(unsafe staging.load(fromByteOffset: start, as: UInt8.self))
            let byteCount = ((flags &>> 3) & 3) &+ 1
            guard byteCount < 4, start &+ 2 &+ byteCount <= stagingData else { return false }
            var size = 0
            for index in 0..<byteCount {
                size |= Int(unsafe staging.load(fromByteOffset: start &+ 2 &+ index, as: UInt8.self)) &<< (8 &* index)
            }
            let end = start &+ 2 &+ byteCount &+ size
            guard end <= stagingData else { return false }
            if flags & 0x40 != 0 { return true }
            start = end
        }
    }

    /// Copies `input` into the staging area after the unread bytes, moving them to the front once they're past its
    /// middle, and zeros the slack after them.
    ///
    /// - Returns: How many bytes of `input` were staged.
    private mutating func stage(_ input: RawSpan) -> Int {
        // (At the input's end, a symbol can take the reader past the data, into the zeros after it.)
        let byte = min(bits.bitPosition &>> 3, stagingData)
        let compacts = byte > Self.stagingCapacity / 2
        if compacts {
            // Unsafe: a move within the staging area. Safe: both ranges are inside it (`byte` <= `stagingData`).
            unsafe staging.copyMemory(from: staging + byte, byteCount: stagingData &- byte)
            bits.nextByte &-= byte
            blockStart &-= byte
            stagingData &-= byte
        }
        let take = min(Self.stagingCapacity &- stagingData, input.byteCount)
        if take > 0 {
            input.withUnsafeBytes { source in
                // Unsafe: a copy into the staging area. Safe: `take` bytes fit after `stagingData`.
                unsafe (staging + stagingData).copyMemory(from: source.baseAddress!, byteCount: take)
            }
            stagingData &+= take
        }
        // Whenever the data's end moved, a compaction with no new input included (the moved bytes are left there, and
        // a file cut short can end on a symbol read from them): a reader past the data reads zeros, whatever pieces the
        // input came in. Otherwise the slack is as the last call left it (this runs every pass of the decoding loop).
        if compacts || take > 0 {
            // Unsafe: zeros after the data. Safe: the staging area has `stagingSlack` bytes past its capacity.
            unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        }
        return take
    }

    /// The byte at which the symbol loop stops: unrar's `ReadBorder`, but 2 bytes before the block's last, so that a
    /// two-literal entry never reads past the block's end (at least 18 of its bits are left there).
    var readBorder: Int {
        min(stagingData &- Self.symbolInput, blockStart &+ blockSize &- 3)
    }

    enum BlockState { case bulk, single, again, fileDone }

    /// At the read border: reads the next block's header and tables, decodes on a symbol at a time near the block's
    /// end, or ends the file. A block with no symbols (tables only, or empty) is used up as soon as it's read: `again`
    /// looks at the next (unrar's `while` at the read border).
    private mutating func advanceBlock() throws(BytesError) -> BlockState {
        if !headerPending {
            if !blockUsedUp {
                guard bits.bitPosition &>> 3 < stagingData else { throw .insufficientData }
                return .single
            }
            if lastBlock {
                fileDone = true
                return .fileDone
            }
            headerPending = true
        }
        // A header, byte-aligned.
        let start = (bits.bitPosition &+ 7) & ~7
        guard start &>> 3 &+ 2 < stagingData else { throw .insufficientData }
        unsafe bits.seek(toBitPosition: start, from: staging)
        let flags = Int(bits.read(bitCount: 8))
        let byteCount = ((flags &>> 3) & 3) &+ 1
        guard byteCount < 4 else { throw .invalidValue }
        let check = Int(bits.read(bitCount: 8))
        var size = 0
        for index in 0..<byteCount {
            size |= Int(bits.read(bitCount: 8)) &<< (8 &* index)
        }
        guard UInt8(truncatingIfNeeded: 0x5A ^ flags ^ size ^ (size &>> 8) ^ (size &>> 16)) == UInt8(check) else {
            throw .invalidValue
        }
        blockStart = bits.bitPosition &>> 3
        blockSize = size
        blockBitSize = (flags & 7) &+ 1
        lastBlock = flags & 0x40 != 0
        headerPending = false
        if flags & 0x80 != 0 {
            try readTables()
        }
        guard tablesRead else { throw .invalidValue }
        return blockUsedUp ? .again : .bulk
    }

    /// Whether the reader is past the current block's last bit.
    var blockUsedUp: Bool {
        bits.bitPosition >= (blockStart &+ blockSize &- 1) &* 8 &+ blockBitSize
    }

    /// Reads a block's tables (unrar's `ReadTables`).
    private mutating func readTables() throws(BytesError) {
        var levels = InlineArray<20, UInt8>(repeating: 0)
        var index = 0
        // Unsafe: refills from the staging area. Safe: `decode` staged the tables' input, or the input's end, and the
        // slack past it is zeros.
        unsafe bits.refill(from: staging)
        while index < 20 {
            if bits.bitCount < 16 { unsafe bits.refill(from: staging) }
            let length = UInt8(bits.read(bitCount: 4))
            if length == 15 {
                let zeros = Int(bits.read(bitCount: 4))
                if zeros == 0 {
                    levels[index] = 15
                    index &+= 1
                } else {
                    var run = zeros &+ 2
                    while run > 0 && index < 20 {
                        levels[index] = 0
                        index &+= 1
                        run &-= 1
                    }
                }
            } else {
                levels[index] = length
                index &+= 1
            }
        }
        let level = levelTable
        levels.span.withUnsafeBufferPointer { lengths in
            unsafe level.build(lengths: lengths.baseAddress!, entry: Self.plainEntry)
        }
        let distanceCount = extendedDistances ? 80 : 64
        // The tables keep their count until the next are read (a solid file whose flag differs uses the earlier ones).
        distanceSymbols = distanceCount
        let total = Self.mainSymbols &+ distanceCount &+ Self.alignSymbols &+ Self.lengthSymbols
        var lengths = InlineArray<450, UInt8>(repeating: 0)
        index = 0
        while index < total {
            if bits.bitCount < 32 { unsafe bits.refill(from: staging) }
            guard bits.bitPosition &>> 3 <= stagingData else { throw .insufficientData }
            var entry = unsafe CodeEntry(raw: level.primary[Int(bits.peek(bitCount: level.bits))])
            if entry.kindBits == CodeEntry.Kind.long.rawValue {
                entry = level.decodeLong(bits.bits)
            }
            bits.consume(bitCount: entry.bitCount)
            let number = entry.payload
            if number < 16 {
                lengths[index] = UInt8(number)
                index &+= 1
            } else if number < 18 {
                let run = number == 16 ? Int(bits.read(bitCount: 3)) &+ 3 : Int(bits.read(bitCount: 7)) &+ 11
                guard index > 0 else { throw .invalidValue }
                let previous = lengths[index &- 1]
                var left = run
                while left > 0 && index < total {
                    lengths[index] = previous
                    index &+= 1
                    left &-= 1
                }
            } else {
                let run = number == 18 ? Int(bits.read(bitCount: 3)) &+ 3 : Int(bits.read(bitCount: 7)) &+ 11
                var left = run
                while left > 0 && index < total {
                    lengths[index] = 0
                    index &+= 1
                    left &-= 1
                }
            }
        }
        guard bits.bitPosition &>> 3 <= stagingData else { throw .insufficientData }
        // Literal pairs cost a pass over the main lookup: worth it for long blocks only (as RAR4Decoder judges them).
        var run = position &- tablePosition
        if run < 0 { run &+= windowSize }
        let pairs = tablePosition < 0
            ? fileSize.map { $0 &- fileWritten >= Self.pairsMinimum } ?? true
            : run >= Self.pairsMinimum
        tablePosition = position
        let main = mainTable, distance = distanceTable, align = alignTable, length = lengthTable
        lengths.span.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            // Unsafe: the four tables' lengths, consecutive in `buffer`. Safe: all `total` of them are there.
            unsafe main.build(lengths: base, pairs: pairs, entry: Self.mainEntry)
            unsafe distance.build(lengths: base + Self.mainSymbols, entry: Self.distanceEntry)
            unsafe align.build(lengths: base + Self.mainSymbols + distanceCount, entry: Self.plainEntry)
            unsafe length.build(lengths: base + Self.mainSymbols + distanceCount + Self.alignSymbols, entry: Self.lengthEntry)
        }
        alignFlat = true
        for index in 0..<Self.alignSymbols where lengths[Self.mainSymbols &+ distanceCount &+ index] != 4 {
            alignFlat = false
        }
        tablesRead = true
    }

    /// An align or level symbol's entry: the symbol.
    static func plainEntry(_ symbol: Int) -> CodeEntry { CodeEntry(kind: .symbol, length: 0, payload: symbol) }

    /// A distance slot's entry: `extra` its extra bits; the payload's low 2 bits its base's top bits (the distance is 1,
    /// plus those shifted up by `extra`, plus the extra bits: slots 0–3 have none), its bits from 2 the length bonus
    /// every distance of the slot earns (one each past 0x100, 0x2000, 0x40000: past them exactly from 7, 12, and 17
    /// extra bits).
    static func distanceEntry(_ slot: Int) -> CodeEntry {
        guard slot >= 4 else { return CodeEntry(kind: .symbol, length: 0, extra: 0, payload: slot) }
        let extra = slot / 2 &- 1
        let bonus = (extra >= 7 ? 1 : 0) &+ (extra >= 12 ? 1 : 0) &+ (extra >= 17 ? 1 : 0)
        return CodeEntry(kind: .symbol, length: 0, extra: extra, payload: (2 | (slot & 1)) | bonus &<< 2)
    }

    /// A main symbol's entry: a literal, the filter, the last match, a previous distance, or a length slot.
    static func mainEntry(_ symbol: Int) -> CodeEntry {
        switch symbol {
        case ..<256: CodeEntry(kind: .symbol, length: 0, payload: symbol)
        case 256: CodeEntry(kind: .filter, length: 0, payload: 0)
        case 257: CodeEntry(kind: .repeatLast, length: 0, payload: 0)
        case ..<262: CodeEntry(kind: .repeatDistance, length: 0, payload: symbol &- 258)
        default: lengthEntry(symbol &- 262)
        }
    }

    /// A length slot's entry: its base and extra bits (unrar's `SlotToLength`).
    static func lengthEntry(_ slot: Int) -> CodeEntry {
        if slot < 8 { return CodeEntry(kind: .length, length: 0, extra: 0, payload: 2 &+ slot) }
        let extra = slot / 4 &- 1
        return CodeEntry(kind: .length, length: 0, extra: extra, payload: 2 &+ ((4 | (slot & 3)) &<< extra))
    }

    // MARK: The symbol loop

    /// Decodes symbols until the read border or the write border; with `single`, one symbol (near a block's end,
    /// where two-literal entries are split).
    private mutating func decodeSymbols(single: Bool) throws(BytesError) {
        // `decodeFast` stops when its next load would reach the read border: up to 8 bytes before the bit position
        // does, symbols there are decoded one at a time.
        if single || position >= windowSize &- Self.maximumMatch || bits.nextByte >= readBorder {
            try decodeOne()
        } else {
            try decodeFast()
        }
    }

    /// Symbols until the read border, the write border, or the last `maximumMatch` bytes of the window: there no match
    /// reaches the window's end, so the window's wrap and slow copies are left to ``decodeOne()`` (and the far matches
    /// that wrap back). As 7-Zip's loop: the state the common symbols use in registers, the rest in `self`.
    @inline(never)
    private mutating func decodeFast() throws(BytesError) {
        // Unsafe: the staging area, the window, and the tables' lookups as raw pointers for the loop. Safe: reads stay
        // within the staged data plus its slack (the read border), lookups within their tables (indices of their
        // widths), writes below `windowSize` less the longest match plus the slack past it.
        let staging = unsafe staging, window = unsafe windowBase
        let main = mainTable, distance = distanceTable, align = alignTable, length = lengthTable
        let mainLookup = unsafe main.primary, distanceLookup = unsafe distance.primary
        let alignLookup = unsafe align.primary, lengthLookup = unsafe length.primary
        let alignFlat = alignFlat, windowDone = firstWindowDone
        var bits = bits
        var position = position
        var d0 = distances.0
        defer {
            self.bits = bits
            self.position = position
            distances.0 = d0
        }
        let border = readBorder
        var room = writeBorder &- position
        if room <= 0 { room &+= windowSize }
        // Stops where the write border is a match away (unrar's check before each symbol), or the window's end is.
        let limit = min(position &+ room &- Self.maximumMatch, windowSize &- Self.maximumMatch)
        // Each symbol ends with the next symbol's entry looked up, then a refill: the refill's load, `rev`, and shift
        // stay off the chain from one lookup to the next. An unchecked refill leaves all 64 bits the stream's, and a
        // symbol consumes at most 47 after the last (a match's main code, length bits, and distance code with extra
        // bits below 4; or after the distance's refill, 32 bits and the align code), so at least 17 are the stream's
        // even where `bitCount` says fewer: the lookup reads `bits` directly. Unsafe: 8 bytes of staged input, before
        // the loop's check. Safe: `decodeSymbols` calls this only with `nextByte` before `readBorder`, so the 8 bytes
        // are staged data.
        unsafe bits.refill(from: staging)
        // Unsafe: a lookup entry. Safe: an 11-bit index into the main lookup's 2,048 entries.
        var entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
        // The read border by the reader's next load, which is ahead of its bit position (one compare, not three).
        symbols: while position < limit && bits.nextByte < border {
            // A literal first, by its kind's bits alone (0: a main table's plain symbols are its literals, never long).
            if entry.raw & 0xE0 == 0 {
                bits.consume(bitCount: entry.bitCount)
                // Unsafe: a byte into the window. Safe: `position` < `limit`.
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                position &+= 1
                // Unsafe: a lookup entry and 8 bytes of staged input. Safe: an index of the lookup's width; the reader
                // is a symbol's input past where the loop's check found it before the read border.
                entry = unsafe CodeEntry(raw: mainLookup[Int(bits.bits &>> UInt64(64 &- Self.mainBits))])
                unsafe bits.refill(from: staging)
                continue
            }
            pair: if entry.kindBits == CodeEntry.Kind.pair.rawValue {
                guard position &+ 1 != limit else {
                    // A pair whose second literal is where the loop stops: unrar decodes a literal a symbol, so its
                    // border check falls between them (the write-out then ends a byte earlier). The first alone.
                    entry = CodeEntry(kind: .symbol, length: entry.extra, payload: entry.payload & 0xFF)
                    break pair
                }
                bits.consume(bitCount: entry.bitCount)
                // Unsafe: two bytes into the window. Safe: `position` + 1 < `limit`.
                unsafe window.storeBytes(
                    of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self
                )
                position &+= 2
                // Unsafe: as the literal's.
                entry = unsafe CodeEntry(raw: mainLookup[Int(bits.bits &>> UInt64(64 &- Self.mainBits))])
                unsafe bits.refill(from: staging)
                continue
            }
            // Every other symbol ends at the bottom (a filter refills first, as it reads an unbounded header).
            symbol: do {
                if entry.kindBits == CodeEntry.Kind.long.rawValue {
                    entry = main.decodeLong(bits.bits)
                }
                bits.consume(bitCount: entry.bitCount)
                if entry.kindBits == CodeEntry.Kind.symbol.rawValue {
                    // A literal with a long code. Unsafe: a byte into the window. Safe: `position` < `limit`.
                    unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                    position &+= 1
                    break symbol
                }
                let matchLength: Int
                let matchDistance: Int
                switch entry.kindBits {
                case CodeEntry.Kind.length.rawValue:
                    // After the refill and the main code, 41 bits: the length's extra bits (9 at most) and the distance
                    // slot's code (15) without another.
                    var lengthValue = entry.payload &+ Int(bits.read(bitCount: entry.extra))
                    var slotEntry = unsafe CodeEntry(raw: distanceLookup[Int(bits.peek(bitCount: Self.distanceBits))])
                    if slotEntry.kindBits == CodeEntry.Kind.long.rawValue {
                        slotEntry = distance.decodeLong(bits.bits)
                    }
                    bits.consume(bitCount: slotEntry.bitCount)
                    // The slot's base, and the bonus its distances give the length (`distanceEntry`).
                    let extraBits = slotEntry.extra
                    var distanceValue = 1 &+ (slotEntry.payload & 3) &<< extraBits
                    lengthValue &+= slotEntry.payload &>> 2
                    if extraBits < 4 {
                        // 17 bits are left: enough for 3.
                        distanceValue &+= Int(bits.read(bitCount: extraBits))
                    } else {
                        unsafe bits.refill(from: staging)
                        if extraBits > 36 {
                            // Distances past 2^36 (algorithm 1's largest windows): two reads, then the align code.
                            let high = extraBits &- 4
                            let top = Int(bits.read(bitCount: high &- 32))
                            unsafe bits.refill(from: staging)
                            distanceValue &+= (top &<< 32 | Int(bits.read(bitCount: 32))) &<< 4
                            distanceValue &+= unsafe Self.alignSymbol(&bits, lookup: alignLookup, table: align)
                        } else if alignFlat {
                            // Every align code is 4 bits: the code is the symbol, read with the bits above it (36 at most,
                            // of the 56 the refill leaves).
                            distanceValue &+= Int(bits.read(bitCount: extraBits))
                        } else {
                            // At most 32 bits, leaving 24 for the align code.
                            distanceValue &+= Int(bits.read(bitCount: extraBits &- 4)) &<< 4
                            distanceValue &+= unsafe Self.alignSymbol(&bits, lookup: alignLookup, table: align)
                        }
                    }
                    distances.3 = distances.2
                    distances.2 = distances.1
                    distances.1 = d0
                    matchLength = lengthValue
                    matchDistance = distanceValue
                case CodeEntry.Kind.repeatDistance.rawValue:
                    switch entry.payload {
                    case 0: matchDistance = d0
                    case 1: matchDistance = distances.1; distances.1 = d0
                    case 2: matchDistance = distances.2; distances.2 = distances.1; distances.1 = d0
                    default: matchDistance = distances.3; distances.3 = distances.2; distances.2 = distances.1; distances.1 = d0
                    }
                    // 41 bits are left after the main code: the length code (15) and its extra bits (9).
                    var lengthEntry = unsafe CodeEntry(raw: lengthLookup[Int(bits.peek(bitCount: Self.lengthBits))])
                    if lengthEntry.kindBits == CodeEntry.Kind.long.rawValue {
                        lengthEntry = length.decodeLong(bits.bits)
                    }
                    bits.consume(bitCount: lengthEntry.bitCount)
                    matchLength = lengthEntry.payload &+ Int(bits.read(bitCount: lengthEntry.extra))
                case CodeEntry.Kind.repeatLast.rawValue:
                    guard lastLength != 0 else { break symbol }
                    matchLength = lastLength
                    matchDistance = d0
                case CodeEntry.Kind.filter.rawValue:
                    unsafe bits.refill(from: staging)
                    bits = readFilter(bits, at: position)
                    // A full queue: `decode` writes out before the next symbol. A reader at the read border leaves too:
                    // the refill below is the loop's check's, as a header can be longer than a symbol.
                    if heldFilter != nil || bits.nextByte >= border { break symbols }
                    // Refilled, then the next entry. Unsafe: 8 bytes of staged input and a lookup entry. Safe: the reader
                    // is before the read border; an index of the lookup's width.
                    unsafe bits.refill(from: staging)
                    entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
                    continue
                default:
                    throw .invalidValue
                }
                d0 = matchDistance
                lastLength = matchLength
                if matchDistance <= position {
                    // Unsafe: 16-byte moves within the window. Safe: the match ends before the window's end (`limit`),
                    // and the overrun and the history after the match are within the slack.
                    let saved = unsafe Self.history(window, after: position &+ matchLength, windowDone)
                    unsafe LZCopy.match(window + position, offset: matchDistance, count: matchLength)
                    unsafe Self.restore(saved, window, after: position &+ matchLength, windowDone)
                    position &+= matchLength
                } else {
                    position = unsafe Self.copyFar(
                        window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
                        windowDone: windowDone
                    )
                }
            }
            // Unsafe: a lookup entry and 8 bytes of staged input. Safe: an index of the lookup's width (at least 17 of
            // the bits read are the stream's, above); the reader is a symbol's input past where the loop's check found
            // it before the read border (`symbolInput` before the data's end).
            entry = unsafe CodeEntry(raw: mainLookup[Int(bits.bits &>> UInt64(64 &- Self.mainBits))])
            // Unsafe: a fresh read of staged bytes, debug only. Safe: as `streamBits` says.
            assert(
                unsafe Self.streamBits(staging, at: bits.bitPosition, count: Self.mainBits)
                    == bits.bits &>> UInt64(64 &- Self.mainBits),
                "the lookahead past bitCount isn't the stream's"
            )
            unsafe bits.refill(from: staging)
        }
    }

    /// An align code, after a refill (at least 24 bits).
    @unsafe @inline(__always)
    private static func alignSymbol(_ bits: inout BitRegister<MostSignificantFirst>, lookup: UnsafeMutablePointer<UInt32>, table: RARCodeTable) -> Int {
        // Unsafe: a lookup in the align table. Safe: the index has the table's width.
        var entry = unsafe CodeEntry(raw: lookup[Int(bits.peek(bitCount: alignBits))])
        if entry.kindBits == CodeEntry.Kind.long.rawValue {
            entry = table.decodeLong(bits.bits)
        }
        bits.consume(bitCount: entry.bitCount)
        return entry.payload
    }

    /// A match from before `position`'s place in the window: from the window's end (once it has wrapped), else zeros.
    @unsafe @inline(never)
    private static func copyFar(
        _ window: UnsafeMutableRawPointer, at position: Int, length: Int, distance: Int, windowSize: Int, windowDone: Bool
    ) -> Int {
        unsafe copy(
            window, at: position, length: length, distance: distance, windowSize: windowSize,
            safeWindow: windowSize &- maximumMatch, windowDone: windowDone
        )
    }

    /// One symbol, every case handled: near a block's end (two-literal entries split), at the write border (unrar
    /// decodes the symbol after its write-out whatever the room), and at the window's end (matches wrap).
    @inline(never)
    private mutating func decodeOne() throws(BytesError) {
        // Unsafe: the staging area, the window, and the tables' lookups as raw pointers for the loop. Safe: reads stay
        // within the staged data plus its slack (the read border), lookups within their tables (indices of their
        // widths), writes within the window plus its slack (`safeWindow`, or wrapping).
        let staging = unsafe staging, window = unsafe windowBase
        let main = mainTable, distance = distanceTable, align = alignTable, length = lengthTable
        let mainLookup = unsafe main.primary, distanceLookup = unsafe distance.primary
        let alignLookup = unsafe align.primary, lengthLookup = unsafe length.primary
        let windowSize = windowSize
        var bits = bits
        var position = position
        var (d0, d1, d2, d3) = distances
        var lastLength = lastLength
        var windowDone = firstWindowDone
        defer {
            self.bits = bits
            self.position = position
            distances = (d0, d1, d2, d3)
            self.lastLength = lastLength
            firstWindowDone = windowDone
        }
        let safeWindow = windowSize &- Self.maximumMatch
        do {
            // The window's wrap (unrar's loop top; matches' slow copies wrap on their own).
            if position >= windowSize {
                position &-= windowSize
                windowDone = true
            }
            unsafe bits.refill(from: staging)
            var entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
            if entry.kindBits == CodeEntry.Kind.long.rawValue {
                entry = main.decodeLong(bits.bits)
            } else if entry.kindBits == CodeEntry.Kind.pair.rawValue {
                // One symbol: the pair's first (its second may be past the block's end).
                entry = CodeEntry(kind: .symbol, length: entry.extra, payload: entry.payload & 0xFF)
            }
            bits.consume(bitCount: entry.bitCount)
            switch entry.kindBits {
            case CodeEntry.Kind.symbol.rawValue:
                // Unsafe: a byte into the window. Safe: `position` < `windowSize`.
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                position &+= 1
            case CodeEntry.Kind.length.rawValue:
                var matchLength = entry.payload &+ Int(bits.read(bitCount: entry.extra))
                // The distance: its slot, then extra bits, the low four through the align code.
                unsafe bits.refill(from: staging)
                var slotEntry = unsafe CodeEntry(raw: distanceLookup[Int(bits.peek(bitCount: Self.distanceBits))])
                if slotEntry.kindBits == CodeEntry.Kind.long.rawValue {
                    slotEntry = distance.decodeLong(bits.bits)
                }
                bits.consume(bitCount: slotEntry.bitCount)
                // The slot's base, and the bonus its distances give the length (`distanceEntry`).
                let extraBits = slotEntry.extra
                var matchDistance = 1 &+ (slotEntry.payload & 3) &<< extraBits
                matchLength &+= slotEntry.payload &>> 2
                if extraBits >= 4 {
                    if extraBits > 4 {
                        let high = extraBits &- 4
                        unsafe bits.refill(from: staging)
                        if high > 32 {
                            // Distances past 2^36 (algorithm 1's largest windows): two reads.
                            let top = Int(bits.read(bitCount: high &- 32))
                            unsafe bits.refill(from: staging)
                            matchDistance &+= (top &<< 32 | Int(bits.read(bitCount: 32))) &<< 4
                        } else {
                            matchDistance &+= Int(bits.read(bitCount: high)) &<< 4
                        }
                    }
                    unsafe bits.refill(from: staging)
                    var alignEntry = unsafe CodeEntry(raw: alignLookup[Int(bits.peek(bitCount: Self.alignBits))])
                    if alignEntry.kindBits == CodeEntry.Kind.long.rawValue {
                        alignEntry = align.decodeLong(bits.bits)
                    }
                    bits.consume(bitCount: alignEntry.bitCount)
                    matchDistance &+= alignEntry.payload
                } else {
                    matchDistance &+= Int(bits.read(bitCount: extraBits))
                }
                (d3, d2, d1, d0) = (d2, d1, d0, matchDistance)
                lastLength = matchLength
                let start = position
                position = unsafe Self.copy(
                    window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
                    safeWindow: safeWindow, windowDone: windowDone
                )
                if position < start { windowDone = true }
            case CodeEntry.Kind.repeatDistance.rawValue:
                let matchDistance: Int
                switch entry.payload {
                case 0: matchDistance = d0
                case 1: matchDistance = d1; d1 = d0
                case 2: matchDistance = d2; d2 = d1; d1 = d0
                default: matchDistance = d3; d3 = d2; d2 = d1; d1 = d0
                }
                d0 = matchDistance
                var lengthEntry = unsafe CodeEntry(raw: lengthLookup[Int(bits.peek(bitCount: Self.lengthBits))])
                if lengthEntry.kindBits == CodeEntry.Kind.long.rawValue {
                    lengthEntry = length.decodeLong(bits.bits)
                }
                bits.consume(bitCount: lengthEntry.bitCount)
                let matchLength = lengthEntry.payload &+ Int(bits.read(bitCount: lengthEntry.extra))
                lastLength = matchLength
                let start = position
                position = unsafe Self.copy(
                    window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
                    safeWindow: safeWindow, windowDone: windowDone
                )
                if position < start { windowDone = true }
            case CodeEntry.Kind.repeatLast.rawValue:
                if lastLength != 0 {
                    let start = position
                    position = unsafe Self.copy(
                        window, at: position, length: lastLength, distance: d0, windowSize: windowSize,
                        safeWindow: safeWindow, windowDone: windowDone
                    )
                    if position < start { windowDone = true }
                }
            case CodeEntry.Kind.filter.rawValue:
                unsafe bits.refill(from: staging)
                bits = readFilter(bits, at: position)
            default:
                throw .invalidValue
            }
        }
    }

    /// The `count` bits (1 through 57) at bit `position` of `staging`, read afresh: debug builds check a lookahead
    /// past `bitCount` against them. (Shared with `RAR4Decoder` and `LZXDecoder`.)
    @unsafe
    static func streamBits(_ staging: UnsafeRawPointer, at position: Int, count: Int) -> UInt64 {
        // Unsafe: an 8-byte load. Safe: `position` is the reader's bit position, behind its next load, whose 8 bytes
        // are within the staging area and its slack.
        let word = UInt64(bigEndian: unsafe staging.loadUnaligned(fromByteOffset: position &>> 3, as: UInt64.self))
        return (word &<< UInt64(position & 7)) &>> UInt64(64 &- count)
    }

    /// Copies a match (unrar's `CopyString`): distances before the stream's start, or past the window, give zeros.
    ///
    /// Static, taking values: as a method it took a copy of the decoder (264 bytes, a `memcpy` a match).
    ///
    /// - Returns: The position after the match. (Shared with `RAR4Decoder`, whose window works the same way.)
    @unsafe @inline(__always)
    static func copy(
        _ window: UnsafeMutableRawPointer, at position: Int, length: Int, distance: Int, windowSize: Int,
        safeWindow: Int, windowDone: Bool
    ) -> Int {
        if distance <= position {
            guard position < safeWindow else {
                return unsafe copySlowly(window, at: position, source: position &- distance, length: length, windowSize: windowSize)
            }
            // Unsafe: 16-byte moves within the window. Safe: the match ends before `windowSize`, and the overrun is
            // within the slack.
            let saved = unsafe history(window, after: position &+ length, windowDone)
            unsafe LZCopy.match(window + position, offset: distance, count: length)
            unsafe restore(saved, window, after: position &+ length, windowDone)
            return position &+ length
        }
        guard distance <= windowSize && windowDone else {
            return unsafe zeroFill(window, at: position, length: length, windowSize: windowSize)
        }
        let source = position &- distance &+ windowSize
        guard source < safeWindow && position < safeWindow else {
            return unsafe copySlowly(window, at: position, source: source, length: length, windowSize: windowSize)
        }
        // Unsafe: 16-byte moves forward from later in the window to earlier. Safe: the source is after the destination,
        // so each move reads bytes no earlier move wrote; both ranges and the overrun are within the window and its
        // slack.
        let saved = unsafe history(window, after: position &+ length, true)
        unsafe LZCopy.wild(window + position, window + source, length)
        unsafe restore(saved, window, after: position &+ length, true)
        return position &+ length
    }

    /// The 16 bytes after a match's end, which its copy's last 16-byte store may overwrite: on the window's later
    /// passes, the previous pass's bytes, which a later match of a distance within 16 of the window's size reads.
    ///
    /// - Precondition: 16 bytes are readable at `end` (the window's slack).
    @unsafe @inline(__always)
    static func history(_ window: UnsafeMutableRawPointer, after end: Int, _ windowDone: Bool) -> SIMD16<UInt8> {
        // Unsafe: a 16-byte load. Safe: the caller's precondition.
        windowDone ? unsafe window.loadUnaligned(fromByteOffset: end, as: SIMD16<UInt8>.self) : SIMD16()
    }

    /// Puts back what `history` saved.
    @unsafe @inline(__always)
    static func restore(_ saved: SIMD16<UInt8>, _ window: UnsafeMutableRawPointer, after end: Int, _ windowDone: Bool) {
        // Unsafe: a 16-byte store. Safe: as `history`'s load.
        if windowDone { unsafe window.storeBytes(of: saved, toByteOffset: end, as: SIMD16<UInt8>.self) }
    }

    /// A match a byte at a time, either end wrapping around the window.
    @unsafe @inline(never)
    private static func copySlowly(
        _ window: UnsafeMutableRawPointer, at position: Int, source: Int, length: Int, windowSize: Int
    ) -> Int {
        var position = position, source = source, left = length
        while left > 0 {
            // Unsafe: byte moves within the window. Safe: both positions are kept below `windowSize`.
            let byte = unsafe window.load(fromByteOffset: source, as: UInt8.self)
            unsafe window.storeBytes(of: byte, toByteOffset: position, as: UInt8.self)
            source &+= 1
            if source == windowSize { source = 0 }
            position &+= 1
            if position == windowSize { position = 0 }
            left &-= 1
        }
        return position
    }

    /// Zeros for a match before the stream's start, wrapping around the window.
    @unsafe @inline(never)
    private static func zeroFill(_ window: UnsafeMutableRawPointer, at position: Int, length: Int, windowSize: Int) -> Int {
        // Two clears (`memset`, vector stores), the second after the window wraps: a match is shorter than the window.
        // (No benchmark row reaches it: only distances before the window's first byte do.)
        var position = position, left = length
        while left > 0 {
            let run = min(left, windowSize &- position)
            // Unsafe: zeros into the window. Safe: `run` bytes from `position` end at `windowSize` at most.
            unsafe (window + position).initializeMemory(as: UInt8.self, repeating: 0, count: run)
            position &+= run
            if position == windowSize { position = 0 }
            left &-= run
        }
        return position
    }

    // MARK: Filters

    /// Reads a filter's fields (unrar's `ReadFilter`) and queues it (`AddFilter`), or holds it when the queue is full
    /// (the symbol loops stop, and `decode` writes out before adding it). The bit buffer must hold 56 bits.
    ///
    /// - Returns: The bit reader past the fields. (Taken and returned by value: an `inout` reader would live in memory
    ///   for the whole symbol loop.)
    @inline(never)
    private mutating func readFilter(_ bits: BitRegister<MostSignificantFirst>, at position: Int) -> BitRegister<MostSignificantFirst> {
        func data(_ bits: inout BitRegister<MostSignificantFirst>) -> Int {
            let count = Int(bits.read(bitCount: 2)) &+ 1
            var value = 0
            for index in 0..<count {
                value &+= Int(bits.read(bitCount: 8)) &<< (8 &* index)
            }
            return value
        }
        var bits = bits
        // (`start` is relative to `position` until the filter's added.)
        let start = data(&bits)
        // Unsafe: a refill from the staging area. Safe: the read border leaves the filter's bytes staged.
        unsafe bits.refill(from: staging)
        var length = data(&bits)
        if length > Self.maximumFilterBlock { length = 0 }
        let type = Int(bits.read(bitCount: 3))
        var channels = 0
        if type == 0 {
            channels = Int(bits.read(bitCount: 5)) &+ 1
        }
        let filter = RAR5Filter(
            kind: RAR5Filter.Kind(rawValue: UInt8(type)) ?? .unknown, channels: UInt8(channels), nextWindow: false,
            start: start, length: length
        )
        if filterCount >= Self.maximumFilters {
            // unrar writes out first (every 4 MiB, so the queue never fills from valid data), then drops the filters
            // if it's still full.
            heldFilter = filter
        } else {
            addFilter(filter, at: position)
        }
        return bits
    }

    /// Queues a filter whose start is relative to `position` (unrar's `AddFilter`, after any write-out).
    private mutating func addFilter(_ filter: RAR5Filter, at position: Int) {
        var filter = filter
        // A start a window or more ahead belongs to the window's next pass, while older data waits to be written.
        filter.nextWindow = written != position && wrapDown(written &- position) <= filter.start
        // (A remainder: a hostile start can be many windows past.)
        filter.start = (filter.start &+ position) % windowSize
        // Unsafe: a slot in the filter queue. Safe: `filterCount` < `maximumFilters` (`decode` empties a full queue).
        unsafe filters[filterCount] = filter
        filterCount &+= 1
    }

    // MARK: Write-out

    /// Starts a write-out (unrar's `UnpWriteBuf`) of what's decoded, from `written` to `position`.
    private mutating func beginWrite(_ reason: WriteReason) {
        writing = reason
        writeIndex = 0
        writeEntry = written
        writeFull = wrapDown(position &- written)
        writeStopped = false
        writeTail = false
    }

    /// Continues the write-out: unrar's `UnpWriteBuf` step by step, each step's output copied to `output` before the
    /// next (a filter's block reuses one buffer).
    ///
    /// - Returns: Whether it's done (and the next write border set); if not, `output` is full.
    private mutating func write(into output: inout OutputRawSpan) -> Bool {
        while true {
            guard drain(into: &output) else { return false }
            guard writeIndex < filterCount else { break }
            // Unsafe: the queue's filters. Safe: `writeIndex` < `filterCount`.
            let filter = unsafe filters[writeIndex]
            if filter.kind == .done {
                writeIndex &+= 1
                continue
            }
            if filter.nextWindow {
                // A start the write-out covers is this pass's.
                if wrapDown(filter.start &- writeEntry) <= writeFull {
                    unsafe filters[writeIndex].nextWindow = false
                }
                writeIndex &+= 1
                continue
            }
            let left = wrapDown(position &- written)
            guard wrapDown(filter.start &- written) < left else {
                writeIndex &+= 1
                continue
            }
            if written != filter.start {
                // The data before the block, then this filter again.
                writeArea(to: filter.start)
                continue
            }
            guard filter.length <= left else {
                // The block isn't all decoded: nothing past its start is written until it is.
                for later in writeIndex..<filterCount where unsafe filters[later].kind != .done {
                    unsafe filters[later].nextWindow = false
                }
                writeStopped = true
                break
            }
            if filter.length > 0 {
                let blockEnd = wrapUp(filter.start &+ filter.length)
                applyFilter(filter, blockEnd: blockEnd)
                unsafe filters[writeIndex].kind = .done
                written = blockEnd
            }
            writeIndex &+= 1
        }
        compactFilters()
        if !writeStopped && !writeTail {
            // The data after the last filter.
            writeArea(to: position)
            writeTail = true
        }
        guard drain(into: &output) else { return false }
        // The next write-out `maximumWrite` ahead, or where the unwritten data starts if that's nearer.
        writeBorder = wrapUp(position &+ min(windowSize, Self.maximumWrite))
        if writeBorder == position || written != position && wrapDown(written &- position) < wrapDown(writeBorder &- position) {
            writeBorder = written
        }
        return true
    }

    /// Drops written filters from the queue, keeping the order.
    private mutating func compactFilters() {
        var kept = 0
        for index in 0..<filterCount where unsafe filters[index].kind != .done {
            // Unsafe: moves within the queue. Safe: `kept` <= `index` < `filterCount`.
            unsafe filters[kept] = filters[index]
            kept &+= 1
        }
        filterCount = kept
    }

    /// Writes the window's bytes from `written` to `end` (unrar's `UnpWriteArea`): each contiguous part through
    /// `UnpWriteData`, which writes up to the file's size and counts the whole part, but neither once the size is
    /// reached. The bytes are copied to the caller by `drain`.
    private mutating func writeArea(to end: Int) {
        let size = wrapDown(end &- written)
        let first = end < written ? windowSize &- written : size
        let limit = fileSize ?? Int.max
        var copied = 0
        if first > 0 && fileWritten < limit {
            copied &+= min(first, limit &- fileWritten)
            fileWritten &+= first
        }
        let second = size &- first
        if second > 0 && fileWritten < limit {
            copied &+= min(second, limit &- fileWritten)
            fileWritten &+= second
        }
        // (What's copied is always a prefix: a part cut at the size ends the copying.)
        copyFrom = written
        copyCount = copied
        written = end
    }

    /// Copies what the write-out wrote to `output`: window bytes, then a filtered block.
    ///
    /// - Returns: Whether everything is copied.
    private mutating func drain(into output: inout OutputRawSpan) -> Bool {
        while copyCount > 0 {
            let count = min(copyCount, windowSize &- copyFrom, output.freeCapacity)
            guard count > 0 else { return false }
            // Unsafe: a view of window bytes. Safe: `copyFrom + count` <= `windowSize`; nothing is decoded until it's
            // copied.
            output.append(copying: unsafe RawSpan(_unsafeStart: windowBase + copyFrom, byteCount: count))
            copyFrom = wrapUp(copyFrom &+ count)
            copyCount &-= count
        }
        emitPending(into: &output)
        return pendingCount == 0
    }

    /// Copies a filter's block out of the window into `filterMemory` and applies the filter there (unrar's
    /// `ApplyFilter`); `emitPending` writes the result.
    private mutating func applyFilter(_ filter: RAR5Filter, blockEnd: Int) {
        let length = filter.length, start = filter.start
        let fileOffset = UInt32(truncatingIfNeeded: fileWritten)
        // Counted as written, the size not checked; for an unknown filter, nothing is written.
        fileWritten &+= length
        guard filter.kind != .unknown else { return }
        filterMemory.reserve(2 &* Self.maximumFilterBlock &+ 64, zeroed: false)
        // Unsafe: copies from the window into the filter memory. Safe: `length` <= 4 MiB fits; the window ranges are
        // within `windowSize`.
        let memory = unsafe filterMemory.base!
        if start < blockEnd || blockEnd == 0 {
            unsafe memory.copyMemory(from: windowBase + start, byteCount: length)
        } else {
            let first = windowSize &- start
            unsafe memory.copyMemory(from: windowBase + start, byteCount: first)
            unsafe (memory + first).copyMemory(from: windowBase, byteCount: blockEnd)
        }
        pendingStart = 0
        // Unsafe: the filter memory as a span. Safe: it holds `byteCount` bytes (`2 * maximumFilterBlock + 64`), and
        // nothing else uses it during the call.
        var span = unsafe MutableRawSpan(_unsafeStart: memory, byteCount: filterMemory.byteCount)
        switch filter.kind {
        case .e8, .e8e9:
            RARFilters.e8(&span, count: length, fileOffset: fileOffset, e9: filter.kind == .e8e9)
        case .arm:
            RARFilters.arm(&span, count: length, fileOffset: fileOffset)
        case .delta:
            RARFilters.delta(&span, count: length, outputAt: Self.maximumFilterBlock, channels: Int(filter.channels))
            pendingStart = Self.maximumFilterBlock
        case .unknown, .done:
            break
        }
        pendingCount = length
    }

    /// Copies the filtered block's next bytes, as many as `output` takes: all of it, past the file's size too (unrar's
    /// `UnpWrite` of a filter's output isn't limited by the size).
    private mutating func emitPending(into output: inout OutputRawSpan) {
        let count = min(pendingCount, output.freeCapacity)
        guard count > 0 else { return }
        // Unsafe: a view of the filtered block. Safe: `pendingStart + count` is within what `applyFilter` wrote.
        output.append(copying: unsafe RawSpan(_unsafeStart: filterMemory.base! + pendingStart, byteCount: count))
        pendingStart &+= count
        pendingCount &-= count
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension RAR5Decoder: @unchecked Sendable {}
