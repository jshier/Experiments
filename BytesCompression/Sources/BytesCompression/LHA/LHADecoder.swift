public import Bytes

// LHA's static Huffman methods, from LHA 2 on: `-lh4-` through `-lh7-`, UNLHA32's `-lhx-`, and LHARK's own `-lh7-`. LZ77
// with canonical Huffman codes sent per block, read most significant bit first (Yoshizaki's LHA after Okumura's ar002).
//
// A block: its symbol count (16 bits, 0 for 65,536), then three codes' lengths:
// - the lengths' own code (5 bits of count, then a length each: 3 bits, 7 going on in ones up to a 0; after the third, 2
//   bits of lengths to skip),
// - the main code (9 bits of count; each symbol of the lengths' code 0 is one unused symbol, 1 is 3 + 4 bits of them, 2 is
//   20 + 9 bits, and n is a length of n - 2),
// - the offset code (4 to 6 bits of count, lengths as the first's).
// A count of 0 is a code of one symbol, which follows and takes no bits when it's used.
//
// Then the symbols: below 256 a literal; from 256 a match of 3 bytes and up, its offset's slot from the offset code, then
// the slot's extra bits. Nothing marks the end: the file's stated size does. The window starts as spaces.
//
// Written from LHa for UNIX's `header.doc.md` and lhasa's `lh_new_decoder.c` and `lk7_decoder.c`, which is:
//
//     Copyright (c) 2011-2025, Simon Howard
//     Permission to use, copy, modify, and/or distribute this software for any purpose with or without fee is hereby
//     granted, provided that the above copyright notice and this permission notice appear in all copies.
//     THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS SOFTWARE INCLUDING ALL
//     IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
//     INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN
//     AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
//     PERFORMANCE OF THIS SOFTWARE.
//
// Where the two differ (a count of 0: lhasa reads an empty block), LHa for UNIX decides: it's the format's own program.

/// The decoder of LHA's static Huffman methods (`-lh4-`, `-lh5-`, `-lh6-`, `-lh7-`, `-lhx-`, and LHARK's `-lh7-`), for one
/// file's compressed data at a time.
///
/// Start each file with ``reset(_:decodedSize:)``, then decode it one of three ways, fastest first:
/// - ``decompressAll(_:into:)``, given room for the whole file: no window, no copies.
/// - ``decompress(_:into:historyCount:)``, into a buffer that keeps the output matches can reach
///   (``Parameters/historySize``), a piece at a time.
/// - ``decompress(_:into:)`` or ``transform(_:into:flush:)``, into any room, through a window of its own (allocated by the
///   first such call and kept).
///
/// **The end.** The stream ends at the stated size, which is exact: one that goes on past it, in a match or its block's next
/// symbols, throws ``BytesError/mismatch``. Without a size (`nil`), it ends where the input does, between blocks.
///
/// **Hostile input.** A code no encoder makes (over-subscribed, a length past 16 bits), bits that aren't a code, and an
/// offset past the window throw ``BytesError/invalidValue``. A few bytes can decode to any size: a block may be 65,536
/// matches that take no bits, so a caller bounds what it accepts by the stated size, not by the input's.
///
/// Its codes' tables (about 26 KiB) are allocated at creation; decoding allocates nothing after the window.
public struct LHADecoder: ~Copyable {
    /// A method: how far matches reach, and its alphabets.
    public struct Parameters: Hashable, Sendable {
        /// The bits of the farthest offset, 13 through 20: twice the format's window or more, as lhasa keeps.
        var historyBits: Int
        /// The bits of the offset code's symbol count.
        var offsetCountBits: Int
        /// The main code's symbols.
        var symbolCount: Int
        /// LHARK's slots, for match lengths and offsets: two or four to each power of 2, as DEFLATE's.
        var isLHARK = false

        /// `-lh4-` (a 4 KiB window) and `-lh5-` (8 KiB).
        public static var lh5: Parameters { Parameters(historyBits: 14, offsetCountBits: 4, symbolCount: 510) }
        /// `-lh6-` (32 KiB).
        public static var lh6: Parameters { Parameters(historyBits: 16, offsetCountBits: 5, symbolCount: 510) }
        /// `-lh7-` (64 KiB).
        public static var lh7: Parameters { Parameters(historyBits: 17, offsetCountBits: 5, symbolCount: 510) }
        /// `-lhx-` (512 KiB).
        public static var lhx: Parameters { Parameters(historyBits: 20, offsetCountBits: 5, symbolCount: 510) }
        /// LHARK's `-lh7-` (64 KiB).
        public static var lhark: Parameters { Parameters(historyBits: 16, offsetCountBits: 6, symbolCount: 289, isLHARK: true) }

        /// The most output matches reach back: what a caller of ``LHADecoder/decompress(_:into:historyCount:)`` keeps.
        public var historySize: Int { 1 << historyBits }
    }

    typealias Table = PairedCodeTable<StrictCodeRules>

    static var maximumSymbols: Int { 510 }
    static var maximumOffsetSymbols: Int { 63 }
    static var levelSymbols: Int { 31 }
    /// The main lookup's width: for blocks of 4,096 symbols, and for shorter ones, which wouldn't repay filling it.
    static var mainBits: Int { 12 }
    static var shortMainBits: Int { 10 }
    static var offsetBits: Int { 8 }
    static var levelBits: Int { 8 }
    /// The longest match (LHARK's).
    static var longestMatch: Int { 514 }
    /// The room the fast loop needs past the cursor: two pairs, a match, and the copy's overrun (or three pairs).
    static var fastRoom: Int { longestMatch + 4 + 2 * LZCopy.overrun }
    /// The input it needs past the next byte to load: three refills' steps, then a load.
    static var fastInput: Int { 32 }
    /// The window's room past the history.
    static var windowRoom: Int { 128 << 10 }

    enum Layout {
        static let main = 0
        static let offset = main + Table.byteCount(bits: LHADecoder.mainBits, symbolCount: LHADecoder.maximumSymbols)
        static let level = offset + Table.byteCount(bits: LHADecoder.offsetBits, symbolCount: LHADecoder.maximumOffsetSymbols)
        static let lengths = level + Table.byteCount(bits: LHADecoder.levelBits, symbolCount: LHADecoder.levelSymbols)
        static let size = lengths + 512
    }

    let workspace = CodecWorkspace(byteCount: Layout.size)
    let maximumWindowSize: Int
    public private(set) var parameters = Parameters.lh5
    var decodedSize: Int?
    /// Output bytes decoded so far (into the window or the caller's buffer).
    var produced = 0
    /// Bits of the first byte not yet consumed that were read (the caller passes that byte again).
    var bitOffset = 0
    /// Symbols left in the block; 0 before its header.
    var blockLeft = 0
    /// The current main lookup's width.
    var mainWidth = LHADecoder.mainBits
    /// A match the output's end cut: what's left of it.
    var pendingLength = 0
    var pendingDistance = 0
    var ended = false
    /// The window (``decompress(_:into:)``): decoded up to `windowEnd`, delivered up to `windowDelivered`.
    var window = StagingBuffer(count: 0)
    var windowEnd = 0
    var windowDelivered = 0

    /// Everything is decoded and delivered.
    public var isFinished: Bool { ended && windowDelivered == windowEnd }

    /// Creates a decoder, allocating its tables.
    ///
    /// - Parameter maximumWindowSize: The most history a stream may need; every method's fits the default, 1 MiB.
    /// - Precondition: `maximumWindowSize` isn't negative.
    public init(maximumWindowSize: Int = 1 << 20) {
        precondition(maximumWindowSize >= 0, "A negative window size")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a new stream (a file).
    ///
    /// - Parameters:
    ///   - parameters: Its method's.
    ///   - decodedSize: Its size, as its header states it; `nil` if unknown.
    /// - Throws: ``BytesError/limitExceeded`` if the method's history is larger than the decoder's maximum.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(_ parameters: Parameters, decodedSize: Int?) throws(BytesError) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        guard parameters.historySize <= maximumWindowSize else { throw .limitExceeded }
        self.parameters = parameters
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last one's method and size, allocating nothing.
    public mutating func reset() {
        produced = 0
        bitOffset = 0
        blockLeft = 0
        pendingLength = 0
        ended = decodedSize == 0
        windowEnd = 0
        windowDelivered = 0
    }

    // MARK: Entry points

    /// Decodes the whole stream, from its start, straight into `output`'s free capacity.
    ///
    /// - Parameters:
    ///   - input: The file's compressed data.
    ///   - output: Where to append its bytes. Bytes of its free capacity past them may be overwritten.
    /// - Returns: The number of input bytes the stream took.
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` is too small; ``BytesError/insufficientData`` for a stream
    ///   cut short; ``BytesError/mismatch`` for one longer than its stated size; ``BytesError/invalidValue`` for invalid data.
    public mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        reset()
        guard !ended else { return 0 }
        var state = try unsafe LZBuffers.with(input, &output) { input, count, output, room throws(BytesError) in
            // Unsafe: the buffers' memory. Safe: `run` stays within the counts given.
            let state = try unsafe run(input, count, from: 0, output, from: 0, to: room, base: 0)
            return (state, state.out)
        }
        finish(&state, flush: .finish)
        switch state.stop {
        case .finished: return (state.position &+ 7) &>> 3
        case .outputFull: throw .insufficientCapacity
        case .needsInput: throw .insufficientData
        }
    }

    /// Decodes as much of `input` as it can into `buffer` after its first `historyCount` bytes, which matches copy from.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - buffer: The history, then room to decode into.
    ///   - historyCount: How many bytes at the start of `buffer` are the stream's latest output: at least
    ///     ``Parameters/historySize`` of it, or all of it when there's less.
    /// - Returns: What was consumed and produced (after the history), and why it returned: ``TransformStatus/finished`` at
    ///   the stated size, ``TransformStatus/needsInput`` with fewer than ``maximumUnitByteCount`` bytes unconsumed.
    /// - Throws: ``BytesError/mismatch`` for a stream longer than its stated size; ``BytesError/invalidValue`` for invalid data,
    ///   or a match reaching before a history that isn't all of the stream's output.
    /// - Precondition: `historyCount` is within `buffer`, and at most the stream's output so far.
    public mutating func decompress(
        _ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int
    ) throws(BytesError) -> TransformProgress {
        precondition(historyCount >= 0 && historyCount <= buffer.byteCount && historyCount <= produced, "History outside the buffer")
        precondition(windowDelivered == windowEnd, "Output of decompress(_:into:) is waiting")
        guard !ended else { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        let base = produced &- historyCount
        let state = try buffer.withUnsafeMutableBytes { output throws(BytesError) in
            try input.withUnsafeBytes { input throws(BytesError) in
                // Unsafe: the buffers' memory, or a placeholder for an empty one. Safe: `run` stays within the counts.
                try unsafe run(
                    input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, input.count, from: bitOffset,
                    output.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!, from: historyCount, to: output.count, base: base
                )
            }
        }
        return TransformProgress(consumed: consume(state), produced: state.out &- historyCount, status: state.stop.status)
    }

    /// Decodes as much of `input` as it can into `output`, through a window the decoder keeps:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Where to append the decoded bytes.
    /// - Returns: What was consumed and produced, and why it returned.
    /// - Throws: ``BytesError/mismatch`` for a stream longer than its stated size; ``BytesError/invalidValue`` for invalid data.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !isFinished else { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        let history = parameters.historySize
        if window.count < history &+ Self.windowRoom {
            // The first stream to need one (or a larger one). Nothing is in the old one: a stream starts by decoding here,
            // or decodes elsewhere altogether.
            precondition(windowEnd == 0 && produced == 0, "A stream decoded into the caller's buffer goes on there")
            window = StagingBuffer(count: history &+ Self.windowRoom)
        }
        var position = bitOffset
        var delivered = 0
        var status = TransformStatus.finished
        while true {
            let count = min(windowEnd &- windowDelivered, output.freeCapacity)
            if count > 0 {
                output.append(copying: window.span.bytes.extracting(windowDelivered..<(windowDelivered &+ count)))
                windowDelivered &+= count
                delivered &+= count
            }
            if windowDelivered < windowEnd {
                status = .needsOutput
                break
            }
            if ended { break }
            if status == .needsInput { break }
            if window.count &- windowEnd < Self.fastRoom {
                // Everything is delivered: the history moves to the window's start.
                var span = window.mutableSpan
                let start = windowEnd &- history
                span.copyBytes(within: start..<windowEnd, toByteOffset: 0)
                windowEnd = history
                windowDelivered = history
            }
            let from = windowEnd, room = window.count, base = produced &- windowEnd
            // Unsafe: the window's memory. Safe: `run` stays within its count.
            let output = unsafe UnsafeMutableRawPointer(window.base)
            let start = position
            let state = try input.withUnsafeBytes { input throws(BytesError) in
                // Unsafe and safe as above; the input's memory, or a placeholder for none.
                try unsafe run(input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, input.count, from: start, output, from: from, to: room, base: base)
            }
            position = state.position
            windowEnd = state.out
            if state.stop == .needsInput { status = .needsInput }
        }
        if ended { position = (position &+ 7) & ~7 }
        bitOffset = position & 7
        return TransformProgress(consumed: position &>> 3, produced: delivered, status: status)
    }

    // MARK: Decoding

    enum Stop {
        case finished, outputFull, needsInput

        var status: TransformStatus {
            switch self {
            case .finished: .finished
            case .outputFull: .needsOutput
            case .needsInput: .needsInput
            }
        }
    }

    struct Progress {
        /// The next bit, from the input's start.
        var position: Int
        /// Where the output's bytes end in the buffer.
        var out: Int
        var stop = Stop.needsInput
    }

    /// The whole bytes `state` consumed, keeping the bits of the next.
    private mutating func consume(_ state: Progress) -> Int {
        let position = state.stop == .finished ? (state.position &+ 7) & ~7 : state.position
        bitOffset = position & 7
        return position &>> 3
    }

    /// A stream of unknown size whose input ended between blocks is finished.
    private mutating func finish(_ state: inout Progress, flush: TransformFlush) {
        if flush == .finish, state.stop == .needsInput, decodedSize == nil, blockLeft == 0, pendingLength == 0 {
            state.stop = .finished
            ended = true
        }
    }

    /// Decodes from bit `start` of the input into `output` from `from` until the stream ends, the output's room (`to`)
    /// does, or the input does. `base` is the stream position of the buffer's start.
    @unsafe
    private mutating func run(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, from: Int, to room: Int, base: Int
    ) throws(BytesError) -> Progress {
        // Unsafe: the input's and output's memory. Safe: every function called reads the input below `count` and the output
        // below its cursor, and writes below `room`.
        var state = Progress(position: start, out: from)
        // Where the stated size ends in the buffer, or its end (`base` is at most the size).
        let limit = min(room, (decodedSize ?? .max) &- base)
        defer { produced = base &+ state.out }
        while true {
            if pendingLength > 0 {
                let length = min(pendingLength, limit &- state.out)
                guard unsafe Self.copy(output, at: state.out, distance: pendingDistance, length: length, base: base) else { throw .invalidValue }
                state.out &+= length
                pendingLength &-= length
            }
            if state.out == limit {
                if let decodedSize, base &+ state.out == decodedSize {
                    // The size is exact: neither a match nor the block goes on past it.
                    guard pendingLength == 0, blockLeft == 0 else { throw .mismatch }
                    ended = true
                    state.stop = .finished
                } else {
                    state.stop = .outputFull
                }
                return state
            }
            if blockLeft == 0 {
                guard let position = try unsafe readHeader(input, count, from: state.position) else { return state }
                state.position = position
            }
            // Unsafe: the tables' regions. Safe: laid out for these sizes, and built by the block's header.
            let main = unsafe Table(workspace.pointer(Layout.main), bits: mainWidth, symbolCount: parameters.symbolCount)
            let offsets = unsafe Table(workspace.pointer(Layout.offset), bits: Self.offsetBits, symbolCount: Self.maximumOffsetSymbols)
            let run = if parameters.isLHARK {
                unsafe Self.decodeLHARK(
                    input, count, from: state.position, output, from: state.out, limit: limit, room: room, base: base, left: blockLeft,
                    main: main, offsets: offsets
                )
            } else if mainWidth == Self.mainBits {
                unsafe Self.decodeSymbols(
                    input, count, from: state.position, output, from: state.out, limit: limit, room: room, base: base, left: blockLeft,
                    main: main, offsets: offsets
                )
            } else {
                unsafe Self.decodeShortBlock(
                    input, count, from: state.position, output, from: state.out, limit: limit, room: room, base: base, left: blockLeft,
                    main: main, offsets: offsets
                )
            }
            state.position = run.position
            // With room past the stated size, the loop can go on past it, and may meet anything there.
            guard run.out <= limit else { throw .mismatch }
            state.out = run.out
            blockLeft = run.left
            guard run.isValid || state.out == limit else { throw .invalidValue }
            guard state.out < limit, blockLeft > 0 else { continue }
            // Near an end: one symbol at a time.
            var bits = BitRegister<MostSignificantFirst>(byteOffset: state.position &>> 3)
            unsafe bits.refill(from: input, byteCount: count)
            bits.consume(bitCount: state.position & 7)
            while state.out < limit, blockLeft > 0 {
                let mark = bits
                let symbol = unsafe Self.nextSymbol(&bits, input, count, main: main, offsets: offsets)
                // A symbol read partly from the zeros past the input waits for more; so do bits that only aren't a code with
                // those zeros in them (a symbol takes 52 bits at most).
                guard let symbol, bits.bitPosition <= count &<< 3 else {
                    if symbol == nil, mark.bitPosition &+ 52 <= count &<< 3 { throw .invalidValue }
                    state.position = mark.bitPosition
                    return state
                }
                blockLeft &-= 1
                if symbol.distance == 0 {
                    unsafe output.storeBytes(of: UInt8(truncatingIfNeeded: symbol.value), toByteOffset: state.out, as: UInt8.self)
                    state.out &+= 1
                } else {
                    let length = min(symbol.value, limit &- state.out)
                    guard unsafe Self.copy(output, at: state.out, distance: symbol.distance, length: length, base: base) else { throw .invalidValue }
                    state.out &+= length
                    pendingLength = symbol.value &- length
                    pendingDistance = symbol.distance
                }
            }
            state.position = bits.bitPosition
        }
    }

    /// The next symbol, with bounded refills: a literal (distance 0), or a match's length and distance; `nil` for bits that
    /// aren't a code, or an offset past the window.
    @unsafe @inline(__always)
    private static func nextSymbol(
        _ bits: inout BitRegister<MostSignificantFirst>, _ input: UnsafeRawPointer, _ count: Int, main: Table, offsets: Table
    ) -> (value: Int, distance: Int)? {
        // Unsafe: bounded loads of the input; the tables' lookups. Safe: indexes of the lookups' widths.
        unsafe bits.refill(from: input, byteCount: count)
        var entry = CodeEntry(raw: unsafe main.primary[Int(truncatingIfNeeded: bits.peek(bitCount: main.bits))])
        if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = main.decodeLong(bits.bits) }
        switch entry.kindBits {
        case CodeEntry.Kind.symbol.rawValue:
            bits.consume(bitCount: entry.bitCount)
            return (entry.payload, 0)
        case CodeEntry.Kind.pair.rawValue:
            // Its first literal only.
            bits.consume(bitCount: entry.extra)
            return (entry.payload & 0xFF, 0)
        case CodeEntry.Kind.length.rawValue:
            bits.consume(bitCount: entry.bitCount)
            let length = entry.scaled(Int(truncatingIfNeeded: bits.read(bitCount: entry.extra))) &+ 3
            // At most 16 + 6 bits were taken, and the slot's code and extra bits are 35 at most: not all of a refill's 56
            // are left if both are, so another.
            unsafe bits.refill(from: input, byteCount: count)
            var slot = CodeEntry(raw: unsafe offsets.primary[Int(truncatingIfNeeded: bits.peek(bitCount: offsets.bits))])
            if slot.kindBits == CodeEntry.Kind.long.rawValue { slot = offsets.decodeLong(bits.bits) }
            guard slot.kindBits == CodeEntry.Kind.symbol.rawValue else { return nil }
            bits.consume(bitCount: slot.bitCount)
            return (length, slot.scaled(Int(truncatingIfNeeded: bits.read(bitCount: slot.extra))) &+ 1)
        default:
            return nil
        }
    }

    /// Copies a match exactly, reading spaces before the stream's start; `false` if it reaches before a buffer that starts
    /// later than the stream.
    @unsafe @inline(never)
    static func copy(_ output: UnsafeMutableRawPointer, at out: Int, distance: Int, length: Int, base: Int) -> Bool {
        // Unsafe: stores at the cursor, loads before it. Safe: the caller has room for `length`; a source before the
        // buffer is never read.
        var out = out, length = length
        if distance > out {
            guard base == 0 else { return false }
            let spaces = min(length, distance &- out)
            unsafe (output + out).initializeMemory(as: UInt8.self, repeating: 0x20, count: spaces)
            out &+= spaces
            length &-= spaces
        }
        if length > 0 { unsafe LZCopy.exactMatch(output + out, offset: distance, count: length) }
        return true
    }

    /// ``PairedCodeTable/decodeLong(_:)`` out of the symbol loop: rare, and its search took the loop's registers.
    @inline(never)
    private static func longCode(_ table: Table, _ window: UInt64) -> CodeEntry { table.decodeLong(window) }

    struct Run {
        var position: Int
        var out: Int
        var left: Int
        var isValid = true
    }

    /// ``decodeSymbols(_:_:from:_:from:limit:room:base:left:main:offsets:width:)`` for blocks with a full main lookup.
    @unsafe @inline(never)
    private static func decodeSymbols(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, from: Int, limit: Int, room: Int,
        base: Int, left: Int, main: Table, offsets: Table
    ) -> Run {
        unsafe decodeSymbols(
            input, count, from: start, output, from: from, limit: limit, room: room, base: base, left: left, main: main, offsets: offsets,
            width: mainBits, hasLengthBits: false
        )
    }

    /// The same for LHARK, whose match lengths have extra bits; its blocks' lookups are all full.
    @unsafe @inline(never)
    private static func decodeLHARK(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, from: Int, limit: Int, room: Int,
        base: Int, left: Int, main: Table, offsets: Table
    ) -> Run {
        unsafe decodeSymbols(
            input, count, from: start, output, from: from, limit: limit, room: room, base: base, left: left, main: main, offsets: offsets,
            width: mainBits, hasLengthBits: true
        )
    }

    /// The same for short blocks' lookup.
    @unsafe @inline(never)
    private static func decodeShortBlock(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, from: Int, limit: Int, room: Int,
        base: Int, left: Int, main: Table, offsets: Table
    ) -> Run {
        unsafe decodeSymbols(
            input, count, from: start, output, from: from, limit: limit, room: room, base: base, left: left, main: main, offsets: offsets,
            width: shortMainBits, hasLengthBits: false
        )
    }

    /// The symbol loop, while an iteration can't run out of input, room, or the block: it stops there for the caller to
    /// decode the rest a symbol at a time. `width` is the main lookup's, and `hasLengthBits` whether lengths have extra bits:
    /// constants.
    ///
    /// The bits, for a refill's 56 (all 64 are the stream's, but only 56 are counted): three literal lookups take 36, and a
    /// match, after a refill of its own if a literal came first, 16 + 6 + 16 + 14 (LHARK) or 16 + 16 + 19 (`-lhx-`): 52
    /// at most, as slots past the window are never codes. The next lookup is made before the next refill: 12 more, 64.
    @unsafe @inline(__always)
    private static func decodeSymbols(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ output: UnsafeMutableRawPointer, from: Int, limit: Int, room: Int,
        base: Int, left: Int, main: Table, offsets: Table, width: Int, hasLengthBits: Bool
    ) -> Run {
        // Unsafe: input loads, table lookups, output stores and copies. Safe: an iteration starts with `fastInput` bytes
        // after the next to load and refills three times at most (8 bytes a load, 7 a step); with `fastRoom` bytes after
        // the cursor; lookups are indexed by as many bits as they have entries; a match reaching before the buffer goes
        // through `copy`.
        let lastInput = count &- fastInput
        let lastOut = min(limit &- 1, room &- fastRoom)
        var out = from, left = left
        guard start &>> 3 <= lastInput, out <= lastOut, left > 6 else { return Run(position: start, out: out, left: left) }
        let mainLookup = unsafe main.primary, offsetLookup = unsafe offsets.primary
        let mainShift = UInt64(truncatingIfNeeded: 64 &- width), offsetShift = UInt64(truncatingIfNeeded: 64 &- offsetBits)
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input)
        bits.consume(bitCount: start & 7)
        // A literal (or two): both bytes stored, the cursor moved by how many there are.
        @inline(__always) func isLiteral(_ entry: CodeEntry) -> Bool { entry.raw & 0xC0 == 0 }
        var entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
        var isValid = true
        while bits.nextByte <= lastInput, out <= lastOut, left > 6 {
            unsafe bits.refill(from: input)
            if isLiteral(entry) {
                unsafe output.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: out, as: UInt16.self)
                var count = Int(truncatingIfNeeded: entry.raw &>> 5 & 1) &+ 1
                out &+= count
                left &-= count
                bits.consume(bitCount: entry.bitCount)
                entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                if isLiteral(entry) {
                    unsafe output.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: out, as: UInt16.self)
                    count = Int(truncatingIfNeeded: entry.raw &>> 5 & 1) &+ 1
                    out &+= count
                    left &-= count
                    bits.consume(bitCount: entry.bitCount)
                    entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                    if isLiteral(entry) {
                        unsafe output.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: out, as: UInt16.self)
                        count = Int(truncatingIfNeeded: entry.raw &>> 5 & 1) &+ 1
                        out &+= count
                        left &-= count
                        bits.consume(bitCount: entry.bitCount)
                        entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                        continue
                    }
                }
                unsafe bits.refill(from: input)
            }
            if unlikely(entry.kindBits != CodeEntry.Kind.length.rawValue) {
                entry = entry.kindBits == CodeEntry.Kind.long.rawValue ? longCode(main, bits.bits) : entry
                if entry.kindBits == CodeEntry.Kind.symbol.rawValue {
                    unsafe output.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: out, as: UInt8.self)
                    out &+= 1
                    left &-= 1
                    bits.consume(bitCount: entry.bitCount)
                    entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
                    continue
                }
                guard entry.kindBits == CodeEntry.Kind.length.rawValue else {
                    isValid = false
                    break
                }
            }
            bits.consume(bitCount: entry.bitCount)
            let length = (hasLengthBits ? entry.scaled(Int(truncatingIfNeeded: bits.read(bitCount: entry.extra))) : entry.payload) &+ 3
            var slot = CodeEntry(raw: unsafe offsetLookup[Int(truncatingIfNeeded: bits.bits &>> offsetShift)])
            if unlikely(slot.kindBits != CodeEntry.Kind.symbol.rawValue) {
                slot = slot.kindBits == CodeEntry.Kind.long.rawValue ? longCode(offsets, bits.bits) : slot
                guard slot.kindBits == CodeEntry.Kind.symbol.rawValue else {
                    isValid = false
                    break
                }
            }
            bits.consume(bitCount: slot.bitCount)
            let distance = slot.scaled(Int(truncatingIfNeeded: bits.read(bitCount: slot.extra))) &+ 1
            entry = CodeEntry(raw: unsafe mainLookup[Int(truncatingIfNeeded: bits.bits &>> mainShift)])
            left &-= 1
            if unlikely(distance > out) {
                guard unsafe copy(output, at: out, distance: distance, length: length, base: base) else {
                    isValid = false
                    break
                }
            } else {
                unsafe LZCopy.match(output + out, offset: distance, count: length)
            }
            out &+= length
        }
        return Run(position: bits.bitPosition, out: out, left: left, isValid: isValid)
    }

    // MARK: Block headers

    /// Reads the block's header at bit `start` and builds its codes, setting ``blockLeft``.
    ///
    /// - Returns: The bit after it, or `nil`, with nothing changed that matters, if the input ends first: it's at most 1,180
    ///   bytes, and is read again from its start when there's more.
    @unsafe
    private mutating func readHeader(_ input: UnsafeRawPointer, _ count: Int, from start: Int) throws(BytesError) -> Int? {
        // Unsafe: bounded loads of the input; the tables' and lengths' regions. Safe: lengths' indexes are checked
        // against the alphabets, which the regions hold.
        let end = count &<< 3
        // The header's first field and count aren't there.
        guard end &- start >= 16 + 5 else { return nil }
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        let symbols = Int(truncatingIfNeeded: bits.read(bitCount: 16))
        let lengths = unsafe workspace.pointer(Layout.lengths, as: UInt8.self)

        // The lengths' code.
        let level = unsafe Table(workspace.pointer(Layout.level), bits: Self.levelBits, symbolCount: Self.levelSymbols)
        guard try unsafe Self.readCode(&bits, input, count, countBits: 5, lengths: lengths, table: level, skips: true, entry: {
            CodeEntry(kind: .symbol, length: 0, payload: $0)
        }) else {
            if bits.bitPosition > end { return nil }
            throw .invalidValue
        }

        // The main code.
        unsafe bits.refill(from: input, byteCount: count)
        let used = Int(truncatingIfNeeded: bits.read(bitCount: 9))
        let width = symbols == 0 || symbols >= 4096 || parameters.isLHARK ? Self.mainBits : Self.shortMainBits
        let main = unsafe Table(workspace.pointer(Layout.main), bits: width, symbolCount: parameters.symbolCount)
        let isLHARK = parameters.isLHARK
        if bits.bitPosition > end { return nil }
        guard used <= parameters.symbolCount else { throw .invalidValue }
        if used == 0 {
            let symbol = Int(truncatingIfNeeded: bits.read(bitCount: 9))
            if bits.bitPosition > end { return nil }
            guard symbol < parameters.symbolCount else { throw .invalidValue }
            main.buildSingle(Self.mainEntry(symbol, isLHARK: isLHARK), pairs: true)
        } else {
            unsafe lengths.update(repeating: 0, count: parameters.symbolCount)
            var index = 0
            while index < used {
                unsafe bits.refill(from: input, byteCount: count)
                var entry = CodeEntry(raw: unsafe level.primary[Int(truncatingIfNeeded: bits.peek(bitCount: Self.levelBits))])
                if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = level.decodeLong(bits.bits) }
                guard entry.kindBits == CodeEntry.Kind.symbol.rawValue else {
                    // Not a code, unless its last bits are still to come.
                    if bits.bitPosition &+ StrictCodeRules.maximumLength > end { return nil }
                    throw .invalidValue
                }
                if bits.bitPosition &+ entry.bitCount > end { return nil }
                bits.consume(bitCount: entry.bitCount)
                switch entry.payload {
                case 0: index &+= 1
                case 1: index &+= 3 &+ Int(truncatingIfNeeded: bits.read(bitCount: 4))
                case 2: index &+= 20 &+ Int(truncatingIfNeeded: bits.read(bitCount: 9))
                default:
                    unsafe lengths[index] = UInt8(truncatingIfNeeded: entry.payload &- 2)
                    index &+= 1
                }
            }
            if bits.bitPosition > end { return nil }
            // A run of unused symbols past the count ends with it, as lhasa has it.
            guard unsafe main.buildChecked(lengths: lengths, pairs: true, entry: { Self.mainEntry($0, isLHARK: isLHARK) }) else { throw .invalidValue }
        }

        // The offset code.
        let offsets = unsafe Table(workspace.pointer(Layout.offset), bits: Self.offsetBits, symbolCount: Self.maximumOffsetSymbols)
        let historyBits = parameters.historyBits
        guard try unsafe Self.readCode(
            &bits, input, count, countBits: parameters.offsetCountBits, lengths: lengths, table: offsets, skips: false,
            entry: { Self.offsetEntry($0, historyBits: historyBits, isLHARK: isLHARK) }
        ) else {
            if bits.bitPosition > end { return nil }
            throw .invalidValue
        }
        if bits.bitPosition > end { return nil }
        mainWidth = width
        // LHa for UNIX counts down from 0 in 16 bits; lhasa reads an empty block.
        blockLeft = symbols == 0 ? 1 << 16 : symbols
        return bits.bitPosition
    }

    /// Reads a code whose lengths are written plainly (the lengths' code, the offset code) and builds its table.
    ///
    /// - Returns: `false` if the lengths aren't a code, or the input ended (the bits are then past its end).
    @unsafe @inline(__always)
    private static func readCode(
        _ bits: inout BitRegister<MostSignificantFirst>, _ input: UnsafeRawPointer, _ count: Int, countBits: Int,
        lengths: UnsafeMutablePointer<UInt8>, table: Table, skips: Bool, entry: (Int) -> CodeEntry
    ) throws(BytesError) -> Bool {
        // Unsafe: bounded loads; stores of lengths. Safe: at most 2^countBits - 1 of them, which the table's alphabet holds.
        unsafe bits.refill(from: input, byteCount: count)
        let used = Int(truncatingIfNeeded: bits.read(bitCount: countBits))
        if used == 0 {
            let symbol = Int(truncatingIfNeeded: bits.read(bitCount: countBits))
            guard symbol < table.symbolCount else { return false }
            table.buildSingle(entry(symbol))
            return true
        }
        unsafe lengths.update(repeating: 0, count: table.symbolCount)
        var index = 0
        while index < used {
            unsafe bits.refill(from: input, byteCount: count)
            var length = Int(truncatingIfNeeded: bits.read(bitCount: 3))
            if length == 7 {
                // Ones up to a zero: past 16 bits the code is refused, so they needn't be counted further.
                let ones = min((~bits.bits).leadingZeroBitCount, 10)
                length &+= ones
                bits.consume(bitCount: ones &+ 1)
            }
            unsafe lengths[index] = UInt8(truncatingIfNeeded: length)
            index &+= 1
            if skips, index == 3 { index &+= Int(truncatingIfNeeded: bits.read(bitCount: 2)) }
        }
        guard bits.bitPosition <= count &<< 3 else { return false }
        return unsafe table.buildChecked(lengths: lengths, entry: entry)
    }

    /// A main symbol's entry: a literal, or a match's length less 3.
    static func mainEntry(_ symbol: Int, isLHARK: Bool) -> CodeEntry {
        guard symbol >= 256 else { return CodeEntry(kind: .symbol, length: 0, payload: symbol) }
        guard isLHARK, symbol >= 264 else { return CodeEntry(kind: .length, length: 0, payload: symbol &- 256) }
        // LHARK: four slots to each power of 2 (264 on), and 288, which is 514 bytes.
        guard symbol < 288 else { return CodeEntry(kind: .length, length: 0, payload: longestMatch &- 3) }
        return CodeEntry(kind: .length, length: 0, extra: (symbol &- 260) / 4, payload: 4 | symbol & 3)
    }

    /// An offset slot's entry: its base's bits above the extra ones (``CodeEntry/scaled(_:)``), the distance less 1. A slot
    /// that reaches past the window isn't a code: its extra bits would run past a refill's.
    static func offsetEntry(_ slot: Int, historyBits: Int, isLHARK: Bool) -> CodeEntry {
        guard slot < (isLHARK ? 2 &* historyBits : historyBits &+ 1) else { return CodeEntry(kind: .invalid, length: 0, payload: 0) }
        if isLHARK, slot >= 4 { return CodeEntry(kind: .symbol, length: 0, extra: (slot &- 2) / 2, payload: 2 | slot & 1) }
        if isLHARK || slot == 0 { return CodeEntry(kind: .symbol, length: 0, payload: slot) }
        return CodeEntry(kind: .symbol, length: 0, extra: slot &- 1, payload: 1)
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LHADecoder: @unchecked Sendable {}

extension LHADecoder: ByteTransform {
    /// What decoding throws.
    public typealias Failure = BytesError

    /// 2,048: a call keeps back at most a block's header, 1,180 bytes at its longest.
    public static var maximumUnitByteCount: Int { 2048 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)-(_,OutputRawSpan)`` as a pipeline stage,
    /// `.finish` saying the file's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The file's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: ``BytesError/mismatch`` for a stream longer than its stated size; ``BytesError/invalidValue`` for invalid data;
    ///   ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        if flush == .finish, progress.status == .needsInput {
            guard decodedSize == nil, blockLeft == 0, pendingLength == 0 else { throw .insufficientData }
            // Of unknown size, and between blocks: what's left is padding.
            ended = true
            progress.status = .finished
        }
        return progress
    }
}

extension LHADecoder: ResettableByteTransform {}
