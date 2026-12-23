public import Bytes

// Compact Pro's compression: LZ77 over 8 KiB with three static Huffman codes sent per block, its output then expanded by
// `EscapedRuns`; or the runs alone, for forks the first wouldn't shrink. Most significant bit first.
//
// A block starts with its codes' lengths, for 256 literals, 64 match lengths, and 128 offsets: for each code a count of bytes, then a
// nibble a symbol, the high one first (those past the count are 0). The codes are canonical, of at most 15 bits. Then the symbols: a 1
// bit and a literal's code; or a 0 bit, a match length's code (the length itself, 0 through 63), an offset's code (its upper 7 bits), and
// 6 plain bits, the lower ones. A literal counts 2 and a match 3, and the block ends with the symbol that brings the count to 0x1FFF0. The
// compressor read and wrote 16 bits at a time: after a block come the rest of its last byte and 2 bytes, or 3 if the block's symbols took
// an odd number of bytes. Nothing marks the end: the size after the runs does, so what the last bytes' padding decodes to is looked at only
// if the runs need it.
//
// Written from The Unarchiver's wiki ("CompactProLzhAlgorithm"). What it leaves out is from real archives, whose files' CRCs settle it (the
// counts of bytes before the lengths, that a match length's symbol is the length, and that an offset of 0 is the whole window), and from
// `unar`'s output for a stream made to ask (zeros before the window's start): NativeStuffIt/RESULTS.md.

/// The decoder of a Compact Pro fork's compressed data, one fork at a time.
///
/// Start each fork with ``reset(_:decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``.
///
/// **The end.** The fork ends at its stated size, which is exact: a run going on past it throws ``BytesError/mismatch``. The
/// LZ77 decoding runs ahead of the runs', so at the end the input consumed can include padding after the fork's last symbol.
///
/// **Hostile input.** Lengths that aren't a code, and bits that aren't one of a code's, throw ``BytesError/invalidValue`` if the fork
/// goes on past them. A match reaching before the start copies zeros.
///
/// Its memory (about 80 KiB: the window and the codes' tables) is allocated at creation; decoding allocates nothing.
public struct CompactProDecoder: ~Copyable {
    /// How a fork is compressed: its bits in the entry's flags.
    public enum Coding: Sendable, Hashable {
        /// LZ77 and Huffman codes, then runs.
        case lzh
        /// Runs alone.
        case runs
    }

    typealias Code = HuffmanTable.CanonicalCode<UInt32>
    typealias OffsetTable = PairedCodeTable<CodeLengthRules>

    /// Codes of at most 15 bits whose unassigned bits are an error.
    enum CodeLengthRules: CodeRules {
        @inline(__always) static var maximumLength: Int { 15 }
        @inline(__always) static var outOfRange: HuffmanTable.OutOfRangeCodes { .invalid }
    }

    static var literalSymbols: Int { 256 }
    static var lengthSymbols: Int { 64 }
    static var offsetSymbols: Int { 128 }
    static var symbols: Int { literalSymbols + lengthSymbols + offsetSymbols }
    /// The most a block's codes take at its start.
    static var maximumHeaderSize: Int { 3 + symbols / 2 }
    static var blockWeight: Int { 0x1FFF0 }
    static var history: Int { 1 << 13 }
    static var longestMatch: Int { lengthSymbols - 1 }
    static var windowCapacity: Int { 1 << 16 }
    /// The main lookup's width: the bit that says what a symbol is, then 10 of its code.
    static var mainBits: Int { 11 }
    static var offsetBits: Int { 8 }
    /// The most bits a symbol takes: a match's.
    static var symbolBits: Int { 1 + 15 + 15 + 6 }

    enum Layout {
        static let window = 0
        /// The lookup of both kinds of symbol: match lengths, whose first bit is 0, then literals.
        static let main = CompactProDecoder.windowCapacity
        static let literals = main + 4 << CompactProDecoder.mainBits
        static let matchLengths = literals + Code.byteCount(symbolCount: CompactProDecoder.literalSymbols)
        static let offsets = matchLengths + Code.byteCount(symbolCount: CompactProDecoder.lengthSymbols)
        static let codeLengths = offsets + OffsetTable.byteCount(bits: CompactProDecoder.offsetBits, symbolCount: CompactProDecoder.offsetSymbols)
        static let size = codeLengths + CompactProDecoder.symbols
    }

    let workspace = CodecWorkspace(byteCount: Layout.size)
    public private(set) var coding = Coding.lzh
    public private(set) var decodedSize = 0
    var runs = EscapedRuns()
    /// The window, from which the runs are expanded (`delivered` is how far): its stream's size is known only by the runs'.
    var window = SlidingOutput(
        history: CompactProDecoder.history, windowCapacity: CompactProDecoder.windowCapacity, longestMatch: CompactProDecoder.longestMatch
    )
    /// The fork's bytes written so far.
    var produced = 0
    /// Bits of the first byte not yet consumed that were read (the caller passes that byte again).
    var bitOffset = 0
    /// Input consumed before this call's, and where the block's symbols start: from the fork's start.
    var consumed = 0
    var blockStart = 0
    /// The block's symbols so far, a literal counted 2 and a match 3; `nil` before the first block.
    var weight: Int?
    /// What stopped the LZ77 decoding, thrown once the runs have what it decoded before and need more.
    var failure: BytesError?
    /// Everything is decoded and delivered.
    public private(set) var isFinished = true

    /// Creates a decoder, allocating its memory.
    public init() {
        window.decodedSize = .max
    }

    /// Starts a new fork.
    ///
    /// - Parameters:
    ///   - coding: How it's compressed.
    ///   - decodedSize: Its size, as its entry states it.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(_ coding: Coding, decodedSize: Int) {
        precondition(decodedSize >= 0, "A negative size")
        self.coding = coding
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new fork with the last one's coding and size, allocating nothing.
    public mutating func reset() {
        runs = EscapedRuns()
        window.reset()
        produced = 0
        bitOffset = 0
        consumed = 0
        blockStart = 0
        weight = nil
        failure = nil
        isFinished = decodedSize == 0
        if coding == .lzh {
            // What matches reaching before the start copy. Unsafe: a fill. Safe: the window's first `history` bytes.
            unsafe workspace.pointer(Layout.window).initializeMemory(as: UInt8.self, repeating: 0, count: Self.history)
        }
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Where to append the fork's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size,
    ///   ``TransformStatus/needsInput`` with fewer than ``maximumUnitByteCount`` bytes unconsumed.
    /// - Throws: ``BytesError/mismatch`` for a fork longer than its stated size; ``BytesError/invalidValue`` for invalid data.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !isFinished else { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        switch coding {
        case .runs:
            let (read, written) = expand(input, into: &output)
            let status = try status(after: written, isFull: read < input.byteCount || runs.hasPending)
            return TransformProgress(consumed: read, produced: written, status: status)
        case .lzh:
            return try decompressLZH(input, into: &output)
        }
    }

    private mutating func decompressLZH(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let memory = unsafe workspace.pointer(Layout.window)
        var position = bitOffset
        var total = 0
        var status = TransformStatus.needsInput
        while true {
            // Unsafe: a view of the window. Safe: up to its cursor, decoded; it ends with the expansion.
            let decoded = unsafe RawSpan(_unsafeStart: memory + window.delivered, byteCount: window.cursor &- window.delivered)
            let (read, written) = expand(decoded, into: &output)
            window.delivered &+= read
            total &+= written
            status = try self.status(after: written, isFull: window.delivered < window.cursor || runs.hasPending)
            guard status == .needsInput else { break }
            if let failure { throw failure }
            // Everything is expanded.
            // Where the stream is, not the cursor, which can come back to the same place when the history slides.
            let start = position, before = window.base &+ window.cursor
            position = input.withUnsafeBytes { input in
                // Unsafe: the input's memory, or a placeholder for none. Safe: reads stay below its count.
                unsafe fill(memory, from: input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, input.count, at: start)
            }
            if window.base &+ window.cursor == before, failure == nil { break }
        }
        if status == .finished { position = (position &+ 7) & ~7 }
        bitOffset = position & 7
        consumed &+= position &>> 3
        return TransformProgress(consumed: position &>> 3, produced: total, status: status)
    }

    /// Expands `input`'s runs into `output`, up to the fork's size: the bytes read and written.
    @inline(__always)
    private mutating func expand(_ input: RawSpan, into output: inout OutputRawSpan) -> (read: Int, written: Int) {
        let start = output.byteCount
        let read = runs.expand(input, into: &output, limit: min(output.freeCapacity, decodedSize &- produced))
        return (read, output.byteCount &- start)
    }

    /// Counts `written` bytes, and says what's next.
    private mutating func status(after written: Int, isFull: Bool) throws(BytesError) -> TransformStatus {
        produced &+= written
        guard produced == decodedSize else { return isFull ? .needsOutput : .needsInput }
        // The size is exact.
        guard !runs.hasPending else { throw .mismatch }
        isFinished = true
        return .finished
    }

    // MARK: LZ77

    /// Decodes blocks into the window from bit `position` of the input, until the window has no room for another match, the input
    /// has no more whole symbols, or it's invalid (``failure``).
    ///
    /// - Returns: The bit after the last whole symbol or block header.
    @unsafe
    private mutating func fill(_ memory: UnsafeMutableRawPointer, from input: UnsafeRawPointer, _ count: Int, at position: Int) -> Int {
        // Unsafe: the input and the window. Safe: the input is read below `count`, the window written below its capacity (`limit`
        // leaves room for a match and its copy's overrun).
        let limit = unsafe window.nextLimit(memory)
        var position = position
        while window.cursor < limit {
            guard let weight, weight < Self.blockWeight else {
                guard let start = unsafe readHeader(input, count, at: position) else { return position }
                position = start
                continue
            }
            let state = unsafe Self.decodeSymbols(
                input, count, from: position, workspace: memory, cursor: window.cursor, limit: limit, weight: weight
            )
            position = state.position
            window.cursor = state.cursor
            self.weight = state.weight
            if !state.isValid { failure = .invalidValue }
            if state.isStopped { return position }
        }
        return position
    }

    // The codes in a workspace: views made where they're used, so that the symbol loop keeps one pointer.

    @unsafe @inline(__always)
    private static func literalCode(_ workspace: UnsafeMutableRawPointer) -> Code {
        unsafe Code(workspace + Layout.literals, symbolCount: literalSymbols, maximumLength: CodeLengthRules.maximumLength)
    }

    @unsafe @inline(__always)
    private static func lengthCode(_ workspace: UnsafeMutableRawPointer) -> Code {
        unsafe Code(workspace + Layout.matchLengths, symbolCount: lengthSymbols, maximumLength: CodeLengthRules.maximumLength)
    }

    @unsafe @inline(__always)
    private static func offsetTable(_ workspace: UnsafeMutableRawPointer) -> OffsetTable {
        unsafe OffsetTable(workspace + Layout.offsets, bits: offsetBits, symbolCount: offsetSymbols)
    }

    /// Passes over the last block's end, then reads the next one's codes and builds their tables.
    ///
    /// - Returns: The bit its symbols start at, or `nil` if the input ends before it (nothing is consumed) or its codes are
    ///   invalid (``failure``).
    @unsafe @inline(never)
    private mutating func readHeader(_ input: UnsafeRawPointer, _ count: Int, at position: Int) -> Int? {
        var start = (position &+ 7) &>> 3
        if weight != nil {
            // The compressor's bits go by 16: the bytes the block took decide what's left of its last word.
            start &+= (consumed &+ start &- blockStart) & 1 == 0 ? 2 : 3
        }
        // Unsafe: loads of the header, stores of its nibbles. Safe: each code's bytes are checked against the input's end and its
        // alphabet, whose nibbles' region holds one for each symbol.
        let nibbles = unsafe workspace.pointer(Layout.codeLengths, as: UInt8.self)
        unsafe nibbles.update(repeating: 0, count: Self.symbols)
        var first = 0
        for symbolCount in [Self.literalSymbols, Self.lengthSymbols, Self.offsetSymbols] {
            guard start < count else { return nil }
            let byteCount = Int(unsafe input.load(fromByteOffset: start, as: UInt8.self))
            start &+= 1
            guard byteCount &* 2 <= symbolCount else {
                failure = .invalidValue
                return nil
            }
            guard count &- start >= byteCount else { return nil }
            for index in 0..<byteCount {
                let byte = unsafe input.load(fromByteOffset: start &+ index, as: UInt8.self)
                unsafe nibbles[first &+ index &* 2] = byte &>> 4
                unsafe nibbles[first &+ index &* 2 &+ 1] = byte & 15
            }
            start &+= byteCount
            first &+= symbolCount
        }
        let lengthNibbles = unsafe nibbles + Self.literalSymbols
        let base = unsafe workspace.pointer(0), main = unsafe workspace.pointer(Layout.main, as: UInt32.self)
        let isValid = unsafe Self.build(Self.literalCode(base), lengths: nibbles, primary: main + 1 &<< (Self.mainBits &- 1), kind: .symbol)
            && Self.build(Self.lengthCode(base), lengths: lengthNibbles, primary: main, kind: .length)
            && Self.offsetTable(base).buildChecked(lengths: lengthNibbles + Self.lengthSymbols, entry: { CodeEntry(kind: .symbol, length: 0, payload: $0) })
        guard isValid else {
            failure = .invalidValue
            return nil
        }
        blockStart = consumed &+ start
        weight = 0
        return start &<< 3
    }

    /// Builds one of the main lookup's halves, whose entries' bits to consume include the bit that chose it.
    ///
    /// - Returns: `false` if the lengths aren't a code's.
    @unsafe
    private static func build(_ code: Code, lengths: UnsafePointer<UInt8>, primary: UnsafeMutablePointer<UInt32>, kind: CodeEntry.Kind) -> Bool {
        // Unsafe: the lengths, and the half's entries. Safe: a nibble for each symbol, 15 at most; `mainBits - 1` bits' entries.
        guard unsafe codeSpaceHolds(lengths, count: code.symbolCount, maximumLength: CodeLengthRules.maximumLength) else { return false }
        unsafe code.build(
            lengths: lengths, primary: primary, primaryBits: mainBits &- 1, long: CodeEntry(kind: .long, length: 0, payload: 0).raw,
            entry: { CodeEntry(kind: kind, length: 1, payload: $0).raw }, withLength: { $0 &+ UInt32(truncatingIfNeeded: $1) }
        )
        return true
    }

    /// The entry of a symbol whose code is longer than the lookup, or of bits that aren't one. Out of line: rare.
    @unsafe @inline(never)
    private static func longCode(_ window: UInt64, _ workspace: UnsafeMutableRawPointer) -> CodeEntry {
        // Unsafe: views of the codes. Safe: the workspace's, built by the block's header.
        let code = window &>> 63 == 1 ? unsafe literalCode(workspace) : unsafe lengthCode(workspace)
        let (entry, length, valid) = code.decode(window &<< 1, from: mainBits, outOfRange: .invalid)
        guard valid else { return CodeEntry(kind: .invalid, length: 0, payload: 0) }
        return CodeEntry(raw: entry &+ UInt32(truncatingIfNeeded: length))
    }

    /// ``PairedCodeTable/decodeLong(_:)`` out of the symbol loop.
    @unsafe @inline(never)
    private static func longOffset(_ window: UInt64, _ workspace: UnsafeMutableRawPointer) -> CodeEntry { unsafe offsetTable(workspace).decodeLong(window) }

    private struct Run {
        var position: Int
        var cursor: Int
        var weight: Int
        /// The input has no more whole symbols, or it's invalid.
        var isStopped = false
        var isValid = true
    }

    /// Decodes the block's symbols from bit `start` into the window until the cursor reaches `limit`, the block or the input ends,
    /// or bits aren't a code.
    ///
    /// A refill's 56 bits hold three literals (48 at most), or a match (37); a lookup is made ahead of the next refill, 11 bits
    /// more, all 64 of the register being the stream's.
    @unsafe @inline(never)
    private static func decodeSymbols(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, workspace: UnsafeMutableRawPointer, cursor: Int, limit: Int, weight: Int
    ) -> Run {
        // Unsafe: input loads, table lookups, window stores and copies. Safe: the first loop's iterations start with 24 bytes
        // after the next to load and refill at most twice (8 bytes a load, 7 a step), the second's refills are bounded; lookups
        // are indexed by as many bits as they have entries; `limit` leaves the window room for a match and its overrun, and three
        // literals or two with a match past it stay within that overrun; a match starts at most `history` back, which the
        // window keeps.
        let window = unsafe workspace + Layout.window
        let main = unsafe (workspace + Layout.main).assumingMemoryBound(to: UInt32.self), offsetLookup = unsafe offsetTable(workspace).primary
        let mainShift = UInt64(truncatingIfNeeded: 64 &- mainBits), offsetShift = UInt64(truncatingIfNeeded: 64 &- offsetBits)
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        var cursor = cursor, weight = weight
        @inline(__always) func isLiteral(_ entry: CodeEntry) -> Bool { entry.kindBits == CodeEntry.Kind.symbol.rawValue }

        let lastInput = count &- 24
        // An iteration decodes three symbols at most: the block may not end before its last one.
        let lastWeight = blockWeight &- 5, lastCursor = limit &- 3
        if bits.nextByte <= lastInput {
            var entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
            while bits.nextByte <= lastInput, cursor <= lastCursor, weight <= lastWeight {
                unsafe bits.refill(from: input)
                if isLiteral(entry) {
                    unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: cursor, as: UInt8.self)
                    cursor &+= 1
                    weight &+= 2
                    bits.consume(bitCount: entry.bitCount)
                    entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                    if isLiteral(entry) {
                        unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: cursor, as: UInt8.self)
                        cursor &+= 1
                        weight &+= 2
                        bits.consume(bitCount: entry.bitCount)
                        entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                        if isLiteral(entry) {
                            unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: cursor, as: UInt8.self)
                            cursor &+= 1
                            weight &+= 2
                            bits.consume(bitCount: entry.bitCount)
                            entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                            continue
                        }
                    }
                    unsafe bits.refill(from: input)
                }
                if unlikely(entry.kindBits != CodeEntry.Kind.length.rawValue) {
                    if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = unsafe longCode(bits.bits, workspace) }
                    if isLiteral(entry) {
                        unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: cursor, as: UInt8.self)
                        cursor &+= 1
                        weight &+= 2
                        bits.consume(bitCount: entry.bitCount)
                        entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                        continue
                    }
                    guard entry.kindBits == CodeEntry.Kind.length.rawValue else {
                        return Run(position: bits.bitPosition, cursor: cursor, weight: weight, isStopped: true, isValid: false)
                    }
                }
                let mark = bits.bitPosition
                bits.consume(bitCount: entry.bitCount)
                let length = entry.payload
                var slot = CodeEntry(raw: unsafe offsetLookup[Int(truncatingIfNeeded: bits.bits &>> offsetShift)])
                if unlikely(slot.kindBits != CodeEntry.Kind.symbol.rawValue) {
                    slot = unsafe longOffset(bits.bits, workspace)
                    guard slot.kindBits == CodeEntry.Kind.symbol.rawValue else {
                        return Run(position: mark, cursor: cursor, weight: weight, isStopped: true, isValid: false)
                    }
                }
                bits.consume(bitCount: slot.bitCount)
                let distance = Self.distance(slot.payload &<< 6 | Int(truncatingIfNeeded: bits.read(bitCount: 6)))
                entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                unsafe LZCopy.match(window + cursor, offset: distance, count: length)
                cursor &+= length
                weight &+= 3
            }
        }

        // Near an end: a symbol at a time.
        let end = count &<< 3
        while cursor < limit, weight < blockWeight {
            let mark = bits.bitPosition
            unsafe bits.refill(from: input, byteCount: count)
            var entry = CodeEntry(raw: unsafe main[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
            if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = unsafe longCode(bits.bits, workspace) }
            bits.consume(bitCount: entry.bitCount)
            var distance = 0
            var isValid = entry.kindBits != CodeEntry.Kind.invalid.rawValue
            if entry.kindBits == CodeEntry.Kind.length.rawValue {
                var slot = CodeEntry(raw: unsafe offsetLookup[Int(truncatingIfNeeded: bits.bits &>> offsetShift)])
                if slot.kindBits == CodeEntry.Kind.long.rawValue { slot = unsafe longOffset(bits.bits, workspace) }
                isValid = slot.kindBits == CodeEntry.Kind.symbol.rawValue
                bits.consume(bitCount: slot.bitCount)
                distance = Self.distance(slot.payload &<< 6 | Int(truncatingIfNeeded: bits.read(bitCount: 6)))
            }
            // A symbol read partly from the zeros past the input waits for more, and so do bits that only with those zeros
            // aren't a code.
            guard isValid, bits.bitPosition <= end else {
                return Run(position: mark, cursor: cursor, weight: weight, isStopped: true, isValid: isValid || mark &+ symbolBits > end)
            }
            if isLiteral(entry) {
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
                weight &+= 2
            } else {
                unsafe LZCopy.match(window + cursor, offset: distance, count: entry.payload)
                cursor &+= entry.payload
                weight &+= 3
            }
        }
        return Run(position: bits.bitPosition, cursor: cursor, weight: weight)
    }

    /// How far back an offset is: 0 is the whole window, as in a ring of its size.
    @inline(__always)
    private static func distance(_ offset: Int) -> Int { unlikely(offset == 0) ? history : offset }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension CompactProDecoder: @unchecked Sendable {}

extension CompactProDecoder: ByteTransform {
    /// What decoding throws.
    public typealias Failure = BytesError

    /// 256: a call keeps back at most a block's header, 227 bytes, and the up to 4 before it that end the last block.
    public static var maximumUnitByteCount: Int { 256 }

    /// Decodes as much of `input` as it can into `output`, `.finish` saying the fork's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The fork's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the fork's compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: ``BytesError/mismatch`` for a fork longer than its stated size; ``BytesError/invalidValue`` for invalid data;
    ///   ``BytesError/insufficientData`` at `.finish` for a fork cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        guard flush == .finish, progress.status == .needsInput else { return progress }
        // An escape the end cut may be a plain 81, the fork's last byte.
        runs.finish()
        let (_, written) = expand(input.extracting(0..<0), into: &output)
        progress.produced &+= written
        progress.status = try status(after: written, isFull: runs.hasPending)
        guard progress.status != .needsInput else { throw .insufficientData }
        return progress
    }
}

extension CompactProDecoder: ResettableByteTransform {}
