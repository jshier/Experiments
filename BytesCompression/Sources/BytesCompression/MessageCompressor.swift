internal import Bytes

// The message encoder's engine: a match finder small enough to have one per connection, and two block writers.
//
// - Small pieces are parsed and written in one pass with the fixed codes: a dynamic code's header (some 40 bytes and more)
//   doesn't pay for itself on what matches leave of them. ASCII literals go eight at a time: a literal below 144 has the
//   8-bit code `0x30 + literal`, bits reversed, so eight of them are an addition and a reversal of one word.
// - Larger ones are parsed into sequences with their frequencies first, and written with the smallest of the three block
//   types, a dynamic code being built only where enough symbols are left for it.
//
// The match finder: buckets of 2, 4, or 8 16-bit positions (by level), the newest in the lowest bits, so that an insertion
// is a shift and an OR of one integer. Positions are virtual: they run on from message to message, and a bias turns a
// buffer's offsets into them. An entry at or below `floor` belongs to an earlier message (when they stand alone) or to none
// (0), and one more than a window back is out of reach, so neither a new message nor a slide of the window touches the
// table. Only when positions would pass 65,535 do all entries move down (`rebase`): a vectorized pass over 32 KB, once per
// 32 KB of messages.
//
// Loads from the data and the table, and stores into the output, are unchecked: positions are of bytes seen in the same
// buffer (or its earlier contents, within the window it keeps), lengths end at the data's end, a table offset is a hash's
// top bits, and the output has the bound's room (`DeflateMessageEncoder.maximumCompressedByteCount`).

@safe
struct MessageCompressor: ~Copyable {
    let level: Int
    /// The farthest a match reaches back.
    let windowSize: Int
    /// Whether later pieces may match what earlier ones left in the table: they all hash alike then.
    let keepsHistory: Bool

    private var table = StagingBuffer(count: 1)
    /// The next byte's virtual position, 1 through 65,536.
    private var next = 1
    /// The highest virtual position that can't be matched.
    private var floor = 0

    /// A block's sequences: a run of literals (9 bits), then a match's length less 3 (8 bits) and distance less 1 (15 bits);
    /// or, for a run of 511, that many literals and no match.
    private var sequences = UninitializedBuffer<UInt32>(count: 1)

    private var codes = MessageCodes()

    private let lengthCodes: [UInt32] = Self.sharedLengthCodes

    static var tableByteCount: Int { 32 << 10 }
    static var sequenceCapacity: Int { 4096 }
    /// Sequences a block may have before it ends: the rest are for long runs' pieces.
    static var maximumSequences: Int { sequenceCapacity &- 130 }
    /// Pieces up to this long are written as they're parsed: fewer without any history, which leaves more literals.
    static var directByteCount: Int { 100 }
    static var directByteCountWithHistory: Int { 256 }
    /// Pieces up to this long without any history look for matches of 3 bytes too.
    static var shortByteCount: Int { 512 }
    /// A block's bytes, but for its last match: a stored block's 65,535 less a match.
    static var maximumBlockByteCount: Int { 65535 &- Deflate.maximumMatch }
    /// Below this many literals and matches, no dynamic code is tried.
    static var minimumDynamicSymbols: Int { 64 }

    init(level: Int, windowSize: Int, keepsHistory: Bool) {
        self.keepsHistory = keepsHistory
        self.level = level
        self.windowSize = windowSize
    }

    var allocatedByteCount: Int { table.count &+ sequences.count &* 4 &+ (codes.isReserved ? MessageCodes.byteCount : 0) }

    /// Starts a new history: what was seen so far can't be matched.
    mutating func forgetHistory() {
        floor = next &- 1
    }

    mutating func releaseMemory() {
        table = StagingBuffer(count: 1)
        sequences = UninitializedBuffer(count: 1)
        codes = MessageCodes()
        next = 1
        floor = 0
    }

    @inline(never)
    private mutating func allocateTable() {
        table = StagingBuffer(count: Self.tableByteCount)
        // Unsafe: zeroing the table. Safe: it holds `count` bytes. (Position 0 is never matched: `floor` is 0 or more.)
        unsafe table.base.initialize(repeating: 0, count: table.count)
    }

    /// Moves positions down until `byteCount` more fit below 65,536, keeping a window of them.
    @inline(__always)
    private mutating func makeRoom(forPositions byteCount: Int) {
        if next &+ byteCount > 65536 { rebase() }
    }

    @inline(never)
    private mutating func rebase() {
        let distance = next &- windowSize &- 1
        next &-= distance
        floor = max(floor &- distance, 0)
        let delta = UInt16(distance)
        // Unsafe: the table as positions. Safe: its bytes are 16-bit positions, aligned to 64 bytes, borrowed exclusively.
        unsafe table.base.withMemoryRebound(to: UInt16.self, capacity: Self.tableByteCount / 2) { entries in
            var index = 0
            while index < Self.tableByteCount / 2 {
                let entry = unsafe entries[index]
                unsafe entries[index] = entry > delta ? entry &- delta : 0
                index &+= 1
            }
        }
    }

    // MARK: - Compressing

    /// Compresses `data[start..<end]` into blocks, none of them final, with matches into what was compressed before it (which
    /// lies before `start` in `data`, as far as the window and the history reach).
    mutating func compress(
        _ data: RawSpan, from start: Int, to end: Int, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        if table.count == 1 { allocateTable() }
        precondition(start >= 0 && end <= data.byteCount && start < end)
        if end &- start <= (floor == next &- 1 ? Self.directByteCount : Self.directByteCountWithHistory) {
            compressDirectly(data, from: start, to: end, into: &room, &bits)
        } else {
            compressBlocks(data, from: start, to: end, into: &room, &bits)
        }
    }

    // MARK: Small pieces

    private mutating func compressDirectly(
        _ data: RawSpan, from start: Int, to end: Int, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        makeRoom(forPositions: end &- start)
        let before = bits
        let bias = next &- start
        let limits = limits(forByteCount: end &- start)
        // Unsafe: the table's address. Safe: valid while this encoder is, whose exclusive access this call holds.
        let table = unsafe UnsafeMutableRawPointer(table.base)
        bits = switch level {
        case 1: unsafe Self.writeDirectly2(data, start, end, bias, limits, table, lengthCodes.span, &room, bits)
        case 2: unsafe Self.writeDirectly4(data, start, end, bias, limits, table, lengthCodes.span, &room, bits)
        default: unsafe Self.writeDirectly8(data, start, end, bias, limits, table, lengthCodes.span, &room, bits)
        }
        next &+= end &- start
        // Bytes that don't compress: the fixed codes' bits are dropped for a stored block's (3 bits, padding, 4 bytes).
        if bits.bitPosition &- before.bitPosition > (end &- start) &<< 3 &+ 42 {
            bits = before
            Self.writeStored(data, from: start, to: end, into: &room, &bits)
        }
    }

    @unsafe @inline(never)
    private static func writeDirectly2(
        _ data: RawSpan, _ start: Int, _ end: Int, _ bias: Int, _ limits: Limits, _ table: UnsafeMutableRawPointer,
        _ lengthCodes: Span<UInt32>, _ room: inout MutableRawSpan, _ bits: MessageBitWriter
    ) -> MessageBitWriter {
        unsafe writeDirectly(UInt32.self, data, start, end, bias, limits, table, lengthCodes, &room, bits)
    }

    @unsafe @inline(never)
    private static func writeDirectly4(
        _ data: RawSpan, _ start: Int, _ end: Int, _ bias: Int, _ limits: Limits, _ table: UnsafeMutableRawPointer,
        _ lengthCodes: Span<UInt32>, _ room: inout MutableRawSpan, _ bits: MessageBitWriter
    ) -> MessageBitWriter {
        unsafe writeDirectly(UInt64.self, data, start, end, bias, limits, table, lengthCodes, &room, bits)
    }

    @unsafe @inline(never)
    private static func writeDirectly8(
        _ data: RawSpan, _ start: Int, _ end: Int, _ bias: Int, _ limits: Limits, _ table: UnsafeMutableRawPointer,
        _ lengthCodes: Span<UInt32>, _ room: inout MutableRawSpan, _ bits: MessageBitWriter
    ) -> MessageBitWriter {
        unsafe writeDirectly(UInt128.self, data, start, end, bias, limits, table, lengthCodes, &room, bits)
    }

    /// Parses `data[start..<end]` greedily and writes it as one block of the fixed codes.
    ///
    /// Unsafe: unchecked loads and stores. Safe: see the file's comment.
    @unsafe @inline(__always)
    private static func writeDirectly<Bucket: MessageBucket>(
        _: Bucket.Type, _ data: RawSpan, _ start: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer, _ lengthCodes: Span<UInt32>, _ room: inout MutableRawSpan, _ writer: MessageBitWriter
    ) -> MessageBitWriter {
        precondition(lengthCodes.count == 256)
        var bits = writer
        var room = room._mutatingExtracting(0..<room.byteCount)
        bits.add(0b010, bitCount: 3) // Not final, fixed codes.
        bits.flush(into: &room)
        var position = start
        var literals = start
        // The last position with 4 bytes to hash.
        let last = end &- 4
        while position <= last {
            let match = unsafe search(Bucket.self, data, position, end, bias, limits, table)
            guard match.length > 0 else {
                position &+= 1
                continue
            }
            writeFixedLiterals(data, literals, position, &room, &bits)
            // The length's code and extra bits, 13 bits at most, then the distance's, 18.
            let code = lengthCodes[(match.length &- 3) & 0xFF]
            bits.add(UInt64(code & 0x1FFF), bitCount: Int(code &>> 13 & 0xF))
            let (slot, extraBits, extra) = distanceSlot(match.distance)
            bits.add(UInt64(UInt32(truncatingIfNeeded: slot).bitReversed &>> 27) | UInt64(extra) &<< 5, bitCount: 5 &+ extraBits)
            bits.flush(into: &room)
            let matchEnd = position &+ match.length
            unsafe insert(Bucket.self, data, position &+ 1, min(matchEnd, last &+ 1), bias, limits, table)
            position = matchEnd
            literals = matchEnd
        }
        writeFixedLiterals(data, literals, end, &room, &bits)
        bits.count &+= 7 // The end of the block: seven zeros.
        bits.flush(into: &room)
        return bits
    }

    /// Writes literals with the fixed code. Bits are flushed before and after.
    @inline(__always)
    private static func writeFixedLiterals(
        _ data: RawSpan, _ start: Int, _ end: Int, _ room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        var position = start
        while position < end {
            let count = min(end &- position, 8)
            // The next 8 bytes, the ones past `end` cleared: from before `position` near the data's end.
            var word: UInt64
            if position &+ 8 <= data.byteCount {
                word = WordReads.load64(data, position)
                word &= UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- count &<< 3)
            } else {
                word = lastWord(data, position, count)
            }
            guard word & 0x8080_8080_8080_8080 == 0 else {
                bits = writeWideLiterals(data, position, end, &room, bits)
                return
            }
            position &+= count
            // 0x30 + literal, 8 bits, the first bit of each the highest: reversed within each byte.
            var codes = (word &+ 0x3030_3030_3030_3030).bitReversed.byteSwapped
            if count == 8 {
                bits.addWord(codes, into: &room)
            } else {
                codes &= UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- count &<< 3)
                bits.add(codes, bitCount: count &<< 3)
                bits.flush(into: &room)
            }
        }
    }

    /// The last `count` bytes of `data` (less than 8 are left at `position`), little-endian, zeros above them.
    @inline(never)
    private static func lastWord(_ data: RawSpan, _ position: Int, _ count: Int) -> UInt64 {
        var word: UInt64 = 0
        var index = count
        while index > 0 {
            index &-= 1
            word = word &<< 8 | UInt64(WordReads.byte(data, position &+ index))
        }
        return word
    }

    /// Literals from 128 on, which have 8-bit codes below 144 and 9-bit codes from there on, and any others with them.
    @inline(never)
    private static func writeWideLiterals(
        _ data: RawSpan, _ start: Int, _ end: Int, _ room: inout MutableRawSpan, _ writer: MessageBitWriter
    ) -> MessageBitWriter {
        var bits = writer
        var room = room._mutatingExtracting(0..<room.byteCount)
        var position = start
        while position < end {
            let literal = UInt32(WordReads.byte(data, position))
            position &+= 1
            let isLong = literal >= 144
            // 0x30 + literal in 8 bits, or 0x190 + literal - 144 in 9; reversed.
            let code = isLong ? (literal &+ 0x100) &<< 23 : (literal &+ 0x30) &<< 24
            bits.add(UInt64(code.bitReversed), bitCount: isLong ? 9 : 8)
            bits.flush(into: &room)
        }
        return bits
    }

    /// Writes one stored block (up to 65,535 bytes).
    @inline(never)
    private static func writeStored(
        _ data: RawSpan, from start: Int, to end: Int, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        bits.addFlushHeader(into: &room)
        let count = end &- start
        bits.add(UInt64(count) | UInt64(~count & 0xFFFF) &<< 16, bitCount: 32)
        bits.flush(into: &room)
        room.copyBytes(from: data.extracting(start..<end), toByteOffset: bits.offset)
        bits.offset &+= count
    }

    // MARK: Match finding

    /// How far back a search goes, and what it looks for.
    private struct Limits {
        /// The highest virtual position that can't be matched.
        var floor: Int
        var windowSize: Int
        /// 0 to hash 4 bytes of a position, 8 to hash 3: what a short message with nothing before it wants, which has room
        /// in the buckets for the matches it's short of.
        var hashShift: UInt32
        /// How far back a match of 3 bytes is still shorter than its literals.
        var nearDistance: Int
    }

    private func limits(forByteCount byteCount: Int) -> Limits {
        let isShort = !keepsHistory && floor == next &- 1 && byteCount <= Self.shortByteCount
        return Limits(floor: floor, windowSize: windowSize, hashShift: isShort ? 8 : 0, nearDistance: isShort ? 4096 : 0)
    }

    /// The longest match for the bytes at `position` among its bucket's entries, of 4 bytes or more (length 0: none), and
    /// `position` inserted.
    ///
    /// Unsafe and safe as the file's comment says: `position + 4 <= end`.
    @unsafe @inline(__always)
    private static func search<Bucket: MessageBucket>(
        _: Bucket.Type, _ data: RawSpan, _ position: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer
    ) -> (length: Int, distance: Int) {
        let head = WordReads.load32(data, position)
        let slot = unsafe table + hash(Bucket.self, head, limits)
        var bucket = unsafe slot.load(as: Bucket.self)
        let current = position &+ bias
        unsafe slot.storeBytes(of: bucket &<< 16 | Bucket(truncatingIfNeeded: current), as: Bucket.self)
        let cutoff = max(limits.floor, current &- limits.windowSize &- 1)
        var best = 0
        var bestDistance = 0
        var ways = Bucket.bitWidth / 16
        repeat {
            // Newest first: the first entry that's too old ends the search.
            let entry = Int(truncatingIfNeeded: bucket & 0xFFFF)
            guard entry > cutoff else { break }
            let distance = current &- entry
            let candidate = position &- distance
            let difference = WordReads.load32(data, candidate) ^ head
            if difference == 0 {
                let maxLength = min(Deflate.maximumMatch, end &- position)
                let length = DeflateCompressor.extend(data, position, candidate, from: 4, maxLength: maxLength)
                if length > best {
                    best = length
                    bestDistance = distance
                    if length >= Bucket.niceLength { break }
                }
            } else if difference & 0xFF_FFFF == 0 && best == 0 && distance <= limits.nearDistance {
                // Three bytes: 24 bits as literals, 22 at most as a match this near.
                best = 3
                bestDistance = distance
            }
            bucket &>>= 16
            ways &-= 1
        } while ways > 0
        return (best, bestDistance)
    }

    /// Inserts the positions of `data[start..<end]`, each with 4 bytes from it.
    @unsafe @inline(__always)
    private static func insert<Bucket: MessageBucket>(
        _: Bucket.Type, _ data: RawSpan, _ start: Int, _ end: Int, _ bias: Int, _ limits: Limits, _ table: UnsafeMutableRawPointer
    ) {
        var position = start
        while position < end {
            let slot = unsafe table + hash(Bucket.self, WordReads.load32(data, position), limits)
            let bucket = unsafe slot.load(as: Bucket.self)
            unsafe slot.storeBytes(of: bucket &<< 16 | Bucket(truncatingIfNeeded: position &+ bias), as: Bucket.self)
            position &+= Bucket.insertionStride
        }
    }

    /// The byte offset of a bucket in the table: 15 bits, a multiple of the bucket's size.
    @inline(__always)
    private static func hash<Bucket: MessageBucket>(_: Bucket.Type, _ head: UInt32, _ limits: Limits) -> Int {
        let size = MemoryLayout<Bucket>.size
        return Int(truncatingIfNeeded: (head &<< limits.hashShift &* 0x1E35_A7BD) &>> 17) & ~(size &- 1)
    }

    /// A distance's symbol, its count of extra bits, and their value.
    @inline(__always)
    private static func distanceSlot(_ distance: Int) -> (slot: Int, extraBits: Int, extra: Int) {
        let value = distance &- 1
        let extraBits = 62 &- (value | 2).leadingZeroBitCount
        let top = value &>> extraBits
        return (extraBits &<< 1 &+ top, extraBits, value &- top &<< extraBits)
    }

    /// For each match length less 3: its fixed code and extra bits (bits 0–12) and how many those are (13–16), its symbol
    /// less 257 (17–21), its count of extra bits (22–24) and their value (25–29).
    private static let sharedLengthCodes: [UInt32] = (3...258).map { length in
        var slot = 28
        while Int(Deflate.lengthBases[slot]) > length {
            slot -= 1
        }
        let extra = UInt32(length - Int(Deflate.lengthBases[slot]))
        let extraBits = UInt32(Deflate.lengthExtraBits[slot])
        // Symbols 257 through 279 have 7-bit codes from 1, 280 and on 8-bit ones from 0xC0.
        let isShort = slot < 23
        let codeLength: UInt32 = isShort ? 7 : 8
        let code = (UInt32(isShort ? slot + 1 : 0xC0 + slot - 23) << (32 - codeLength)).bitReversed
        return code | extra << codeLength | (codeLength + extraBits) << 13 | UInt32(slot) << 17 | extraBits << 22 | extra << 25
    }

    // MARK: Larger pieces

    /// A block's symbol counts.
    private struct Counts {
        var frequencies = DeflateFrequencies()
        var literals = 0
        var sequences = 0
        /// Literals after the last sequence.
        var run = 0
        /// Matches' extra bits.
        var extraBits = 0
    }

    private mutating func compressBlocks(
        _ data: RawSpan, from start: Int, to end: Int, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        var limits = limits(forByteCount: end &- start)
        if sequences.count == 1 {
            sequences = UninitializedBuffer(count: Self.sequenceCapacity)
            codes.reserve()
        }
        var position = start
        while position < end {
            let blockStart = position
            let blockEnd = min(end, blockStart &+ Self.maximumBlockByteCount)
            var counts = Counts()
            while position < blockEnd && counts.sequences < Self.maximumSequences {
                // As far as positions reach before they need moving, less a match.
                makeRoom(forPositions: min(blockEnd &- position, 8 << 10) &+ Deflate.maximumMatch)
                let segmentEnd = min(blockEnd, position &+ (65536 &- Deflate.maximumMatch &- next))
                let bias = next &- position
                let segmentStart = position
                limits.floor = floor
                // Unsafe: the tables' addresses. Safe: valid while this encoder is, whose exclusive access this call holds.
                let table = unsafe UnsafeMutableRawPointer(table.base)
                let sequences = unsafe sequences.base
                position = switch level {
                case 1: unsafe Self.parse2(data, position, segmentEnd, end, bias, limits, table, sequences, lengthCodes.span, &counts)
                case 2: unsafe Self.parse4(data, position, segmentEnd, end, bias, limits, table, sequences, lengthCodes.span, &counts)
                default: unsafe Self.parse8(data, position, segmentEnd, end, bias, limits, table, sequences, lengthCodes.span, &counts)
                }
                next &+= position &- segmentStart
            }
            writeBlock(data, from: blockStart, to: position, &counts, into: &room, &bits)
        }
    }

    @unsafe @inline(never)
    private static func parse2(
        _ data: RawSpan, _ start: Int, _ segmentEnd: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer, _ sequences: UnsafeMutablePointer<UInt32>, _ lengthCodes: Span<UInt32>, _ counts: inout Counts
    ) -> Int {
        unsafe parse(UInt32.self, data, start, segmentEnd, end, bias, limits, table, sequences, lengthCodes, &counts, isLazy: false)
    }

    @unsafe @inline(never)
    private static func parse4(
        _ data: RawSpan, _ start: Int, _ segmentEnd: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer, _ sequences: UnsafeMutablePointer<UInt32>, _ lengthCodes: Span<UInt32>, _ counts: inout Counts
    ) -> Int {
        unsafe parse(UInt64.self, data, start, segmentEnd, end, bias, limits, table, sequences, lengthCodes, &counts, isLazy: false)
    }

    @unsafe @inline(never)
    private static func parse8(
        _ data: RawSpan, _ start: Int, _ segmentEnd: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer, _ sequences: UnsafeMutablePointer<UInt32>, _ lengthCodes: Span<UInt32>, _ counts: inout Counts
    ) -> Int {
        unsafe parse(UInt128.self, data, start, segmentEnd, end, bias, limits, table, sequences, lengthCodes, &counts, isLazy: true)
    }

    /// Parses `data[start..<segmentEnd]` into sequences, adding to `counts`, with matches up to `end`.
    ///
    /// - Returns: Where it stopped: at `segmentEnd` or up to a match past it, or earlier with the sequences used up.
    ///
    /// Unsafe and safe as the file's comment says; `sequences` has `sequenceCapacity` entries, of which a match adds one
    /// and 511 literals another.
    @unsafe @inline(__always)
    private static func parse<Bucket: MessageBucket>(
        _: Bucket.Type, _ data: RawSpan, _ start: Int, _ segmentEnd: Int, _ end: Int, _ bias: Int, _ limits: Limits,
        _ table: UnsafeMutableRawPointer, _ sequences: UnsafeMutablePointer<UInt32>, _ lengthCodes: Span<UInt32>,
        _ counts: inout Counts, isLazy: Bool
    ) -> Int {
        precondition(lengthCodes.count == 256)
        var literalFrequencies = counts.frequencies.literalLength.mutableSpan
        var distanceFrequencies = counts.frequencies.distance.mutableSpan
        var position = start
        // Where this segment's first literal run begins, with what an earlier segment left.
        var literals = start &- counts.run
        var count = counts.sequences
        var extraBitCount = 0
        var literalCount = 0
        let last = min(segmentEnd &- 1, end &- 4)
        while position <= last && count < maximumSequences {
            var match = unsafe search(Bucket.self, data, position, end, bias, limits, table)
            guard match.length > 0 else {
                literalFrequencies[Int(WordReads.byte(data, position))] &+= 1
                position &+= 1
                continue
            }
            if isLazy {
                // A longer match at the next position is worth a literal.
                while match.length < Bucket.niceLength && position < last {
                    let following = unsafe search(Bucket.self, data, position &+ 1, end, bias, limits, table)
                    guard following.length > match.length else { break }
                    literalFrequencies[Int(WordReads.byte(data, position))] &+= 1
                    position &+= 1
                    match = following
                }
            }
            var run = position &- literals
            literalCount &+= run
            while run >= 511 {
                unsafe sequences[count] = 511
                count &+= 1
                run &-= 511
            }
            unsafe sequences[count] = UInt32(truncatingIfNeeded: run | (match.length &- 3) &<< 9 | (match.distance &- 1) &<< 17)
            count &+= 1
            let code = lengthCodes[(match.length &- 3) & 0xFF]
            literalFrequencies[257 &+ Int(code &>> 17 & 0x1F)] &+= 1
            let (slot, extraBits, _) = distanceSlot(match.distance)
            distanceFrequencies[slot & 31] &+= 1
            extraBitCount &+= extraBits &+ Int(code &>> 22 & 7)
            let matchEnd = position &+ match.length
            // (The lazy search has inserted the next position too, or another equal one harmlessly.)
            unsafe insert(Bucket.self, data, position &+ (isLazy ? 2 : 1), min(matchEnd, end &- 3), bias, limits, table)
            position = matchEnd
            literals = matchEnd
        }
        if position > last && position < segmentEnd {
            // The data's last bytes, too few to hash.
            while position < segmentEnd {
                literalFrequencies[Int(WordReads.byte(data, position))] &+= 1
                position &+= 1
            }
        }
        counts.run = position &- literals
        counts.sequences = count
        counts.literals &+= literalCount
        counts.extraBits &+= extraBitCount
        return position
    }

    /// Writes the block just parsed, as whichever of a stored, fixed, or dynamic one is smallest.
    private mutating func writeBlock(
        _ data: RawSpan, from start: Int, to end: Int, _ counts: inout Counts, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        // The literals after the last match, as sequences of 511 and a last one.
        do {
            var sequences = sequences.mutableSpan
            counts.literals &+= counts.run
            while counts.run >= 511 {
                sequences[counts.sequences] = 511
                counts.sequences &+= 1
                counts.run &-= 511
            }
        }
        counts.frequencies.literalLength[256] = 1
        let symbols = counts.literals &+ counts.sequences
        let storedBits = (end &- start) &<< 3 &+ 42
        if symbols < Self.minimumDynamicSymbols {
            let before = bits
            writeFixedBlock(data, from: start, counts, into: &room, &bits)
            if bits.bitPosition &- before.bitPosition > storedBits {
                bits = before
                Self.writeStored(data, from: start, to: end, into: &room, &bits)
            }
            return
        }
        var (dynamicBits, fixedBits) = codes.build(counts.frequencies)
        dynamicBits &+= counts.extraBits
        fixedBits &+= counts.extraBits
        if storedBits < min(dynamicBits, fixedBits) {
            Self.writeStored(data, from: start, to: end, into: &room, &bits)
        } else if fixedBits <= dynamicBits {
            writeFixedBlock(data, from: start, counts, into: &room, &bits)
        } else {
            bits = codes.writeHeader(into: &room, bits)
            bits = Self.writeSequences(
                data, from: start, sequences.span.extracting(0..<counts.sequences), run: counts.run, codes.literalCodes,
                codes.distanceCodes, lengthCodes.span, &room, bits
            )
        }
    }

    /// Writes the parsed sequences as a block of the fixed codes.
    private func writeFixedBlock(
        _ data: RawSpan, from start: Int, _ counts: borrowing Counts, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter
    ) {
        bits = Self.writeFixedSequences(
            data, from: start, sequences.span.extracting(0..<counts.sequences), run: counts.run, lengthCodes.span, &room, bits
        )
    }

    @inline(never)
    private static func writeFixedSequences(
        _ data: RawSpan, from start: Int, _ sequences: Span<UInt32>, run: Int, _ lengthCodes: Span<UInt32>,
        _ room: inout MutableRawSpan, _ writer: MessageBitWriter
    ) -> MessageBitWriter {
        precondition(lengthCodes.count == 256)
        var bits = writer
        var room = room._mutatingExtracting(0..<room.byteCount)
        bits.add(0b010, bitCount: 3)
        bits.flush(into: &room)
        var position = start
        var index = 0
        while index < sequences.count {
            let sequence = sequences[index]
            index &+= 1
            let run = Int(sequence & 0x1FF)
            writeFixedLiterals(data, position, position &+ run, &room, &bits)
            position &+= run
            guard run != 511 else { continue }
            let length = Int(sequence &>> 9 & 0xFF)
            let code = lengthCodes[length]
            bits.add(UInt64(code & 0x1FFF), bitCount: Int(code &>> 13 & 0xF))
            let (slot, extraBits, extra) = distanceSlot(Int(sequence &>> 17) &+ 1)
            bits.add(UInt64(UInt32(truncatingIfNeeded: slot).bitReversed &>> 27) | UInt64(extra) &<< 5, bitCount: 5 &+ extraBits)
            bits.flush(into: &room)
            position &+= length &+ 3
        }
        writeFixedLiterals(data, position, position &+ run, &room, &bits)
        bits.count &+= 7
        bits.flush(into: &room)
        return bits
    }

    /// Writes the parsed sequences and the end of the block with a dynamic block's codes: each symbol's code (at most 15
    /// bits; literals' and lengths' at most 14) in bits 0–15 and its length above.
    @inline(never)
    private static func writeSequences(
        _ data: RawSpan, from start: Int, _ sequences: Span<UInt32>, run lastRun: Int, _ literalCodes: Span<UInt32>,
        _ distanceCodes: Span<UInt32>, _ lengthCodes: Span<UInt32>, _ room: inout MutableRawSpan, _ writer: MessageBitWriter
    ) -> MessageBitWriter {
        precondition(literalCodes.count == 288 && distanceCodes.count == 32 && lengthCodes.count == 256)
        var bits = writer
        var room = room._mutatingExtracting(0..<room.byteCount)
        var position = start
        var index = 0
        let count = sequences.count
        while true {
            let sequence = index < count ? sequences[index] : 0
            let run = index < count ? Int(sequence & 0x1FF) : lastRun
            // Literals, four a flush: 56 bits at most.
            var left = run
            while left >= 4 {
                let word = WordReads.load32(data, position)
                bits.add(code: literalCodes[Int(word & 0xFF)])
                bits.add(code: literalCodes[Int(word &>> 8 & 0xFF)])
                bits.flush(into: &room)
                bits.add(code: literalCodes[Int(word &>> 16 & 0xFF)])
                bits.add(code: literalCodes[Int(word &>> 24)])
                bits.flush(into: &room)
                position &+= 4
                left &-= 4
            }
            while left > 0 {
                bits.add(code: literalCodes[Int(WordReads.byte(data, position))])
                position &+= 1
                left &-= 1
            }
            bits.flush(into: &room)
            guard index < count else { break }
            index &+= 1
            guard run != 511 else { continue }
            // A match: 14 and 5 bits, then 15 and 13.
            let length = Int(sequence &>> 9 & 0xFF)
            let code = lengthCodes[length]
            bits.add(code: literalCodes[257 &+ Int(code &>> 17 & 0x1F)])
            bits.add(UInt64(code &>> 25 & 0x1F), bitCount: Int(code &>> 22 & 7))
            let (slot, extraBits, extra) = distanceSlot(Int(sequence &>> 17) &+ 1)
            bits.add(code: distanceCodes[slot & 31])
            bits.add(UInt64(extra), bitCount: extraBits)
            bits.flush(into: &room)
            position &+= length &+ 3
        }
        bits.add(code: literalCodes[256])
        bits.flush(into: &room)
        return bits
    }
}

extension MessageBitWriter {
    /// Adds a code packed with its length (from bit 16).
    @inline(__always)
    mutating func add(code: UInt32) {
        add(UInt64(code & 0xFFFF), bitCount: Int(code &>> 16))
    }
}

/// A bucket of the message match finder: 16-bit positions in one integer, the newest in the lowest bits.
protocol MessageBucket: FixedWidthInteger, UnsignedInteger, BitwiseCopyable {
    /// A match this long ends the search.
    static var niceLength: Int { get }
    /// Which positions within a match are inserted: every one, or every other.
    static var insertionStride: Int { get }
}

extension UInt32: MessageBucket {
    static var niceLength: Int { 32 }
    static var insertionStride: Int { 2 }
}

extension UInt64: MessageBucket {
    static var niceLength: Int { 64 }
    static var insertionStride: Int { 1 }
}

extension UInt128: MessageBucket {
    static var niceLength: Int { 128 }
    static var insertionStride: Int { 1 }
}
