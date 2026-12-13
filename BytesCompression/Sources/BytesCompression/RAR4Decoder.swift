public import Bytes

// RAR 1.5–4.x's decoders ("RAR4"): the unpack versions a RAR 1.5–4.x file header states, one decoder for a file's
// packed data or a solid stream's files in turn (one window across them, as unrar's `Unpack` object), pushed in chunks
// of any size; output comes out in chunks the caller's buffer can take.
//
// Version 29 (RAR 2.9–4.x; 36–40 decode as 29, 7-Zip's rule): LZ blocks (`RAR4Decoder+LZ29.swift`), PPMd blocks
// (`RAR4Decoder+PPMd.swift`), and RarVM filters, of which the six standard programs (E8, E8E9, Itanium, delta, RGB,
// audio, recognized by their bytecode's length and CRC-32) run natively (`RAR4Decoder+Filters29.swift`) and any other
// program's block is dropped, as unrar 5+ drops it. Versions 15, 20, and 26 come later.
//
// Data is decoded into a ring window and copied out to the caller; filters are applied as their blocks are written
// out, never in the window. The write-out follows unrar's `UnpWriteBuf30` exactly: when it runs, what it writes, which
// filters wait, and the file offset each filter sees.
//
// Derived from unrar's `unpack30.cpp`, `rarvm.cpp`, `unpack.cpp`, and `unpackinline.cpp`. The unRAR licence: "UnRAR
// source code may be used in any software to handle RAR archives without limitations free of charge, but cannot be
// used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary.
// Distribution of modified UnRAR source code in separate form or as a part of other software is permitted, provided
// that full text of this paragraph, starting from "UnRAR source code" words, is included in license, or in
// documentation if license is not available, and in source code comments of resulting package."

/// A RAR 1.5–4.x file's decoding parameters, from its header.
public struct RAR4Parameters: Sendable, Hashable {
    /// The unpack version (the header's `UNP_VER`): 29 for RAR 2.9–4.x (36–40 decode as 29); 15, 20, and 26 for
    /// RAR 1.5–2.x.
    public var version: Int
    /// The dictionary size in bytes: 64 KiB shifted left by the header's dictionary bits.
    public var dictionarySize: Int

    /// Parameters from their values.
    ///
    /// - Parameters:
    ///   - version: The unpack version.
    ///   - dictionarySize: The dictionary size in bytes.
    @inlinable
    public init(version: Int, dictionarySize: Int) {
        self.version = version
        self.dictionarySize = dictionarySize
    }
}

/// A RAR 2.9 filter on unrar's stack (`PrgStack`): its block, its program's registers, and its kind.
struct RAR4Filter {
    /// The block's start in the window, and its length (unrar's `uint`).
    var start: Int
    var length: Int
    /// The program's registers R0, R1, and R4 (the standard programs read no others; R6 is set when it runs).
    var r0: UInt32
    var r1: UInt32
    var r4: UInt32
    /// The program it runs (an index in the filter table, unrar's `ParentFilter`).
    var parent: Int32
    var kind: RAR4FilterKind
    /// Whether the start, wrapped around the window, belongs to the window's next pass.
    var nextWindow: Bool
    /// Written out: unrar's `nullptr` in the stack.
    var applied: Bool
}

/// A RarVM program, recognized: one of the six standard filters, or `none` (any other program: its block is dropped).
package enum RAR4FilterKind: UInt8 {
    case none = 0, e8, e8e9, itanium, delta, rgb, audio
}

/// RAR 1.5–4.x's decoder for the archive layer: one file's packed data at a time, a solid stream's files in turn.
///
/// Start each file with ``reset(for:solid:decodedSize:maximumPPMdMemory:)`` (its header's ``RAR4Parameters``), then push its packed
/// data through ``transform(_:into:flush:)``, as a ``ByteTransform``, the last piece with `.finish`:
///
/// ```swift
/// var decoder = RAR4Decoder()
/// try decoder.reset(for: RAR4Parameters(version: 29, dictionarySize: 4 << 20), solid: false, decodedSize: size)
/// var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
/// repeat {
///     progress = try decoder.transform(packed[offset...], into: &room, flush: .finish)
///     offset += progress.consumed
///     // Write `progress.produced` bytes of `room`, then clear it.
/// } while progress.status != .finished
/// ```
///
/// **Where a file ends** is unrar's (`Unpack29`): at the end code (symbol 256, then `00` or `01`), or at the first
/// write-out that leaves more written than `decodedSize`, or where the reader passes the packed data's end (only known
/// at `.finish`, so a file's last 30 packed bytes wait for it). A file with an unknown size ends by its end code. As in
/// unrar, a filtered block is written whole, past the size too; a file that ends short of its stated size because its
/// data ran out throws ``BytesError/insufficientData``. Input is taken as exactly the file's packed data: `consumed`
/// counts what the decoder stages (up to 256 KiB ahead).
///
/// **Filters.** The six standard RarVM programs run natively, with unrar's limits and fallbacks; a block of any other
/// program (or one whose bytecode fails its XOR check) is dropped, writing nothing, as unrar 5 and later drop it:
/// ``droppedFilterBlocks`` counts them, so a file whose checksum then fails can be called unsupported rather than
/// damaged.
///
/// **Versions.** 29 (and 36–40, which decode as 29) is RAR 2.9's LZ and PPMd with filters (a PPMd model larger than
/// the stream's `ppmdLimit` throws ``BytesError/limitExceeded``); 20 and 26 are RAR 2.0's LZ and audio blocks; 15 is RAR
/// 1.5. A 1.5 or 2.0 file ends once `decodedSize` bytes are decoded (unrar's `Unpack20`/`Unpack15` loops, which
/// write every byte decoded, a last match past the size too), or where its data runs out.
///
/// Made once and reused: a solid stream's files continue its window (which can't grow within the stream: unrar's
/// rule), and a new stream reuses its memory. Decoding allocates nothing once the window is there, except the filters'
/// memory (256 KiB) the first time a filter runs, and a PPMd model the first time a block resets one that large (it
/// grows only; ``releaseMemory()`` frees it).
public struct RAR4Decoder: ~Copyable {
    // MARK: Limits and layout

    static var mainSymbols: Int { 299 }
    static var distanceSymbols: Int { 60 }
    static var lowDistanceSymbols: Int { 17 }
    static var repeatSymbols: Int { 28 }
    static var levelSymbols: Int { 20 }
    static var tableSymbols: Int { 404 }
    /// The longest LZ match, length bonuses included: unrar's `MAX3_INC_LZ_MATCH`, the write-out's margin.
    static var maximumMatch: Int { 0x104 }
    /// Positions this far from the window's end take the slow, wrapping copy (PPMd's matches reach 287 bytes).
    static var windowMargin: Int { 0x140 }
    /// The window's bytes past its size, for copies' 16-byte overruns and their saved history.
    static var windowSlack: Int { 0x200 }
    /// The smallest window unrar allocates (`MinAllocSize`).
    static var minimumWindow: Int { 0x40000 }
    /// The RarVM's memory (`VM_MEMSIZE`): filters' blocks are cut to it.
    static var filterMemorySize: Int { 0x40000 }
    /// The filter code a block's `VMCodeInp` holds (unrar's `BitInput::MAX_SIZE`).
    static var codeCapacity: Int { 0x8000 }
    /// Filters on the stack at once (`MAX3_UNPACK_FILTERS` + 1), and programs in the table.
    static var maximumFilters: Int { 8193 }
    /// Input staged at once, and the zeros past it the bit reader may load.
    static var stagingCapacity: Int { 1 << 18 }
    static var stagingSlack: Int { 64 }
    /// The most input tables take (20 level lengths, 404 code lengths of up to 15 + 7 bits).
    static var tablesInput: Int { 2048 }
    /// The input one symbol and its fields take at most: unrar's `ReadBorder` margin.
    static var symbolInput: Int { 30 }

    static var mainBits: Int { 11 }
    static var distanceBits: Int { 10 }
    static var lowDistanceBits: Int { 7 }
    static var repeatBits: Int { 8 }
    static var levelBits: Int { 7 }

    enum Layout {
        static let level = 0
        static let main = level + RARCodeTable.byteCount(bits: RAR4Decoder.levelBits, symbolCount: RAR4Decoder.levelSymbols)
        static let distance = main + RARCodeTable.byteCount(bits: RAR4Decoder.mainBits, symbolCount: RAR4Decoder.mainSymbols)
        static let lowDistance = distance
            + RARCodeTable.byteCount(bits: RAR4Decoder.distanceBits, symbolCount: RAR4Decoder.distanceSymbols)
        static let repeatLength = lowDistance
            + RARCodeTable.byteCount(bits: RAR4Decoder.lowDistanceBits, symbolCount: RAR4Decoder.lowDistanceSymbols)
        static let distanceBases = repeatLength
            + RARCodeTable.byteCount(bits: RAR4Decoder.repeatBits, symbolCount: RAR4Decoder.repeatSymbols)
        static let oldTable = distanceBases + 4 * 64
        static let staging = (oldTable + RAR4Decoder.tableSymbols + 63) & ~63
        static let code = (staging + RAR4Decoder.stagingCapacity + RAR4Decoder.stagingSlack + 63) & ~63
        static let program = code + RAR4Decoder.codeCapacity + 64
        static let programs = program + RAR4Decoder.codeCapacity
        static let oldLengths = (programs + RAR4Decoder.maximumFilters + 63) & ~63
        static let stack = oldLengths + 8 * RAR4Decoder.maximumFilters
        static let size = stack + MemoryLayout<RAR4Filter>.stride * RAR4Decoder.maximumFilters
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size)
    /// The window, with `windowSlack` bytes past `windowSize`.
    var window = GrowableWorkspace()
    /// The RarVM's memory: a filter's block and its output (made when the first filter runs, kept across streams as
    /// unrar keeps it: a filter reading past its block sees what the last one left).
    var filterMemory = GrowableWorkspace()
    /// Whether a filter has run since the last stream began (its memory then holds data to zero at the next).
    var filterMemoryUsed = false
    /// RAR 1.5 and 2.0: their state, and 2.0's audio tables (made at the first such file).
    var legacy = RAR4LegacyState()
    var legacyTables = GrowableWorkspace()
    /// RAR 2.9's PPMd blocks: the model, the escape character, and a sequence's sub-state (`RAR4Decoder+PPMd.swift`).
    var ppm = RAR4PPMdState()

    var windowSize = 0
    var mask = 0
    /// Where the next byte is decoded to (unrar's `UnpPtr`), and where write-out continues from (`WrPtr`).
    var position = 0
    var written = 0
    /// Whether the window has wrapped since the stream began: before it, a distance past `position` gives zeros.
    var firstWindowDone = false
    /// The four previous distances, most recent first (`Int.max`: none yet, a match there gives zeros).
    var distances: (Int, Int, Int, Int) = (Int.max, Int.max, Int.max, Int.max)
    var lastLength = 0
    /// The low distance repeated (unrar's `PrevLowDist`, `LowDistRepCount`).
    var previousLowDistance = 0
    var lowDistanceRepeats = 0
    /// unrar's `TablesRead3`: the next solid file continues with these tables.
    package internal(set) var tablesRead = false
    /// Where the last tables were read (the window position), or -1 before a file's first: whether the main table gets
    /// literal pairs.
    var tablePosition = -1

    /// The file's bytes written out so far (R6 for filters), and how many it has (`nil`: unknown).
    var fileWritten = 0
    var fileSize: Int?

    /// Input: `stagingData` bytes at the start of the staging area, the reader in it.
    var stagingData = 0
    var bits = BitRegister<MostSignificantFirst>()

    /// Work that comes before the next symbol: tables to read (at the file's start, or after an end-of-block code),
    /// or a filter's code being read.
    enum Pending: Equatable { case none, startTables, tables, code }
    var pending = Pending.none
    /// The filter code being read: its first byte, its length, and how many bytes are read.
    var codeFirstByte = 0
    var codeLength = 0
    var codeRead = 0
    /// The file is decoded (its end code, or an error that ends it as unrar's loop does).
    var fileDone = false
    /// The reader passed the packed data's end before the file ended.
    var ranOut = false
    /// Everything decoded is written out and the file is done.
    public internal(set) var isFinished = false

    /// The filter table (`Filters30`, `OldFilterLengths`, `LastFilter`) and the stack (`PrgStack`, compacted).
    var programCount = 0
    var lastFilter = 0
    var filterCount = 0

    /// Why a write-out (unrar's `UnpWriteBuf30`) runs, and what follows it.
    enum WriteReason { case border, end }
    var writing: WriteReason?
    var writeIndex = 0
    var writeStopped = false
    var writeTail = false
    /// The border's write-out is done for the symbol at `position`.
    var borderWritten = false
    /// The largest window made (unrar's `AllocWinSize`).
    var allocatedWindow = 0
    /// The window's and the PPMd model's memory held (for tests).
    package var heldWindowBytes: Int { allocatedWindow }
    package var heldModelBytes: Int {
        switch ppm.model {
        case let model?: model.allocated
        case nil: 0
        }
    }

    /// Window bytes written out but not yet copied to the caller: `copyCount` from `copyFrom`, wrapping.
    var copyFrom = 0
    var copyCount = 0
    /// A filter's output being copied out: its bytes in `filterMemory` at `pendingStart`, `pendingCount` left.
    var pendingStart = 0
    var pendingCount = 0

    /// Blocks of non-standard RarVM programs dropped (nothing written for them), since the decoder was made.
    public internal(set) var droppedFilterBlocks = 0
    /// Filters run, by kind (``RAR4FilterKind``'s raw values; `none` counts dropped blocks), since the decoder was made.
    package internal(set) var filterRuns = InlineArray<7, Int>(repeating: 0)

    /// The largest dictionary a file may state, and the largest PPMd model.
    public let maximumDictionarySize: Int
    public let maximumPPMdMemory: Int
    /// The largest PPMd model the current stream's blocks may ask for: what its first
    /// ``reset(for:solid:decodedSize:maximumPPMdMemory:)`` gave (``maximumPPMdMemory`` by default, never more).
    package internal(set) var ppmdLimit: Int
    /// The model the last block refused with ``BytesError/limitExceeded`` asked for (`MaxMB + 1` MiB), or 0 if none
    /// since the stream started: what a caller budgets before it starts the stream again with a larger limit.
    public internal(set) var requestedPPMdMemory = 0
    var parameters: RAR4Parameters?
    var decodedSize: Int?
    var memoryReleased = false

    /// A decoder with no window yet: the first ``reset(for:solid:decodedSize:maximumPPMdMemory:)`` makes it.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The largest dictionary a file may state (4 MiB, RAR4's largest, by default): a file
    ///     stating more fails with ``BytesError/limitExceeded`` before its window is made. The window is the
    ///     dictionary, at least 256 KiB.
    ///   - maximumPPMdMemory: The largest PPMd model a block may ask for (257 MiB, the most RAR 2.9 states, by default).
    public init(maximumDictionarySize: Int = 4 << 20, maximumPPMdMemory: Int = 257 << 20) {
        precondition(maximumDictionarySize >= 0 && maximumDictionarySize <= 1 << 32, "a dictionary limit outside 0...4 GiB")
        precondition(maximumPPMdMemory >= 0, "a negative PPMd memory limit")
        self.maximumDictionarySize = maximumDictionarySize
        self.maximumPPMdMemory = maximumPPMdMemory
        ppmdLimit = maximumPPMdMemory
        // unrar's `DDecode`: each distance slot's base.
        let bases = unsafe workspace.pointer(Layout.distanceBases, as: UInt32.self)
        let counts = [4, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 14, 0, 12]
        var distance: UInt32 = 0, slot = 0
        for (bitLength, count) in counts.enumerated() {
            for _ in 0..<count {
                // Unsafe: the bases' region. Safe: 60 slots of the 64 it holds.
                unsafe bases[slot] = distance
                slot &+= 1
                distance &+= 1 &<< UInt32(bitLength)
            }
        }
    }

    // MARK: Pointers

    // Unsafe: the regions of the workspace's layout and the window. Safe: each lives as long as `self`; every access
    // through them is checked against the region's size by the code that makes it.
    var staging: UnsafeMutableRawPointer { unsafe workspace.pointer(Layout.staging) }
    var windowBase: UnsafeMutableRawPointer { unsafe window.base! }
    var code: UnsafeMutablePointer<UInt8> { unsafe workspace.pointer(Layout.code, as: UInt8.self) }
    var program: UnsafeMutablePointer<UInt8> { unsafe workspace.pointer(Layout.program, as: UInt8.self) }
    var programs: UnsafeMutablePointer<RAR4FilterKind> { unsafe workspace.pointer(Layout.programs, as: RAR4FilterKind.self) }
    var oldLengths: UnsafeMutablePointer<Int> { unsafe workspace.pointer(Layout.oldLengths, as: Int.self) }
    var filters: UnsafeMutablePointer<RAR4Filter> { unsafe workspace.pointer(Layout.stack, as: RAR4Filter.self) }
    var oldTable: UnsafeMutablePointer<UInt8> { unsafe workspace.pointer(Layout.oldTable, as: UInt8.self) }
    var distanceBases: UnsafeMutablePointer<UInt32> { unsafe workspace.pointer(Layout.distanceBases, as: UInt32.self) }
    func table(_ offset: Int, bits: Int, symbols: Int) -> RARCodeTable {
        unsafe RARCodeTable(workspace.pointer(offset), bits: bits, symbolCount: symbols)
    }

    var levelTable: RARCodeTable { table(Layout.level, bits: Self.levelBits, symbols: Self.levelSymbols) }
    var mainTable: RARCodeTable { table(Layout.main, bits: Self.mainBits, symbols: Self.mainSymbols) }
    var distanceTable: RARCodeTable { table(Layout.distance, bits: Self.distanceBits, symbols: Self.distanceSymbols) }
    var lowDistanceTable: RARCodeTable {
        table(Layout.lowDistance, bits: Self.lowDistanceBits, symbols: Self.lowDistanceSymbols)
    }

    var repeatTable: RARCodeTable { table(Layout.repeatLength, bits: Self.repeatBits, symbols: Self.repeatSymbols) }

    // MARK: Starting a file

    /// Starts a file's packed data (unrar's `Init` and `UnpInitData`), making or growing the window as its dictionary
    /// needs.
    ///
    /// - Parameters:
    ///   - parameters: The file header's unpack version and dictionary size.
    ///   - solid: Whether the file continues the previous one's stream (window, distances, tables, filters). On a
    ///     decoder with no stream yet, it starts one, as unrar's does.
    ///   - decodedSize: The file's size, or `nil` if the header says it's unknown.
    ///   - maximumPPMdMemory: The largest PPMd model the stream's blocks may ask for (`ppmdLimit`), at most the
    ///     decoder's ``maximumPPMdMemory`` (`nil`: that). Taken when a stream starts (a file that isn't solid, or the
    ///     decoder's first); a solid file continues its stream's. A model kept from an earlier stream that's larger
    ///     is freed, so the decoder holds no more than the limit. A block asking for more throws
    ///     ``BytesError/limitExceeded`` before allocating, and ``requestedPPMdMemory`` says what it asked for. Negative
    ///     is a precondition failure.
    /// - Throws: ``BytesError/unsupported`` for an unpack version other than 15, 20, 26, 29, and 36–40; ``BytesError/limitExceeded`` for a dictionary over ``maximumDictionarySize`` (before anything is
    ///   allocated); ``BytesError/invalidValue`` for a negative dictionary or size, a solid file's window larger than
    ///   its stream's (unrar's `Init`), or a solid file after ``releaseMemory()``.
    public mutating func reset(
        for parameters: RAR4Parameters, solid: Bool, decodedSize: Int?, maximumPPMdMemory limit: Int? = nil
    ) throws(BytesError) {
        precondition((limit ?? 0) >= 0, "a negative PPMd memory limit")
        guard parameters.dictionarySize >= 0, (decodedSize ?? 0) >= 0 else { throw .invalidValue }
        let version = parameters.version
        guard version == 15 || version == 20 || version == 26 || version == 29 || (36...40).contains(version) else {
            throw .unsupported
        }
        guard parameters.dictionarySize <= maximumDictionarySize else { throw .limitExceeded }
        guard !(solid && memoryReleased) else { throw .invalidValue }
        // RAR4's dictionaries are powers of two; the window's arithmetic masks.
        var size = Self.minimumWindow
        while size < parameters.dictionarySize {
            size &<<= 1
        }
        let continuing = solid && windowSize > 0
        if continuing && size > allocatedWindow { throw .invalidValue }
        self.parameters = parameters
        self.decodedSize = decodedSize
        memoryReleased = false
        if !continuing {
            // The stream's PPMd limit; a kept model past it goes (`resize` only grows a model's block).
            ppmdLimit = min(limit ?? maximumPPMdMemory, maximumPPMdMemory)
            requestedPPMdMemory = 0
            if heldModelBytes > ppmdLimit &+ Self.ppmdModelSlack { ppm.model = nil }
            windowSize = size
            mask = size &- 1
            if size > allocatedWindow {
                window.reserve(size &+ Self.windowSlack, zeroed: false)
                allocatedWindow = size
            }
            distances = (Int.max, Int.max, Int.max, Int.max)
            lastLength = 0
            position = 0
            written = 0
            firstWindowDone = false
        }
        if !solid {
            // unrar's `UnpInitData30(false)`, `InitFilters30(false)`.
            tablesRead = false
            // Unsafe: the old table's region. Safe: `tableSymbols` bytes.
            unsafe oldTable.initialize(repeating: 0, count: Self.tableSymbols)
            programCount = 0
            lastFilter = 0
            ppm.startStream()
            if filterMemoryUsed, let memory = unsafe filterMemory.base {
                // A filter reading past its block sees zeros, not another stream's data (unrar's are undefined).
                unsafe memory.initializeMemory(as: UInt8.self, repeating: 0, count: Self.filterMemorySize &+ 64)
                filterMemoryUsed = false
            }
        }
        filterCount = 0
        writing = nil
        borderWritten = false
        copyCount = 0
        pendingCount = 0
        fileWritten = 0
        fileSize = decodedSize
        tablePosition = -1
        stagingData = 0
        bits = BitRegister<MostSignificantFirst>()
        pending = !solid || !tablesRead ? .startTables : .none
        fileDone = false
        ranOut = false
        isFinished = false
        // Unsafe: zeroing the slack at the staging area's start. Safe: within the workspace.
        unsafe staging.initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        legacy.version = version < 29 ? version : 0
        if version < 29 { resetLegacy(version: version, solid: solid, decodedSize: decodedSize) }
    }

    /// Starts a new stream with the last file's parameters and size (not solid), allocating nothing. Before any
    /// ``reset(for:solid:decodedSize:maximumPPMdMemory:)``, or after ``releaseMemory()``, it does nothing: decoding throws until one.
    public mutating func reset() {
        guard let parameters, !memoryReleased else { return }
        // Accepted once, so accepted again: the window is there.
        try? reset(for: parameters, solid: false, decodedSize: decodedSize, maximumPPMdMemory: ppmdLimit)
    }

    /// Gives back the window and the filters' memory, keeping the fixed tables and staging. Decoding then throws
    /// ``BytesError/invalidValue`` until ``reset(for:solid:decodedSize:maximumPPMdMemory:)`` starts a stream; a solid file can't continue
    /// the released one.
    public mutating func releaseMemory() {
        window.free()
        filterMemory.free()
        ppm.model = nil
        ppm.startStream()
        windowSize = 0
        allocatedWindow = 0
        isFinished = false
        memoryReleased = true
    }

    /// Whether decoding must stop for a write-out (unrar's check before each symbol): the window has room for less
    /// than the longest match before the unwritten data.
    @inline(__always) func atWriteBorder(_ position: Int) -> Bool {
        (written &- position) & mask <= Self.maximumMatch && written != position
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the file's next packed bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// It returns having staged all of `input` and needing more (``TransformStatus/needsInput``), with `output` full
    /// (``TransformStatus/needsOutput``), or with the file done and all of it delivered (``TransformStatus/finished``).
    /// A call given input or room makes progress unless it returns `.needsInput` with all of `input` consumed. The
    /// file's last 30 packed bytes (2 KiB before tables) wait for more input or `.finish`.
    ///
    /// Ended (`.finish`), a file whose data runs out decodes on as unrar's loop does until its reader is past the data,
    /// then throws ``BytesError/insufficientData``: `output` keeps the bytes written before the throw. Bytes decoded
    /// from past the data's end differ from unrar's: unrar reads what its reused input buffer last held, this decoder
    /// reads zeros.
    ///
    /// - Parameters:
    ///   - input: Packed data; what isn't consumed must be passed again.
    ///   - output: Receives the file's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for corrupt tables, or with no stream started (before
    ///   ``reset(for:solid:decodedSize:maximumPPMdMemory:)``, or after ``releaseMemory()``); ``BytesError/limitExceeded`` for a PPMd
    ///   block's model larger than `ppmdLimit`.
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
        assert(status != .needsInput, "RAR4Decoder asked for input after its end")
        guard status != .needsInput else { throw .insufficientData }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes from `input` into `output` until one of them runs out, the file ends, or (`inputEnded` false) the input
    /// it has isn't enough to go on: unrar's `Unpack29` loop, step by step.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        guard windowSize > 0 else { throw .invalidValue }
        if legacy.version != 0 { return try decodeLegacy(input, inputEnded: inputEnded, into: &output) }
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
                case .end:
                    isFinished = true
                    if ranOut, let fileSize, fileWritten < fileSize { throw .insufficientData }
                    return (consumed, .finished)
                }
                continue
            }
            if fileDone {
                beginWrite(.end)
                continue
            }
            consumed &+= stage(input.extracting(droppingFirst: consumed))
            // The data ends only once all of the input is staged (the staging area can be full before).
            let ended = inputEnded && consumed == input.byteCount
            if pending != .none {
                // Tables or a filter's code: they come before the next symbol, and before its write-out check.
                guard try continuePending(inputEnded: ended) else {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                continue
            }
            if ppm.active {
                // A PPMd block (`RAR4Decoder+PPMd.swift`): the same loop top, its own symbols.
                guard decodePPMd(inputEnded: ended) else {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                continue
            }
            // unrar's loop top: the window's wrap, the read border, the write border.
            if position >= windowSize {
                position &-= windowSize
                firstWindowDone = true
            }
            var single = false
            let byte = bits.bitPosition &>> 3
            if byte > stagingData &- Self.symbolInput {
                if !ended {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                // unrar's `UnpReadBuf30` fails once the reader is past the data: the loop ends.
                if byte > stagingData {
                    ranOut = true
                    fileDone = true
                    continue
                }
                single = true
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
            // `decodeFast` stops when its next load would reach the read border: up to 8 bytes before the bit position
            // does, symbols there are decoded one at a time.
            if single || position >= windowSize &- Self.windowMargin || bits.nextByte >= stagingData &- Self.symbolInput {
                try decodeOne()
            } else {
                try decodeFast()
            }
            borderWritten = false
        }
        return (consumed, .finished)
    }

    /// Copies `input` into the staging area after the unread bytes, moving them to the front once they're past its
    /// middle, and zeros the slack after them.
    ///
    /// - Returns: How many bytes of `input` were staged.
    mutating func stage(_ input: RawSpan) -> Int {
        let byte = min(bits.bitPosition &>> 3, stagingData)
        if byte > Self.stagingCapacity / 2 {
            // Unsafe: a move within the staging area. Safe: both ranges are inside it (`byte` <= `stagingData`).
            unsafe staging.copyMemory(from: staging + byte, byteCount: stagingData &- byte)
            bits.nextByte &-= byte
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
        // Always, compacted or not: a reader past the data reads zeros, whatever the pieces the input came in.
        // Unsafe: zeros after the data. Safe: the staging area has `stagingSlack` bytes past its capacity.
        unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        return take
    }

    /// Tables, or a filter's code, read once enough input is staged.
    ///
    /// - Returns: Whether it's done; `false` when it needs more input (never when `inputEnded`).
    private mutating func continuePending(inputEnded: Bool) throws(BytesError) -> Bool {
        let byte = bits.bitPosition &>> 3
        switch pending {
        case .none:
            return true
        case .startTables, .tables:
            if !inputEnded && stagingData &- byte < Self.tablesInput { return false }
            if pending == .startTables && inputEnded && stagingData == 0 {
                // No packed data at all (an empty file stored compressed): unrar's table read fails, and nothing is
                // written.
                pending = .none
                isFinished = true
                fileDone = true
                return true
            }
            let atStart = pending == .startTables
            pending = .none
            if try !readTables() {
                // unrar: a table read that fails ends the file (at the start, without a write-out).
                if atStart { isFinished = true }
                ranOut = bits.bitPosition &>> 3 > stagingData
                fileDone = true
            }
            return true
        case .code:
            // Unsafe: the staging area and the code buffer. Safe: the reader stays within the staged data plus its
            // slack (checked before each byte), the code within its capacity.
            let staging = unsafe staging, code = unsafe code
            // Reloaded at the reader: a wait for input below can leave the register holding zeros from past the data
            // staged then, which the bytes staged since replace.
            unsafe bits.seek(toBitPosition: bits.bitPosition, from: staging)
            while codeRead < codeLength {
                if (bits.bitPosition &+ 7) &>> 3 >= stagingData {
                    if !inputEnded { return false }
                    if bits.bitPosition &>> 3 > stagingData && codeRead < codeLength &- 1 {
                        // Past the data before the last byte: unrar's `ReadVMCode` fails, ending the file (the last byte it
                        // reads anyway, past the data).
                        pending = .none
                        ranOut = true
                        fileDone = true
                        return true
                    }
                }
                if bits.bitCount < 8 { unsafe bits.refill(from: staging) }
                let value = UInt8(truncatingIfNeeded: bits.read(bitCount: 8))
                // unrar's `VMCodeInp` holds the first 32 KiB.
                if codeRead < Self.codeCapacity { unsafe code[codeRead] = value }
                codeRead &+= 1
            }
            pending = .none
            if !addFilter(firstByte: codeFirstByte, codeSize: codeLength) { fileDone = true }
            return true
        }
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension RAR4Decoder: @unchecked Sendable {}
