public import Bytes

// StuffIt X's Brimstone method (algorithm 0): Dmitry Shkarin's PPMd variant G with StuffIt's changes.
//
// The stream: one byte, the model's memory as a power of two (exponent at most 31); one byte, the model's maximum
// order; then the range coder's bytes. The decoded size comes from the container (StuffIt X's element); without one,
// an escape out of the order-0 context ends the stream.
//
// Brimstone's differences from variant G as PPMd's author published it: the range coder's bottom is 2^16 (not
// 2^15); the order-0 context starts with frequency 2 for bytes below 0x80 (1 above) and an escape total of 385; and
// the sub-allocator has no reserved area at the bottom of its memory (variant G's keeps 128 × 128 units there).
//
// The model lives in one block: 12-byte units (contexts, and vectors of 6-byte states) allocated from both ends, and
// references between them are 32-bit offsets from the block's start (0 is none: the block's first unit is never
// allocated and stays zero). When the block is full the model restarts. The input drives only which symbols are chosen,
// and every symbol path a stream can take is one an encoder could have taken, so the model's invariants hold for any
// input and every offset it follows is one it made; the loops that rely on those invariants are bounded anyway, and debug
// builds check every access against the block.
//
// Written from the format as XADMaster's PPMd sources read it (`VariantG.c`, `Context.c`, `RangeCoder.c`,
// `SubAllocatorBrimstone.c`: format knowledge; the code is this module's own), checked against the CRC-32s StuffIt X
// archives store and against file names `lsar` lists from their catalogs.

/// StuffIt X's Brimstone decoder (PPMd variant G with Brimstone's allocator and coder), for one stream at a time.
///
/// Start each stream with ``reset(decodedSize:)``, then push its bytes (the two parameter bytes first) through
/// ``transform(_:into:flush:)``, the last with `.finish`.
///
/// **Memory.** A stream names its model's size (up to 2 GiB); one larger than ``maximumMemory`` throws
/// ``BytesError/limitExceeded`` before anything is allocated. The model's block is allocated when a stream's first
/// bytes arrive and kept for the next stream that fits in it; the tables and 64 KiB of staged input are allocated at
/// creation. Decoding allocates nothing.
///
/// **The stated size.** With a size, output stops there; a stream whose end escape comes first finishes short, for the
/// container's size and CRC checks to judge. Without one, the end escape ends the stream.
@safe
public struct StuffItBrimstoneDecoder: ~Copyable {
    // MARK: Constants

    /// The largest model memory a stream can ask for: 2^31 bytes.
    public static var defaultMaximumMemory: Int { 1 << 31 }
    /// The maximum orders accepted: PPMd's 2–64.
    public static var orders: ClosedRange<Int> { 2...64 }

    static var unitSize: UInt32 { 12 }
    static var maxFrequency: UInt32 { 124 }
    static var indexCount: Int { 38 }
    static var binScale: UInt32 { 1 << 14 }
    static var interval: UInt32 { 1 << 7 }
    static var periodBits: UInt32 { 7 }
    /// The block's first unit: offset 0 is "none", so the heap starts a unit in.
    static var heapStart: UInt32 { 12 }
    static var stagingCapacity: Int { 1 << 16 }
    /// The dummy SEE context's index, after the 43 × 8 real ones.
    static var dummySEE: Int { 344 }

    /// The tables' and staging area's layout in `tables`.
    enum Layout {
        static let binarySumm = 0 // 128 × 16 UInt16
        static let see = binarySumm + 128 * 16 * 2 // 345 × (summ UInt16, shift UInt8, count UInt8)
        static let freeList = see + 352 * 4 // 38 UInt32
        static let stateList = freeList + 40 * 4 // 256 UInt32 (`makeRoot`'s states)
        static let symbolStates = stateList + 256 * 4 // 256 UInt32 (`decodeSymbol2`'s unmasked states)
        static let charMask = symbolStates + 256 * 4 // 256
        static let ns2BSIndex = charMask + 256 // 256
        static let ns2Index = ns2BSIndex + 256 // 256
        static let indexToUnits = ns2Index + 256 // 38
        static let unitsToIndex = indexToUnits + 64 // 128
        static let expEscape = unitsToIndex + 128 // 16
        static let staging = expEscape + 64
        static let size = staging + StuffItBrimstoneDecoder.stagingCapacity
    }

    // MARK: State

    /// The most model memory a stream may ask for.
    public let maximumMemory: Int
    let tables: CodecWorkspace
    /// The model's block, and where it starts (the tables' base until a stream allocates the block: never accessed).
    var block = GrowableWorkspace()
    var memory: UnsafeMutableRawPointer
    var memoryBytes = 0

    var decodedSize: Int?
    var produced = 0
    /// The stream's two parameter bytes are read and its model started.
    var started = false
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// The range decoder (Subbotin's carry-less one, shared with RAR's PPMd), reading the staging area.
    var coder: CarrylessRangeDecoder<BrimstoneRangeBottom>

    // Input: `stagingData` bytes staged, read up to `position`; a read past them returns 0 and sets `overrun` (the
    // coder's input).
    var stagingData: Int {
        @inline(__always) get { coder.input.count }
        @inline(__always) set { coder.input.count = newValue }
    }

    var position: Int {
        @inline(__always) get { coder.input.position }
        @inline(__always) set { coder.input.position = newValue }
    }

    var overrun: Bool {
        @inline(__always) get { coder.input.overrun }
        @inline(__always) set { coder.input.overrun = newValue }
    }

    // The model (contexts and states as offsets into the block).
    var maxOrder = 0
    var subAllocatorSize: UInt32 = 0
    var lowUnit: UInt32 = 0
    var highUnit: UInt32 = 0
    var minContext: UInt32 = 0
    var medContext: UInt32 = 0
    var maxContext: UInt32 = 0
    var foundState: UInt32 = 0
    var orderFall = 0
    var initEscape: UInt32 = 0
    var scale: UInt32 = 0
    var escapeCount: UInt8 = 1
    var lastMaskIndex = 0
    var previousSuccess: UInt32 = 0

    /// Creates a decoder, allocating its tables and staging area (about 75 KiB).
    ///
    /// - Parameter maximumMemory: The most model memory a stream may ask for (streams ask for 2^n bytes, n ≤ 31).
    /// - Precondition: `maximumMemory` isn't negative.
    public init(maximumMemory: Int = StuffItBrimstoneDecoder.defaultMaximumMemory) {
        precondition(maximumMemory >= 0, "A negative memory limit")
        self.maximumMemory = maximumMemory
        tables = CodecWorkspace(byteCount: Layout.size, zeroed: true)
        unsafe memory = tables.base
        // Unsafe: the staging area's start, inside the tables this decoder owns for its life.
        coder = unsafe CarrylessRangeDecoder(input: UnsafeRawPointer(tables.pointer(Layout.staging)))
        // Index2Units: 1–4, 6–12 by 2, 15–24 by 3, 28–128 by 4; Units2Index its inverse, rounding up.
        var units = 0
        for index in 0..<Self.indexCount {
            units += index < 4 ? 1 : index < 8 ? 2 : index < 12 ? 3 : 4
            setTableU8(Layout.indexToUnits, index, UInt8(units))
        }
        var index = 0
        for k in 0..<128 {
            if Int(tableU8(Layout.indexToUnits, index)) < k + 1 { index += 1 }
            setTableU8(Layout.unitsToIndex, k, UInt8(index))
        }
        for i in 0..<256 {
            let bs = i < 6 ? 2 * i : i < 50 ? 12 : 14
            setTableU8(Layout.ns2BSIndex, i, UInt8(bs))
            let ns = i < 4 ? i : i < 12 ? 4 + ((i - 4) >> 1) : i < 44 ? 8 + ((i - 12) >> 2) : 16 + ((i - 44) >> 3)
            setTableU8(Layout.ns2Index, i, UInt8(ns))
        }
        let expEscape: [UInt8] = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]
        for (i, value) in expEscape.enumerated() {
            setTableU8(Layout.expEscape, i, value)
        }
    }

    /// Starts a new stream of `decodedSize` bytes, or of unknown size (ended by its end escape).
    ///
    /// - Parameter decodedSize: The stream's decoded size, as its container states it; `nil` if unknown.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int?) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        produced = 0
        started = false
        isFinished = false
        stagingData = 0
        position = 0
        overrun = false
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the stream's next bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// The input is staged (all of it, up to 64 KiB a call); symbols are decoded only while the staged bytes hold the
    /// most one can take, so the stream's last bytes wait for `.finish`.
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the decoded bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for a malformed stream (a memory exponent over 31, an order outside
    ///   ``orders``, a model too small to start, or data no model state explains); ``BytesError/limitExceeded`` for a
    ///   stream needing more memory than ``maximumMemory``.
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

    /// The most input one symbol can read: four bytes per range-coder step, a step per order and one more.
    var symbolInput: Int { CarrylessRangeDecoder<BrimstoneRangeBottom>.symbolInput(maxOrder: maxOrder) }

    /// Decodes until the input or the output runs out or the stream ends.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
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
            if !started {
                if !allStaged && available < 6 {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                try start()
                if overrun { throw .insufficientData }
                continue
            }
            if output.freeCapacity == 0 { return (consumed, .needsOutput) }
            if !allStaged && available < symbolInput {
                if consumed < input.byteCount { continue }
                return (consumed, .needsInput)
            }
            let limit = allStaged ? Int.max : stagingData &- symbolInput
            var count = output.freeCapacity
            if let decodedSize { count = min(count, decodedSize &- produced) }
            let (written, ended) = try output.withFreeCapacity(byteCount: count) { span, written throws(BytesError) -> (Int, Bool) in
                try span.withUnsafeMutableBytes { buffer throws(BytesError) -> (Int, Bool) in
                    // Unsafe: the output's free room (`count` > 0 bytes, so a base address).
                    let result = try unsafe decodeRun(into: buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count, positionLimit: limit)
                    written = result.0
                    return result
                }
            }
            produced &+= written
            if overrun { throw .insufficientData }
            if ended {
                isFinished = true
                return (consumed, .finished)
            }
        }
    }

    /// Decodes up to `count` bytes into `output`, each symbol only while `position` is at most `positionLimit`.
    ///
    /// - Returns: The bytes written, and whether the stream's end escape was read.
    @unsafe
    mutating func decodeRun(into output: UnsafeMutablePointer<UInt8>, count: Int, positionLimit: Int) throws(BytesError) -> (Int, Bool) {
        var written = 0
        // A read past the input's end stops the run (the caller throws): decoding zeros would only make garbage.
        while written < count && position <= positionLimit && !overrun {
            let byte = try nextByte()
            if byte < 0 { return (written, true) }
            // Unsafe: a store into the output. Safe: `written` is below `count`, the room the caller gave.
            unsafe output[written] = UInt8(truncatingIfNeeded: byte)
            written &+= 1
        }
        return (written, false)
    }

    /// Moves what's left of the staging area to its start once half is read, then stages as much of `input` as fits.
    ///
    /// - Returns: The bytes of `input` staged.
    mutating func stage(_ input: RawSpan) -> Int {
        // Unsafe: the staging area's start (pointer arithmetic within the tables).
        let staging = unsafe tables.pointer(Layout.staging)
        if position >= Self.stagingCapacity / 2 || (input.byteCount > 0 && position > 0 && stagingData == Self.stagingCapacity) {
            // Unsafe: a move within the staging area. Safe: `position..<stagingData` is staged.
            unsafe staging.copyMemory(from: staging + position, byteCount: stagingData &- position)
            stagingData &-= position
            position = 0
        }
        let count = min(input.byteCount, Self.stagingCapacity &- stagingData)
        guard count > 0 else { return 0 }
        input.extracting(first: count).withUnsafeBytes { bytes in
            // Unsafe: copying into the staging area. Safe: `count` bytes fit before its capacity.
            unsafe (staging + stagingData).copyMemory(from: bytes.baseAddress!, byteCount: count)
        }
        stagingData &+= count
        return count
    }

    /// Reads the parameter bytes, allocates the model's block (or keeps the last), and starts the model and coder.
    mutating func start() throws(BytesError) {
        let exponent = Int(readByte())
        let order = Int(readByte())
        if overrun { throw .insufficientData }
        guard exponent <= 31, Self.orders.contains(order) else { throw .invalidValue }
        let size = 1 << exponent
        guard size <= maximumMemory else { throw .limitExceeded }
        let needed = Int(Self.heapStart) + size + Int(Self.unitSize)
        if block.byteCount < needed {
            block.reserve(needed, zeroed: false)
        }
        // Unsafe: the block's base. Safe: just reserved (at least `needed` bytes), owned by this decoder.
        unsafe memory = block.base!
        memoryBytes = block.byteCount
        // Unsafe: zeroing the "none" unit. Safe: the block's first 12 bytes.
        unsafe memory.initializeMemory(as: UInt8.self, repeating: 0, count: Int(Self.heapStart))
        maxOrder = order
        subAllocatorSize = UInt32(size)
        escapeCount = 1
        foundState = 0
        initEscape = 0
        lastMaskIndex = 0
        scale = 0
        try restartModel()
        // Brimstone doesn't check the first code (7-Zip's RAR decoder does).
        _ = coder.start()
        started = true
    }

    // MARK: The range decoder

    @inline(__always)
    mutating func readByte() -> UInt32 {
        coder.input.readByte()
    }

    /// Divides the range into `total` parts and returns the part the code is in (unbounded for a corrupt stream).
    @inline(__always)
    mutating func currentCount(_ total: UInt32) throws(BytesError) -> UInt32 {
        guard coder.isDivisible(total) else { throw .invalidValue }
        return coder.threshold(total)
    }

    /// Narrows the range to `lowCount..<highCount` of the last count's parts and normalizes, to at least 2^16.
    @inline(__always)
    mutating func removeSubRange(_ lowCount: UInt32, _ highCount: UInt32) throws(BytesError) {
        coder.decode(lowCount, highCount &- lowCount)
        coder.normalize()
        // A range of 0 never widens again: only a corrupt stream (and no model state) gets there.
        guard coder.range != 0 else { throw .invalidValue }
    }

    // MARK: The block's accesses

    @inline(__always)
    func check(_ offset: UInt32, _ width: Int) {
        assert(Int(offset) + width <= memoryBytes, "Brimstone access outside its block")
    }

    @inline(__always)
    func u8(_ offset: UInt32) -> UInt32 {
        check(offset, 1)
        // Unsafe: a load from the block. Safe: `offset` is one the model made, inside the block (its invariants;
        // checked in debug builds).
        return UInt32(unsafe memory.load(fromByteOffset: Int(offset), as: UInt8.self))
    }

    @inline(__always)
    func setU8(_ offset: UInt32, _ value: UInt32) {
        check(offset, 1)
        // Unsafe and safe as `u8`: a store inside the block.
        unsafe memory.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt8.self)
    }

    @inline(__always)
    func u16(_ offset: UInt32) -> UInt32 {
        check(offset, 2)
        // Unsafe and safe as `u8` (unaligned: states are 6 bytes).
        return UInt32(unsafe memory.loadUnaligned(fromByteOffset: Int(offset), as: UInt16.self))
    }

    @inline(__always)
    func setU16(_ offset: UInt32, _ value: UInt32) {
        check(offset, 2)
        // Unsafe and safe as `u8`.
        unsafe memory.storeBytes(of: UInt16(truncatingIfNeeded: value), toByteOffset: Int(offset), as: UInt16.self)
    }

    @inline(__always)
    func u32(_ offset: UInt32) -> UInt32 {
        check(offset, 4)
        // Unsafe and safe as `u8` (unaligned).
        return unsafe memory.loadUnaligned(fromByteOffset: Int(offset), as: UInt32.self)
    }

    @inline(__always)
    func setU32(_ offset: UInt32, _ value: UInt32) {
        check(offset, 4)
        // Unsafe and safe as `u8`.
        unsafe memory.storeBytes(of: value, toByteOffset: Int(offset), as: UInt32.self)
    }

    /// Copies a 6-byte state.
    @inline(__always)
    func copyState(to destination: UInt32, from source: UInt32) {
        let first = u32(source), second = u16(source &+ 4)
        setU32(destination, first)
        setU16(destination &+ 4, second)
    }

    /// Swaps two states.
    @inline(__always)
    func swapStates(_ a: UInt32, _ b: UInt32) {
        let first = (u32(a), u16(a &+ 4))
        copyState(to: a, from: b)
        setU32(b, first.0)
        setU16(b &+ 4, first.1)
    }

    // A context (12 bytes): LastStateIndex, Flags, SummFreq (2), States (4), Suffix (4). A one-state context's state
    // is the 6 bytes at offset 2 (over SummFreq and States).
    @inline(__always) func lastStateIndex(_ context: UInt32) -> Int { Int(u8(context)) }
    @inline(__always) func setLastStateIndex(_ context: UInt32, _ value: Int) { setU8(context, UInt32(truncatingIfNeeded: value)) }
    @inline(__always) func flags(_ context: UInt32) -> UInt32 { u8(context &+ 1) }
    @inline(__always) func setFlags(_ context: UInt32, _ value: UInt32) { setU8(context &+ 1, value) }
    @inline(__always) func summFreq(_ context: UInt32) -> UInt32 { u16(context &+ 2) }
    @inline(__always) func setSummFreq(_ context: UInt32, _ value: UInt32) { setU16(context &+ 2, value) }
    @inline(__always) func states(_ context: UInt32) -> UInt32 { u32(context &+ 4) }
    @inline(__always) func setStates(_ context: UInt32, _ value: UInt32) { setU32(context &+ 4, value) }
    @inline(__always) func suffix(_ context: UInt32) -> UInt32 { u32(context &+ 8) }
    @inline(__always) func setSuffix(_ context: UInt32, _ value: UInt32) { setU32(context &+ 8, value) }
    @inline(__always) func oneState(_ context: UInt32) -> UInt32 { context &+ 2 }
    /// The context's states: none for a placeholder (flagged) context.
    @inline(__always) func numberOfStates(_ context: UInt32) -> Int { flags(context) != 0 ? 0 : lastStateIndex(context) &+ 1 }

    // A state (6 bytes): Symbol, Freq, Successor (4).
    @inline(__always) func symbol(_ state: UInt32) -> UInt32 { u8(state) }
    @inline(__always) func setSymbol(_ state: UInt32, _ value: UInt32) { setU8(state, value) }
    @inline(__always) func freq(_ state: UInt32) -> UInt32 { u8(state &+ 1) }
    @inline(__always) func setFreq(_ state: UInt32, _ value: UInt32) { setU8(state &+ 1, value) }
    @inline(__always) func successor(_ state: UInt32) -> UInt32 { u32(state &+ 2) }
    @inline(__always) func setSuccessor(_ state: UInt32, _ value: UInt32) { setU32(state &+ 2, value) }

    // MARK: The tables

    @inline(__always)
    func tableU8(_ table: Int, _ index: Int) -> UInt8 {
        // Unsafe: a load from the tables. Safe: callers index within the table (`Layout`; masked where the model
        // derives the index).
        unsafe tables.base.load(fromByteOffset: table &+ index, as: UInt8.self)
    }

    @inline(__always)
    func setTableU8(_ table: Int, _ index: Int, _ value: UInt8) {
        // Unsafe and safe as `tableU8`.
        unsafe tables.base.storeBytes(of: value, toByteOffset: table &+ index, as: UInt8.self)
    }

    @inline(__always)
    func tableU16(_ table: Int, _ index: Int) -> UInt32 {
        // Unsafe and safe as `tableU8`.
        UInt32(unsafe tables.base.load(fromByteOffset: table &+ index &* 2, as: UInt16.self))
    }

    @inline(__always)
    func setTableU16(_ table: Int, _ index: Int, _ value: UInt32) {
        // Unsafe and safe as `tableU8`.
        unsafe tables.base.storeBytes(of: UInt16(truncatingIfNeeded: value), toByteOffset: table &+ index &* 2, as: UInt16.self)
    }

    @inline(__always)
    func tableU32(_ table: Int, _ index: Int) -> UInt32 {
        // Unsafe and safe as `tableU8`.
        unsafe tables.base.load(fromByteOffset: table &+ index &* 4, as: UInt32.self)
    }

    @inline(__always)
    func setTableU32(_ table: Int, _ index: Int, _ value: UInt32) {
        // Unsafe and safe as `tableU8`.
        unsafe tables.base.storeBytes(of: value, toByteOffset: table &+ index &* 4, as: UInt32.self)
    }

    @inline(__always) func charMask(_ symbol: UInt32) -> UInt8 { tableU8(Layout.charMask, Int(symbol & 0xFF)) }
    @inline(__always) func setCharMask(_ symbol: UInt32, _ value: UInt8) { setTableU8(Layout.charMask, Int(symbol & 0xFF), value) }

    /// Clears the masks: every symbol unmasked, the escape count back to 1.
    mutating func clearMask() {
        escapeCount = 1
        // Unsafe: zeroing the mask. Safe: its 256 bytes in the tables.
        unsafe tables.pointer(Layout.charMask).initializeMemory(as: UInt8.self, repeating: 0, count: 256)
    }

    // MARK: The sub-allocator (Brimstone's)

    @inline(__always) func indexToUnits(_ index: Int) -> UInt32 { UInt32(tableU8(Layout.indexToUnits, index)) }
    @inline(__always) func unitsToIndex(_ units: Int) -> Int { Int(tableU8(Layout.unitsToIndex, (units &- 1) & 127)) }
    @inline(__always) func indexToBytes(_ index: Int) -> UInt32 { Self.unitSize &* indexToUnits(index) }

    mutating func insertNode(_ node: UInt32, _ index: Int) {
        setU32(node, tableU32(Layout.freeList, index))
        setTableU32(Layout.freeList, index, node)
    }

    mutating func removeNode(_ index: Int) -> UInt32 {
        let node = tableU32(Layout.freeList, index)
        setTableU32(Layout.freeList, index, u32(node))
        return node
    }

    mutating func splitBlock(_ block: UInt32, _ oldIndex: Int, _ newIndex: Int) {
        var pointer = block &+ indexToBytes(newIndex)
        var difference = Int(indexToUnits(oldIndex)) &- Int(indexToUnits(newIndex))
        let index = unitsToIndex(difference)
        if Int(indexToUnits(index)) != difference {
            insertNode(pointer, index &- 1)
            pointer &+= indexToBytes(index &- 1)
            difference &-= Int(indexToUnits(index &- 1))
        }
        insertNode(pointer, unitsToIndex(difference))
    }

    /// 0 when there's no room.
    mutating func allocContext() -> UInt32 {
        if highUnit > lowUnit {
            highUnit &-= Self.unitSize
            return highUnit
        }
        return allocUnits(1)
    }

    /// 0 when there's no room.
    mutating func allocUnits(_ count: Int) -> UInt32 {
        let index = unitsToIndex(count)
        if tableU32(Layout.freeList, index) != 0 { return removeNode(index) }
        let bytes = indexToBytes(index)
        if highUnit &- lowUnit >= bytes {
            let units = lowUnit
            lowUnit &+= bytes
            return units
        }
        var i = index &+ 1
        while i < Self.indexCount {
            if tableU32(Layout.freeList, i) != 0 {
                let units = removeNode(i)
                splitBlock(units, i, index)
                return units
            }
            i &+= 1
        }
        return 0
    }

    /// Moves `count` units to a block of `count + 1` if their size class changes; 0 when there's no room.
    mutating func expandUnits(_ old: UInt32, _ count: Int) -> UInt32 {
        let oldIndex = unitsToIndex(count)
        guard oldIndex != unitsToIndex(count &+ 1) else { return old }
        let new = allocUnits(count &+ 1)
        if new != 0 {
            copyUnits(to: new, from: old, bytes: indexToBytes(oldIndex))
            insertNode(old, oldIndex)
        }
        return new
    }

    mutating func shrinkUnits(_ old: UInt32, _ oldCount: Int, _ newCount: Int) -> UInt32 {
        let oldIndex = unitsToIndex(oldCount)
        let newIndex = unitsToIndex(newCount)
        if oldIndex == newIndex { return old }
        if tableU32(Layout.freeList, newIndex) != 0 {
            let new = removeNode(newIndex)
            copyUnits(to: new, from: old, bytes: indexToBytes(newIndex))
            insertNode(old, oldIndex)
            return new
        }
        splitBlock(old, oldIndex, newIndex)
        return old
    }

    func copyUnits(to destination: UInt32, from source: UInt32, bytes: UInt32) {
        check(destination, Int(bytes))
        check(source, Int(bytes))
        // Unsafe: a copy within the block. Safe: both are blocks the allocator made, at least `bytes` long (checked
        // in debug builds); distinct blocks don't overlap.
        unsafe (memory + Int(destination)).copyMemory(from: memory + Int(source), byteCount: Int(bytes))
    }

    // MARK: The model

    /// A new context with no suffix; 0 when there's no room.
    mutating func newContext() -> UInt32 {
        let context = allocContext()
        if context != 0 {
            setLastStateIndex(context, 0)
            setFlags(context, 0)
            setSuffix(context, 0)
        }
        return context
    }

    /// A new context under `suffixContext`, reached from its `suffixState`, with `firstState` (when not 0) as its state;
    /// 0 when there's no room.
    mutating func newContext(childOf suffixContext: UInt32, from suffixState: UInt32, firstState: UInt32) -> UInt32 {
        let context = allocContext()
        if context != 0 {
            setLastStateIndex(context, 0)
            setFlags(context, 0)
            setSuffix(context, suffixContext)
            setSuccessor(suffixState, context)
            if firstState != 0 { copyState(to: oneState(context), from: firstState) }
        }
        return context
    }

    mutating func restartModel() throws(BytesError) {
        for index in 0..<Self.indexCount {
            setTableU32(Layout.freeList, index, 0)
        }
        lowUnit = Self.heapStart
        highUnit = Self.heapStart &+ Self.unitSize &* (subAllocatorSize / Self.unitSize)
        clearMask()
        previousSuccess = 0
        orderFall = 1

        maxContext = newContext()
        guard maxContext != 0 else { throw .invalidValue }
        setLastStateIndex(maxContext, 255)
        setSummFreq(maxContext, 385)
        let rootStates = allocUnits(128)
        guard rootStates != 0 else { throw .invalidValue }
        setStates(maxContext, rootStates)
        for symbol in 0..<UInt32(256) {
            let state = rootStates &+ symbol &* 6
            setSymbol(state, symbol)
            setFreq(state, symbol < 0x80 ? 2 : 1)
            setSuccessor(state, 0)
        }
        var state = rootStates
        var order = 1
        while true {
            maxContext = newContext(childOf: maxContext, from: state, firstState: 0)
            guard maxContext != 0 else { throw .invalidValue }
            if order == maxOrder { break }
            state = oneState(maxContext)
            setSymbol(state, 0)
            setFreq(state, 1)
            order &+= 1
        }
        setFlags(maxContext, 1)
        minContext = suffix(maxContext)
        medContext = minContext

        let initialBinaryEscapes: InlineArray<16, UInt16> = [
            0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x5FFB, 0x5545, 0x63D1, 0x5D9D,
            0x64A1, 0x5ABC, 0x6632, 0x6051, 0x68F6, 0x549B, 0x6BCA, 0x3AB0,
        ]
        for i in 0..<128 {
            for k in 0..<16 {
                setTableU16(Layout.binarySumm, i &* 16 &+ k, Self.binScale &- UInt32(initialBinaryEscapes[k]) / UInt32(i &+ 2))
            }
        }
        for i in 0..<43 {
            for k in 0..<8 {
                setSEE(i &* 8 &+ k, summ: UInt32(4 &* i &+ 10) << 3, shift: 3, count: 3)
            }
        }
        setSEE(Self.dummySEE, summ: 0, shift: UInt8(Self.periodBits), count: 0)
    }

    // A SEE context: summ (2), shift, count.
    @inline(__always) func seeSumm(_ see: Int) -> UInt32 { tableU16(Layout.see, see &* 2) }
    @inline(__always) func setSeeSumm(_ see: Int, _ value: UInt32) { setTableU16(Layout.see, see &* 2, value) }
    @inline(__always) func seeShift(_ see: Int) -> UInt8 { tableU8(Layout.see, see &* 4 &+ 2) }
    @inline(__always) func seeCount(_ see: Int) -> UInt8 { tableU8(Layout.see, see &* 4 &+ 3) }

    func setSEE(_ see: Int, summ: UInt32, shift: UInt8, count: UInt8) {
        setSeeSumm(see, summ)
        setTableU8(Layout.see, see &* 4 &+ 2, shift)
        setTableU8(Layout.see, see &* 4 &+ 3, count)
    }

    /// The SEE context's mean (at least 1), taken from its sum, as an escape frequency (10 bits).
    @inline(__always)
    mutating func seeMeanMasked(_ see: Int) -> UInt32 {
        let summ = seeSumm(see)
        let mean = summ >> UInt32(seeShift(see))
        setSeeSumm(see, summ &- mean)
        let masked = mean & 0x3FF
        return masked == 0 ? 1 : masked
    }

    @inline(__always)
    mutating func updateSEE(_ see: Int) {
        let shift = seeShift(see)
        guard UInt32(shift) < Self.periodBits else { return }
        let count = seeCount(see) &- 1
        if count == 0 {
            setSeeSumm(see, seeSumm(see) &* 2)
            setSEE(see, summ: seeSumm(see), shift: shift &+ 1, count: UInt8(truncatingIfNeeded: 3 << Int(shift)))
        } else {
            setTableU8(Layout.see, see &* 4 &+ 3, count)
        }
    }

    // MARK: Symbols

    /// The next byte: 0–255, or −1 at the end escape (out of the order-0 context).
    @inline(__always)
    mutating func nextByte() throws(BytesError) -> Int {
        if numberOfStates(minContext) != 1 {
            try decodeSymbol1()
        } else {
            try decodeBinarySymbol()
        }
        while foundState == 0 {
            repeat {
                orderFall &+= 1
                minContext = suffix(minContext)
                if minContext == 0 { return -1 }
            } while lastStateIndex(minContext) == lastMaskIndex
            try decodeSymbol2()
        }
        let byte = Int(symbol(foundState))
        let next = successor(foundState)
        if orderFall == 0, next != 0, flags(next) == 0 {
            minContext = next
            medContext = next
        } else {
            try updateModel()
            if escapeCount == 0 { clearMask() }
        }
        return byte
    }

    @inline(__always)
    mutating func decodeBinarySymbol() throws(BytesError) {
        let context = minContext
        let state = oneState(context)
        let column = Int(previousSuccess) &+ Int(tableU8(Layout.ns2BSIndex, lastStateIndex(suffix(context))))
        let index = Int((freq(state) &- 1) & 127) &* 16 &+ column
        let probability = tableU16(Layout.binarySumm, index)
        let count = try currentCount(Self.binScale)
        if count < probability {
            try removeSubRange(0, probability)
            previousSuccess = 1
            foundState = state
            let f = freq(state)
            if f < 128 { setFreq(state, f &+ 1) }
            setTableU16(Layout.binarySumm, index, probability &+ Self.interval &- ((probability &+ 32) >> 7))
        } else {
            try removeSubRange(probability, Self.binScale)
            previousSuccess = 0
            foundState = 0
            lastMaskIndex = 0
            setCharMask(symbol(state), escapeCount)
            let updated = probability &- ((probability &+ 32) >> 7)
            setTableU16(Layout.binarySumm, index, updated)
            initEscape = UInt32(tableU8(Layout.expEscape, Int((updated >> 10) & 15)))
        }
    }

    @inline(__always)
    mutating func decodeSymbol1() throws(BytesError) {
        let context = minContext
        scale = summFreq(context)
        let first = states(context)
        let firstCount = freq(first)
        let count = try currentCount(scale)
        if count < firstCount {
            try removeSubRange(0, firstCount)
            previousSuccess = 2 &* firstCount > scale ? 1 : 0
            foundState = first
            setFreq(first, firstCount &+ 4)
            setSummFreq(context, scale &+ 4)
            if firstCount &+ 4 > Self.maxFrequency { rescale(context) }
            return
        }
        var highCount = firstCount
        previousSuccess = 0
        let last = lastStateIndex(context)
        var state = first
        var i = 1
        while i <= last {
            state &+= 6
            let f = freq(state)
            highCount &+= f
            if highCount > count {
                try removeSubRange(highCount &- f, highCount)
                update1(context, state)
                return
            }
            i &+= 1
        }
        guard highCount < scale else { throw .invalidValue }
        try removeSubRange(highCount, scale)
        lastMaskIndex = last
        foundState = 0
        state = first
        i = 0
        while i <= last {
            setCharMask(symbol(state), escapeCount)
            state &+= 6
            i &+= 1
        }
    }

    @inline(__always)
    mutating func update1(_ context: UInt32, _ state: UInt32) {
        let f = freq(state) &+ 4
        setFreq(state, f)
        setSummFreq(context, summFreq(context) &+ 4)
        if f > freq(state &- 6) {
            swapStates(state, state &- 6)
            foundState = state &- 6
            if f > Self.maxFrequency { rescale(context) }
        } else {
            foundState = state
        }
    }

    mutating func decodeSymbol2() throws(BytesError) {
        let context = minContext
        let last = lastStateIndex(context)
        let difference = last &- lastMaskIndex
        let see: Int
        if last != 255 {
            let suffixLast = lastStateIndex(suffix(context))
            var index = Int(tableU8(Layout.ns2Index, (difference &- 1) & 255)) &* 8
            if difference < suffixLast &- last { index &+= 1 }
            if summFreq(context) < 11 &* UInt32(truncatingIfNeeded: numberOfStates(context)) { index &+= 2 }
            if lastMaskIndex &+ 1 > difference { index &+= 4 }
            see = index
            scale = seeMeanMasked(see)
        } else {
            scale = 1
            see = Self.dummySEE
        }
        // The unmasked states, in order, and their total.
        var state = states(context)
        let end = state &+ UInt32(truncatingIfNeeded: last &+ 1) &* 6
        var total: UInt32 = 0
        var n = 0
        while n < difference {
            while charMask(symbol(state)) == escapeCount {
                state &+= 6
                guard state < end else { throw .invalidValue }
            }
            guard state < end else { throw .invalidValue }
            total &+= freq(state)
            setTableU32(Layout.symbolStates, n, state)
            state &+= 6
            n &+= 1
        }
        scale &+= total
        let count = try currentCount(scale)
        if count < total {
            var i = 0
            var chosen = tableU32(Layout.symbolStates, 0)
            var highCount = freq(chosen)
            while highCount <= count && i &+ 1 < n {
                i &+= 1
                chosen = tableU32(Layout.symbolStates, i)
                highCount &+= freq(chosen)
            }
            try removeSubRange(highCount &- freq(chosen), highCount)
            updateSEE(see)
            update2(context, chosen)
        } else {
            try removeSubRange(total, scale)
            lastMaskIndex = last
            setSeeSumm(see, seeSumm(see) &+ scale)
            for i in 0..<n {
                setCharMask(symbol(tableU32(Layout.symbolStates, i)), escapeCount)
            }
        }
    }

    @inline(__always)
    mutating func update2(_ context: UInt32, _ state: UInt32) {
        foundState = state
        let f = freq(state) &+ 4
        setFreq(state, f)
        setSummFreq(context, summFreq(context) &+ 4)
        if f > Self.maxFrequency { rescale(context) }
        escapeCount &+= 1
    }

    /// Halves the context's frequencies (keeping them sorted), drops states that reach 0, and makes the first state
    /// the found one.
    mutating func rescale(_ context: UInt32) {
        var first = states(context)
        let n = lastStateIndex(context) &+ 1
        setFreq(foundState, freq(foundState) &+ 4)
        var escapeFrequency = Int(summFreq(context)) &+ 4
        let adder: UInt32 = orderFall == 0 ? 0 : 1
        var sum: UInt32 = 0
        for i in 0..<n {
            let state = first &+ UInt32(i) &* 6
            let f = freq(state)
            escapeFrequency &-= Int(f)
            let halved = (f &+ adder) >> 1
            setFreq(state, halved)
            sum &+= halved
            if i > 0, halved > freq(state &- 6) {
                // Move it up until the list is sorted.
                let saved = (u32(state), u16(state &+ 4))
                var j = i &- 1
                while j > 0, halved > freq(first &+ UInt32(j &- 1) &* 6) {
                    j &-= 1
                }
                var k = i
                while k > j {
                    copyState(to: first &+ UInt32(k) &* 6, from: first &+ UInt32(k &- 1) &* 6)
                    k &-= 1
                }
                let target = first &+ UInt32(j) &* 6
                setU32(target, saved.0)
                setU16(target &+ 4, saved.1)
            }
        }
        if freq(first &+ UInt32(n &- 1) &* 6) == 0 {
            var zeros = 1
            while zeros < n, freq(first &+ UInt32(n &- 1 &- zeros) &* 6) == 0 {
                zeros &+= 1
            }
            escapeFrequency &+= zeros
            let last = (n &- 1 &- zeros) & 0xFF
            setLastStateIndex(context, last)
            if last == 0 {
                let symbol = u8(first)
                var f = freq(first)
                let next = successor(first)
                repeat {
                    f = (f &+ 1) >> 1
                    escapeFrequency >>= 1
                } while escapeFrequency > 1
                freeUnits(first, (n &+ 1) >> 1)
                foundState = oneState(context)
                setSymbol(foundState, symbol)
                setFreq(foundState, f)
                setSuccessor(foundState, next)
                return
            }
            let n0 = (n &+ 1) >> 1, n1 = (last &+ 2) >> 1
            if n0 != n1 {
                first = shrinkUnits(first, n0, n1)
                setStates(context, first)
            }
        }
        setSummFreq(context, sum &+ UInt32(truncatingIfNeeded: (escapeFrequency &+ 1) >> 1))
        foundState = states(context)
    }

    mutating func freeUnits(_ block: UInt32, _ count: Int) {
        insertNode(block, unitsToIndex(count))
    }

    /// Adds the found symbol to the contexts escaped from, and makes or moves to its successor.
    mutating func updateModel() throws(BytesError) {
        let found = foundState
        let foundSymbol = symbol(found)
        let foundFreq = freq(found)
        let foundSuccessor = successor(found)
        var state: UInt32 = 0
        if foundFreq < Self.maxFrequency / 4, suffix(minContext) != 0 {
            let context = suffix(minContext)
            if numberOfStates(context) != 1 {
                state = states(context)
                if symbol(state) != foundSymbol {
                    let end = state &+ UInt32(truncatingIfNeeded: lastStateIndex(context) &+ 1) &* 6
                    repeat {
                        state &+= 6
                        guard state < end else { throw .invalidValue }
                    } while symbol(state) != foundSymbol
                    if freq(state) >= freq(state &- 6) {
                        swapStates(state, state &- 6)
                        state &-= 6
                    }
                }
                if freq(state) < 7 &* Self.maxFrequency / 8 {
                    setFreq(state, freq(state) &+ 2)
                    setSummFreq(context, summFreq(context) &+ 2)
                }
            } else {
                state = oneState(context)
                if freq(state) < 32 { setFreq(state, freq(state) &+ 1) }
            }
        }

        let successor: UInt32
        var skipCount = 0
        if orderFall == 0 {
            guard try makeRoot(skipCount: 2, state: 0) else { return try restartAfterFilling() }
            minContext = foundSuccessor
            medContext = foundSuccessor
            return
        }
        orderFall &-= 1
        if orderFall == 0 {
            successor = foundSuccessor
            skipCount = 1
        } else {
            successor = newContext()
            guard successor != 0 else { return try restartAfterFilling() }
            setFlags(successor, 1)
        }
        if flags(maxContext) == 1 {
            setSymbol(oneState(maxContext), foundSymbol)
            setSuccessor(oneState(maxContext), successor)
        }

        let minimum = numberOfStates(minContext)
        let s0 = Int(summFreq(minContext)) &- minimum &- (Int(foundFreq) &- 1)
        var current = medContext
        while current != minContext {
            guard current != 0 else { throw .invalidValue }
            let count = numberOfStates(current)
            if count != 1 {
                guard count != 0 else { throw .invalidValue }
                if count & 1 == 0 {
                    let moved = expandUnits(states(current), count >> 1)
                    guard moved != 0 else { return try restartAfterFilling() }
                    setStates(current, moved)
                }
                if 4 &* count <= minimum, summFreq(current) <= 8 &* UInt32(count) { setSummFreq(current, summFreq(current) &+ 2) }
                if 2 &* count < minimum { setSummFreq(current, summFreq(current) &+ 1) }
            } else {
                let moved = allocUnits(1)
                guard moved != 0 else { return try restartAfterFilling() }
                copyState(to: moved, from: oneState(current))
                setStates(current, moved)
                let f = freq(moved)
                setFreq(moved, f < Self.maxFrequency / 4 &- 1 ? f &* 2 : Self.maxFrequency &- 4)
                setSummFreq(current, freq(moved) &+ initEscape &+ (minimum > 3 ? 1 : 0))
            }
            let cf = 2 &* foundFreq &* (summFreq(current) &+ 6)
            let sf = UInt32(truncatingIfNeeded: s0) &+ summFreq(current)
            let newFreq: UInt32
            if cf < 6 &* sf {
                newFreq = cf >= 4 &* sf ? 3 : cf > sf ? 2 : 1
                setSummFreq(current, summFreq(current) &+ 3)
            } else {
                newFreq = cf >= 15 &* sf ? 7 : cf >= 12 &* sf ? 6 : cf >= 9 &* sf ? 5 : 4
                setSummFreq(current, summFreq(current) &+ newFreq)
            }
            let new = states(current) &+ UInt32(count) &* 6
            setSuccessor(new, successor)
            setSymbol(new, foundSymbol)
            setFreq(new, newFreq)
            setLastStateIndex(current, count)
            current = suffix(current)
        }

        if foundSuccessor != 0 {
            if flags(foundSuccessor) == 1 {
                guard try makeRoot(skipCount: skipCount, state: state) else { return try restartAfterFilling() }
            }
            minContext = self.successor(foundState)
        } else {
            setSuccessor(foundState, successor)
            orderFall &+= 1
        }
        medContext = minContext
        guard successor != 0 else { throw .invalidValue }
        maxContext = successor
    }

    /// The block is full: the model starts over, and the masks are cleared after this symbol.
    mutating func restartAfterFilling() throws(BytesError) {
        try restartModel()
        escapeCount = 0
    }

    /// Makes the contexts for the found symbol's successor down the suffix chain; false when there's no room.
    mutating func makeRoot(skipCount: Int, state firstState: UInt32) throws(BytesError) -> Bool {
        var context = minContext
        let upBranch = successor(foundState)
        guard upBranch != 0 else { throw .invalidValue }
        var count = 0
        var state = firstState
        var walk = true
        if skipCount == 0 {
            setTableU32(Layout.stateList, count, foundState)
            count &+= 1
            if suffix(context) == 0 { walk = false }
        } else if skipCount == 2 {
            context = suffix(context)
            guard context != 0 else { throw .invalidValue }
        }
        if walk, state != 0 {
            context = suffix(context)
            guard context != 0 else { throw .invalidValue }
            if successor(state) != upBranch {
                context = successor(state)
                walk = false
            } else {
                setTableU32(Layout.stateList, count, state)
                count &+= 1
                if suffix(context) == 0 { walk = false }
            }
        }
        if walk {
            let foundSymbol = symbol(foundState)
            repeat {
                context = suffix(context)
                guard context != 0 else { throw .invalidValue }
                if numberOfStates(context) != 1 {
                    state = try find(foundSymbol, in: context)
                } else {
                    state = oneState(context)
                }
                if successor(state) != upBranch {
                    context = successor(state)
                    break
                }
                guard count < 256 else { throw .invalidValue }
                setTableU32(Layout.stateList, count, state)
                count &+= 1
            } while suffix(context) != 0
        }
        guard context != 0 else { throw .invalidValue }

        let upState = oneState(upBranch)
        if numberOfStates(context) != 1 {
            state = try find(symbol(upState), in: context)
            let cf = Int(freq(state)) &- 1
            let s0 = Int(summFreq(context)) &- lastStateIndex(context) &- 1 &- cf
            if 2 &* cf <= s0 {
                setFreq(upState, 5 &* cf > s0 ? 2 : 1)
            } else {
                guard s0 > 0 else { throw .invalidValue }
                setFreq(upState, UInt32(truncatingIfNeeded: 1 &+ (2 &* cf &+ 3 &* s0 &- 1) / (2 &* s0)))
            }
        } else {
            setFreq(upState, freq(oneState(context)))
        }
        while count > 0 {
            count &-= 1
            context = newContext(childOf: context, from: tableU32(Layout.stateList, count), firstState: upState)
            if context == 0 { return false }
        }
        if orderFall == 0 {
            setLastStateIndex(upBranch, 0)
            setFlags(upBranch, 0)
            setSuffix(upBranch, context)
        }
        return true
    }

    /// The state for `symbol` in a context of several states.
    func find(_ symbol: UInt32, in context: UInt32) throws(BytesError) -> UInt32 {
        var state = states(context)
        let end = state &+ UInt32(truncatingIfNeeded: lastStateIndex(context) &+ 1) &* 6
        while self.symbol(state) != symbol {
            state &+= 6
            guard state < end else { throw .invalidValue }
        }
        return state
    }
}

extension StuffItBrimstoneDecoder: @unchecked Sendable {}

extension StuffItBrimstoneDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream, or one asking for too much memory.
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

extension StuffItBrimstoneDecoder: ResettableByteTransform {}
