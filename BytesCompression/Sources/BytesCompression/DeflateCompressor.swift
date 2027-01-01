internal import Bytes

// The DEFLATE encoder's engine: matchfinders, parsers, and the block writer, after libdeflate's
// `deflate_compress.c` (Eric Biggers), on spans. `DeflateEncoder` drives it over the caller's input (one
// shot) or its own window (streaming).
//
// Positions in the hash tables are 16-bit, relative to a base that advances 32 KB at a time (libdeflate's
// `mf_pos_t`): half the memory of 32-bit positions, and rebasing is a vectorized pass over the tables
// every 32 KB of input. A table entry at or below `cutoff` (32 KB behind) is out of the window. Rebasing
// happens when a position reaches 32 KB past the base *or passes it*: positions that aren't inserted (a
// flush's last few bytes) can step over the boundary, and checking for equality alone then never rebased
// again, losing every match after.
//
// Hot loops load from the input with unchecked loads, each justified by the parse's invariants: positions
// in the tables are positions already seen (so inside the buffer), and lengths never exceed `maxLength`,
// which is at most the bytes left in the buffer.
//
// Block writing flushes its `BitWriter` unchecked (`unsafeFlush`): each block starts only once `hasRoom`
// confirms the staging buffer holds the block's worst case plus `BitWriter.slack`.

/// How a level parses: libdeflate's strategies.
enum DeflateStrategy {
    /// Stored blocks only.
    case stored
    /// A hash table of 2-entry buckets, greedy parsing, no block splitting.
    case fastest
    /// Hash chains, the longest match at each position.
    case greedy
    /// Hash chains, and a lookahead of one position for a better match.
    case lazy
    /// A lookahead of two positions.
    case lazy2
}

/// A compression level's parameters (libdeflate's for levels 0 through 9).
struct DeflateLevelParameters {
    var strategy: DeflateStrategy
    var maxSearchDepth: Int
    var niceLength: Int

    init(level: Int) {
        switch level {
        case ...0: self = .init(.stored, 0, 0)
        case 1: self = .init(.fastest, 1, 32)
        case 2: self = .init(.greedy, 6, 10)
        case 3: self = .init(.greedy, 12, 14)
        case 4: self = .init(.greedy, 16, 30)
        case 5: self = .init(.lazy, 16, 30)
        case 6: self = .init(.lazy, 35, 65)
        case 7: self = .init(.lazy, 100, 130)
        case 8: self = .init(.lazy2, 300, Deflate.maximumMatch)
        default: self = .init(.lazy2, 600, Deflate.maximumMatch)
        }
    }

    private init(_ strategy: DeflateStrategy, _ maxSearchDepth: Int, _ niceLength: Int) {
        self.strategy = strategy
        self.maxSearchDepth = maxSearchDepth
        self.niceLength = niceLength
    }
}

/// Symbol frequencies of a message's block.
struct DeflateFrequencies {
    var literalLength = InlineArray<288, UInt32>(repeating: 0)
    var distance = InlineArray<32, UInt32>(repeating: 0)
}

/// A block's Huffman codes: lengths and bit-reversed codewords.
struct DeflateCodes {
    var literalLengthCodewords = InlineArray<288, UInt32>(repeating: 0)
    var literalLengthLengths = InlineArray<288, UInt8>(repeating: 0)
    var distanceCodewords = InlineArray<32, UInt32>(repeating: 0)
    var distanceLengths = InlineArray<32, UInt8>(repeating: 0)

    /// The fixed code (RFC 1951, 3.2.6).
    static var fixed: DeflateCodes {
        var codes = DeflateCodes()
        codes.literalLengthLengths = Deflate.fixedLiteralLengths
        codes.distanceLengths = InlineArray(repeating: 5)
        var lengths = codes.literalLengthLengths.span
        var codewords = codes.literalLengthCodewords.mutableSpan
        HuffmanCodeBuilder.canonicalCodewords(lengths, &codewords)
        lengths = codes.distanceLengths.span
        codewords = codes.distanceCodewords.mutableSpan
        HuffmanCodeBuilder.canonicalCodewords(lengths, &codewords)
        return codes
    }
}

/// The encoder's state: tables, the block being built, and the output staged for delivery.
@safe
struct DeflateCompressor: ~Copyable {
    private(set) var parameters: DeflateLevelParameters

    // MARK: Matchfinder

    /// The window as the matchfinder sees it: positions are 16-bit, relative to `base`.
    static var windowSize: Int { 32768 }
    static var hash3Bits: Int { 15 }
    static var hash4Bits: Int { 16 }

    /// The match finder's tables: the level's, and the links of four positions once a stream has needed them (`choosePlaces`).
    private var tables = MatchTables()
    /// Whether the current stream's positions are in the links of four.
    private var isInLinks = false
    /// The buffer offset that relative position 0 stands for.
    var base = 0
    /// Hashes of the next position, computed when the previous one is searched.
    private var nextHash3 = 0
    private var nextHash4 = 0
    /// Whether the stream has begun: its first block chooses where in the tables it is (`beginStream`).
    private var hasBegun = false
    /// Every entry of the tables is below this relative position: where the last block ended. -32,767 if they're all empty, and 32,768 if they have to be emptied
    /// before another stream.
    private var tablesEnd = 0
    /// Entries at or below this aren't the stream's.
    private var floor = Int(MatchTables.emptyEntry)
    /// Whether the stream is one of those that begin where the last one ended (`beginStream`): then `floor` has to be looked at.
    private var hasFloor = false

    // MARK: Block

    /// A run of literals, then a match, and so on (``SequenceItem``), and the block's last run. Uninitialized until a parse
    /// writes them: a block reads only the ones it wrote.
    private var sequences: UninitializedBuffer<UInt64>
    static var maximumSequences: Int { 50000 }
    /// How often the block has each symbol, and what's written for it.
    private var symbols = SymbolTables()
    /// The shortest match worth taking: 3 to 9, from how many distinct literals the data uses. 0 until the
    /// stream's first block scans its data.
    private var minimumMatch = 0
    private var codes = DeflateCodes()
    private let fixedCodes = DeflateCodes.fixed

    /// The longest block before ``BlockSplitter`` gets a say (levels 2–9), and the fastest level's block
    /// length (level 1 doesn't split).
    static var softMaximumBlockLength: Int { 300_000 }
    static var fastBlockLength: Int { 65535 }
    static var fastMaximumSequences: Int { 8192 }

    // MARK: Output

    /// Compressed bytes waiting to be delivered, and the bit writer's partial byte. Uninitialized until written: only
    /// the bytes from `stagingStart` to `stagingEnd`, which the writer wrote, are read.
    private var staging: StagingBuffer
    private(set) var stagingStart = 0
    private(set) var stagingEnd = 0
    private var pendingBits: UInt64 = 0
    private var pendingBitCount = 0

    /// The staging buffer: twice the largest block's worst case.
    static var stagingCapacity: Int { 2 * (softMaximumBlockLength + 8 * 1024) }

    init(level: Int) {
        // Computed into a local first: reading `self.parameters` here, before the arrays below were
        // initialized, made Swift 6.4.2's optimized build treat their first assignments as reassignments and
        // free the uninitialized "old" arrays (a crash in release builds only).
        let parameters = DeflateLevelParameters(level: level)
        self.parameters = parameters
        sequences = UninitializedBuffer(count: Self.maximumSequences &+ 1)
        staging = StagingBuffer(count: Self.stagingCapacity)
        tables.grow(to: Self.tableByteCount(parameters.strategy))
        tablesEnd = Int(MatchTables.emptyEntry) &+ 1
    }

    /// How much of the tables a level uses, before a stream has long searches.
    private static func tableByteCount(_ strategy: DeflateStrategy) -> Int {
        switch strategy {
        case .stored: 0
        case .fastest: MatchTables.head3Offset
        case .greedy, .lazy, .lazy2: MatchTables.linkOffset
        }
    }

    /// Starts a new stream at `level`, keeping the memory: the tables a level reads that an earlier level didn't
    /// are allocated now (and their memory kept for later levels).
    mutating func reset(level: Int) {
        let old = parameters.strategy
        parameters = DeflateLevelParameters(level: level)
        tables.grow(to: Self.tableByteCount(parameters.strategy))
        // (Level 1 keeps other things in the same place.)
        if (old == .fastest) != (parameters.strategy == .fastest) { tablesEnd = Self.windowSize }
        reset()
    }

    /// Forgets the window and any staged output, for a new stream.
    ///
    /// The tables aren't touched: the stream's first block empties them, or begins where the last stream ended (`beginStream`).
    mutating func reset() {
        isInLinks = false
        hasBegun = false
        matchesAreShort = false
        base = 0
        nextHash3 = 0
        nextHash4 = 0
        minimumMatch = 0
        stagingStart = 0
        stagingEnd = 0
        pendingBits = 0
        pendingBitCount = 0
    }

    /// The longest stream that begins where the last one ended in the tables rather than empty them. (Up to here the parser that checks every length is used
    /// throughout, and emptying costs more than that.)
    private static var shortStreamLength: Int { 8 << 10 }

    /// Chooses the relative position for a stream's first byte, `start` in the buffer.
    ///
    /// Emptying the heads takes up to 192 KB of stores, half the time of a short message. Instead a short stream gets the positions after the last one's: entries
    /// below its first position aren't its own, as those 32 KB back aren't (`floor`). So they're emptied once for 64 KB of short streams.
    ///
    /// The chains are never emptied: a search only follows a chain from a head inserted in this stream, and every link after it was written when its position was
    /// inserted (the first insertion into a bucket links to what isn't the stream's).
    private mutating func beginStream(at start: Int, byteCount: Int?) {
        hasBegun = true
        floor = Int(MatchTables.emptyEntry)
        hasFloor = false
        base = start
        guard parameters.strategy != .stored else { return }
        let isShort = byteCount.map { $0 <= Self.shortStreamLength } ?? false
        let firstEnd = Int(MatchTables.emptyEntry) &+ 1
        if (!isShort && tablesEnd != firstEnd) || (isShort && tablesEnd &+ byteCount! >= Self.windowSize) {
            tables.empty(0..<(parameters.strategy == .fastest ? MatchTables.head3Offset : MatchTables.chainOffset))
            tablesEnd = firstEnd
        }
        if isShort {
            hasFloor = true
            floor = tablesEnd &- 1
            base = start &- tablesEnd
        }
        // Until a block says where it ended, whatever comes next has to empty them: history alone (`prime`) leaves positions there too.
        tablesEnd = Self.windowSize
    }

    /// Inserts `buffer[start..<end]` into the matchfinder without emitting anything: history for a stream
    /// that begins at `end`, which matches may then reach back into (zlib's `deflateSetDictionary`). A
    /// parallel encoder primes each chunk's compressor with the 32 KB before the chunk, so the chunks join
    /// into one stream that compresses almost as well as a sequential one.
    ///
    /// - Parameters:
    ///   - buffer: The data: the history, then the stream from `end`.
    ///   - start: Where the history starts.
    ///   - end: Where it ends and the stream begins.
    /// - Precondition: The compressor is new or reset, and the history is at most 32 KB.
    mutating func prime(_ buffer: RawSpan, from start: Int, to end: Int) {
        precondition(base == 0 && !hasBegun && end &- start <= Self.windowSize && start >= 0 && end <= buffer.byteCount)
        beginStream(at: start, byteCount: nil)
        guard parameters.strategy != .stored else { return }
        // Each inserted position's hash needs 4 bytes from it.
        let last = min(end, buffer.byteCount &- 4)
        let isFastest = parameters.strategy == .fastest
        let tables = tables.view
        // Unsafe: entries of the tables. Safe: `MatchTables.View` masks their index.
        var position = start
        while position < last {
            let current = position &- start
            let sequence = Self.load32(buffer, position)
            if isFastest {
                let bucket = unsafe tables.bucket(Self.hash(sequence, bits: 15))
                unsafe bucket[1] = bucket[0]
                unsafe bucket[0] = Int16(truncatingIfNeeded: current)
            } else {
                unsafe tables.head3(Self.hash(sequence & 0xFF_FFFF, bits: Self.hash3Bits)).pointee = Int16(truncatingIfNeeded: current)
                let head4 = unsafe tables.head4(Self.hash(sequence, bits: Self.hash4Bits))
                unsafe tables.chain(current).pointee = head4.pointee
                unsafe head4.pointee = Int16(truncatingIfNeeded: current)
            }
            position &+= 1
        }
        if end &+ 4 <= buffer.byteCount {
            let sequence = Self.load32(buffer, end)
            nextHash3 = Self.hash(sequence & 0xFF_FFFF, bits: Self.hash3Bits)
            nextHash4 = Self.hash(sequence, bits: isFastest ? 15 : Self.hash4Bits)
        }
    }

    // MARK: - Staging

    /// Staged bytes not yet delivered.
    var stagedBytes: RawSpan {
        @_lifetime(borrow self)
        get { staging.span.bytes.extracting(stagingStart..<stagingEnd) }
    }

    /// Marks `count` staged bytes delivered.
    mutating func consumeStaged(_ count: Int) {
        stagingStart &+= count
        if stagingStart == stagingEnd {
            stagingStart = 0
            stagingEnd = 0
        }
    }

    /// Hands the staged bytes over without copying them: swaps the staging buffer with `buffer`, an empty one
    /// of ``stagingCapacity`` bytes, and returns where in it the staged bytes are.
    ///
    /// - Precondition: The output is byte-aligned (after a sync flush or the final block's alignment).
    mutating func takeStaged(swapping buffer: inout StagingBuffer) -> Range<Int> {
        precondition(pendingBitCount == 0 && buffer.count == Self.stagingCapacity)
        swap(&staging, &buffer)
        let range = stagingStart..<stagingEnd
        stagingStart = 0
        stagingEnd = 0
        return range
    }

    /// Whether `byteCount` more bytes (plus the writer's slack) fit in the staging buffer.
    func hasRoom(_ byteCount: Int) -> Bool {
        Self.stagingCapacity &- stagingEnd >= byteCount &+ BitWriter.slack &+ 16
    }

    /// Stages bytes written outside a block (a container header or trailer). The writer must be aligned.
    mutating func stage(_ bytes: RawSpan) {
        precondition(pendingBitCount == 0 && hasRoom(bytes.byteCount))
        var span = staging.mutableSpan
        span.copyBytes(from: bytes, toByteOffset: stagingEnd)
        stagingEnd &+= bytes.byteCount
    }

    /// Runs `body` with a bit writer at the end of the staged output, then keeps what it wrote.
    @inline(__always)
    private mutating func withWriter<R>(_ body: (inout BitWriter) -> R) -> R {
        var span = staging.mutableSpan
        var writer = BitWriter(MutableRawSpan(mutating: &span), byteOffset: stagingEnd, bits: pendingBits, bitCount: pendingBitCount)
        let result = body(&writer)
        stagingEnd = writer.byteOffset
        pendingBits = writer.pendingBits
        pendingBitCount = writer.pendingBitCount
        return result
    }

    /// Pads the output to a byte boundary (before a container trailer).
    mutating func alignOutput() {
        withWriter { $0.alignToByte() }
    }

    /// Writes an empty stored block: a sync flush, after which everything so far can be decoded.
    mutating func writeSyncMarker() {
        // Unsafe: an unchecked flush of 7 bytes at most. Safe: written between blocks, whose output the staging
        // buffer holds with room to spare (``stagingCapacity``: twice the largest block's worst case).
        withWriter { writer in
            writer.add(0, bitCount: 3) // Not final, stored.
            writer.alignToByte()
            writer.add(0xFFFF_0000, bitCount: 32) // LEN 0, NLEN 0xFFFF.
            unsafe writer.unsafeFlush()
        }
    }

    // MARK: - Compressing

    /// Compresses `buffer[start..<limit]` into one block, matches reaching up to `dataEnd` and back into the
    /// history before `start`.
    ///
    /// - Parameters:
    ///   - buffer: The data, with history before `start` and lookahead after `limit`.
    ///   - start: Where the block starts.
    ///   - limit: Where the block should end; it may end earlier (block splitting, the sequence store
    ///     filling) or later (by up to a match).
    ///   - dataEnd: The end of the data available for matches.
    ///   - isFinal: Whether this is the stream's last block, if it reaches `limit`.
    /// - Returns: Where the block ended.
    /// - Precondition: The staging buffer has room for the block's worst case.
    mutating func compressBlock(_ buffer: RawSpan, from start: Int, limit: Int, dataEnd: Int, isFinal: Bool) -> Int {
        precondition(start >= 0 && start < limit && limit <= dataEnd && dataEnd <= buffer.byteCount)
        if !hasBegun { beginStream(at: start, byteCount: isFinal && limit == dataEnd ? dataEnd &- start : nil) }
        let end: Int
        switch parameters.strategy {
        case .stored:
            end = min(limit, start &+ 65535)
            writeStoredBlock(buffer, from: start, to: end, isFinal: isFinal && end >= limit)
            return end
        case .fastest:
            let blockEnd = Self.maximumBlockEnd(start, limit, Self.fastBlockLength)
            end = parse(buffer, from: start, blockEnd: blockEnd, dataEnd: dataEnd, isFirst: false)
        case .greedy, .lazy, .lazy2:
            let isFirst = minimumMatch == 0
            if isFirst {
                minimumMatch = Self.minimumMatchLength(scanning: buffer, from: start, to: dataEnd, depth: parameters.maxSearchDepth)
            }
            let blockEnd = Self.maximumBlockEnd(start, limit, Self.softMaximumBlockLength)
            end = parse(buffer, from: start, blockEnd: blockEnd, dataEnd: dataEnd, isFirst: isFirst)
            minimumMatch = unsafe Self.minimumMatchLength(symbols.frequencies, depth: parameters.maxSearchDepth)
        }
        tablesEnd = end &- base
        writeBlock(buffer, from: start, to: end, isFinal: isFinal && end >= limit)
        return end
    }

    /// Where a block starting at `start` may end: `limit`, unless more than `softMaximum` plus a minimum
    /// block remains.
    static func maximumBlockEnd(_ start: Int, _ limit: Int, _ softMaximum: Int) -> Int {
        limit &- start < softMaximum &+ BlockSplitter.minimumBlockLength ? limit : start &+ softMaximum
    }

    /// Writes an empty final block (a stream of no data).
    mutating func writeEmptyFinalBlock() {
        let fixed = fixedCodes
        // Unsafe and safe as `writeSyncMarker()`: 10 bits.
        withWriter { writer in
            writer.add(0b011, bitCount: 3) // Final, fixed Huffman.
            writer.add(UInt64(fixed.literalLengthCodewords[256]), bitCount: Int(fixed.literalLengthLengths[256]))
            unsafe writer.unsafeFlush()
        }
    }

    // MARK: Minimum match length

    /// libdeflate's choice of the shortest match from the number of distinct literals: with few literals,
    /// literals code short, and a 3-byte match costs more than its literals.
    static func minimumMatchLength(literalCount: Int, depth: Int) -> Int {
        let table: InlineArray<80, UInt8> = [
            9, 9, 9, 9, 9, 9, 8, 8, 7, 7, 6, 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
            4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
            4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
        ]
        guard literalCount < 80 else { return 3 }
        var length = Int(table[literalCount])
        // A shallow search rarely finds the long matches a high minimum needs.
        if depth < 16 {
            length = min(length, depth < 5 ? 4 : depth < 10 ? 5 : 7)
        }
        return length
    }

    /// The minimum match length from the distinct bytes in the first 4 KB of `buffer[start..<end]`.
    static func minimumMatchLength(scanning buffer: RawSpan, from start: Int, to end: Int, depth: Int) -> Int {
        guard end &- start >= 512 else { return 3 } // The fixed code is likely best: allow short matches.
        var used = InlineArray<256, Bool>(repeating: false)
        for offset in start..<min(end, start &+ 4096) {
            used[Int(buffer.byte(at: offset))] = true
        }
        var count = 0
        for byte in 0..<256 where used[byte] {
            count &+= 1
        }
        return minimumMatchLength(literalCount: count, depth: depth)
    }

    /// The minimum match length from the previous block's literals, ignoring the rarest.
    private static func minimumMatchLength(_ frequencies: UnsafePointer<UInt32>, depth: Int) -> Int {
        // Unsafe: the counts as a span. Safe: 256 of the 320.
        let literals = unsafe Span(_unsafeStart: frequencies, count: 256)
        var total: UInt32 = 0
        for literal in 0..<256 {
            total &+= literals[literal]
        }
        let cutoff = total &>> 10
        var count = 0
        for literal in 0..<256 where literals[literal] > cutoff {
            count &+= 1
        }
        return minimumMatchLength(literalCount: count, depth: depth)
    }

    // `WordReads`', by its short name, unchecked: every caller loads within the buffer.
    @inline(__always) static func load32(_ buffer: RawSpan, _ offset: Int) -> UInt32 { WordReads.load32(buffer, offset) }
    @inline(__always) static func byte(_ buffer: RawSpan, _ offset: Int) -> UInt8 { WordReads.byte(buffer, offset) }

    /// How far the strings at `position` and `candidate` agree, from `start` up to `maxLength`: for the message compressor and Brotli's.
    ///
    /// Bytes' unchecked form: the checked `commonPrefixLength` cost 1–8% more instructions in DEFLATE and
    /// 3–18% in Brotli, called per candidate. Unsafe: unchecked loads. Safe: every caller passes `candidate <
    /// position` and `maxLength <= dataEnd - position`, with `dataEnd` within the buffer.
    @inline(__always)
    static func extend(_ buffer: RawSpan, _ position: Int, _ candidate: Int, from start: Int, maxLength: Int) -> Int {
        unsafe buffer.unsafeCommonPrefixLength(at: position, and: candidate, from: start, maxLength: maxLength)
    }

    // MARK: - Parsing

    /// The number of sequences in the block just parsed, including the last literal run.
    private var sequenceCount = 0
    /// Whether the last block's matches were 5 bytes or fewer on average, as photos' are (4.0 to 4.9; text's from 5.2 on): how level 1 inserts the next block's
    /// (``ParsePlace/shortRun``). What's written is the same.
    private var matchesAreShort = false
    /// The caller's word that its data are like an image's rows, whose matches' lengths are easily predicted even where they're long: every block's are inserted so.
    var isPixels = false

    /// Parses a block: its sequences and frequencies.
    private mutating func parse(_ buffer: RawSpan, from start: Int, blockEnd: Int, dataEnd: Int, isFirst: Bool) -> Int {
        // Blocks of fewer than 5 bytes, from flushes, insert nothing and never look at the window. However many there were, it's moved here, so that within a
        // block once is enough.
        while start &- base >= Self.windowSize {
            tables.view.rebase(parameters.strategy == .fastest ? MatchTables.head3Offset : isInLinks ? MatchTables.end : MatchTables.linkOffset)
            base &+= Self.windowSize
            floor = Int(MatchTables.emptyEntry)
        }
        // Unsafe: the buffer's address kept beyond the closure. Safe: the buffer is borrowed until this returns, and the address used only here.
        let input = buffer.withUnsafeBytes { $0.baseAddress! }
        symbols.clearFrequencies()
        let sequences = unsafe self.sequences.base
        var block = unsafe BlockInProgress(
            input: input, start: start, dataEnd: dataEnd, sequences: sequences, frequencies: symbols.frequencies, lengthSlots: symbols.lengthSlots
        )
        let relative = start &- base
        var place = unsafe ParsePlace(
            window: input + base, position: relative, literalStart: relative, end: 0, dataEnd: dataEnd &- base, floor: floor,
            nextHash3: nextHash3, nextHash4: nextHash4, sequence: sequences,
            symbolsLeft: block.splitter.start(remaining: dataEnd &- start), niceLength: min(parameters.niceLength, Deflate.maximumMatch),
            shortRun: isPixels || matchesAreShort ? 3 : 0
        )
        // Up to here no length has to be checked; nor whose an entry is, in a stream that had the tables emptied and began at 0 in them.
        let farEnd = hasFloor ? start : dataEnd &- Self.farMargin
        let isLazy = parameters.strategy == .lazy || parameters.strategy == .lazy2
        // A stream's first positions say how long its searches are; after that each block says it for the next.
        var trialEnd = isLazy && isFirst && blockEnd &- start >= 2 &* Self.trialLength ? start &+ Self.trialLength : blockEnd
        var position = start
        while true {
            let isFar = position < farEnd
            place.end = (isFar ? min(trialEnd, farEnd) : trialEnd) &- base
            let ends = run(isFar: isFar, tables.view, &block, &place)
            base = unsafe place.window - input
            position = base &+ place.position
            if ends || position >= blockEnd { break }
            if position >= trialEnd {
                trialEnd = blockEnd
                choosePlaces(start, position, dataEnd, place.walked)
            }
        }
        if isLazy { choosePlaces(start, position, dataEnd, place.walked) }
        // Unsafe: the block's last sequence, literals alone. Safe: there's room for one more than the parsers write.
        unsafe place.sequence.pointee = SequenceItem(run: place.position &- place.literalStart).bits
        sequenceCount = unsafe place.sequence - sequences &+ 1
        if parameters.strategy == .fastest, !isPixels {
            // Unsafe: the counts as a span. Safe: 256 of the 320.
            let literals = unsafe Span(_unsafeStart: symbols.frequencies, count: 256)
            var count: UInt32 = 0
            for literal in 0..<256 {
                count &+= literals[literal]
            }
            matchesAreShort = position &- start &- Int(count) < 5 &* sequenceCount
        }
        floor = place.floor
        nextHash3 = place.nextHash3
        nextHash4 = place.nextHash4
        return position
    }

    /// The level's parser, up to the place's end. Returns whether it ended the block before.
    @inline(__always)
    private func run(isFar: Bool, _ tables: MatchTables.View, _ block: inout BlockInProgress, _ place: inout ParsePlace) -> Bool {
        switch parameters.strategy {
        case .stored:
            return true
        case .fastest:
            let sequencesEnd = unsafe block.sequences + Self.fastMaximumSequences
            if isFar && base >= Self.windowSize {
                unsafe Self.parseFastestDeep(tables, block.lengthSlots, block.frequencies, niceLength: parameters.niceLength, sequencesEnd: sequencesEnd, &place)
            } else if isFar {
                unsafe Self.parseFastestFar(tables, block.lengthSlots, block.frequencies, niceLength: parameters.niceLength, sequencesEnd: sequencesEnd, &place)
            } else {
                unsafe Self.parseFastestNear(tables, block.lengthSlots, block.frequencies, niceLength: parameters.niceLength, sequencesEnd: sequencesEnd, &place)
            }
            return unsafe place.sequence >= sequencesEnd
        case .greedy:
            return isFar ? Self.parseGreedyFar(tables, parameters, minimumMatch: minimumMatch, &block, &place)
                : Self.parseGreedyNear(tables, parameters, minimumMatch: minimumMatch, &block, &place)
        case .lazy, .lazy2:
            if isInLinks {
                precondition(self.tables.byteCount == MatchTables.end)
                return isFar ? Self.parseLazyFar(Hops.self, tables, parameters, minimumMatch: minimumMatch, &block, &place)
                    : Self.parseLazyNear(Hops.self, tables, parameters, minimumMatch: minimumMatch, &block, &place)
            }
            return isFar ? Self.parseLazyFar(SingleHop.self, tables, parameters, minimumMatch: minimumMatch, &block, &place)
                : Self.parseLazyNear(SingleHop.self, tables, parameters, minimumMatch: minimumMatch, &block, &place)
        }
    }

    /// How much of a stream is parsed before that's first decided. Files shorter than twice this aren't worth moving anything for.
    static var trialLength: Int { 16 << 10 }

    /// Puts the window's positions where what comes next is parsed faster, if it's like what the block was so far (`start..<position`): four to a link where
    /// searches are long (one and a half positions a byte, from where nearly every text and image gained by it), one where they aren't: there putting a position before the
    /// others costs more than following saves, up to twice the time in an image's flat areas. The matches are the same either way.
    private mutating func choosePlaces(_ start: Int, _ position: Int, _ dataEnd: Int, _ walked: Int) {
        guard dataEnd &- position >= 2 &* Self.trialLength else { return }
        // In sixteenths a byte, and less to stay with links than to go to them.
        let steps = walked &* 16 / (position &- start)
        let isLong = steps >= (isInLinks ? 16 : 24)
        if isLong != isInLinks { movePlaces(position &- base) }
    }

    /// Moves the window's positions, the last of which is before `current`, into the other of the two tables.
    @inline(never)
    private mutating func movePlaces(_ current: Int) {
        tables.grow(to: MatchTables.end)
        let tables = tables.view
        // Unsafe: entries of the tables. Safe: `MatchTables.View` masks their index.
        if isInLinks {
            for index in 0..<Self.windowSize { unsafe tables.chain(index).pointee = Int16(truncatingIfNeeded: tables.link(index).pointee) }
        } else {
            // From the oldest on: a link is made of the one before.
            var place = current &- Self.windowSize
            while place < current {
                unsafe tables.link(place).pointee = Hops.link(before: tables.chain(place).pointee, tables)
                place &+= 1
            }
        }
        isInLinks.toggle()
    }

    // MARK: - Writing blocks

    /// Writes stored blocks for `buffer[start..<end]` (at most 65,535 bytes each).
    private mutating func writeStoredBlock(_ buffer: RawSpan, from start: Int, to end: Int, isFinal: Bool) {
        // Unsafe: unchecked flushes. Safe: the block's worst case, which stored data is, fits (`hasRoom`, as the
        // file's comment says).
        withWriter { writer in
            var offset = start
            repeat {
                let count = min(end &- offset, 65535)
                let last = offset &+ count == end
                writer.add(isFinal && last ? 1 : 0, bitCount: 3) // BFINAL, BTYPE 00
                writer.alignToByte()
                writer.add(UInt64(count) | UInt64(~count & 0xFFFF) &<< 16, bitCount: 32)
                unsafe writer.unsafeFlush()
                writer.write(buffer.extracting(offset..<(offset &+ count)))
                offset &+= count
            } while offset < end
        }
    }

    /// Writes the block just parsed, as whichever of stored, fixed, or dynamic Huffman is smallest.
    private mutating func writeBlock(_ buffer: RawSpan, from start: Int, to end: Int, isFinal: Bool) {
        // Unsafe: a count, of 320.
        unsafe symbols.frequencies[256] = 1 // The end-of-block code.

        // Dynamic codes: literal/lengths limited to 14 bits (as libdeflate: more codes per bit flush),
        // distances to 15.
        let header: DynamicHeader
        // Costs in bits, each with the 3-bit block header.
        var dynamicCost: Int
        var fixedCost: Int
        do {
            // Unsafe: the counts as spans. Safe: 286 and 30 of the 320, which nothing changes here.
            let literalFrequencies = unsafe Span(_unsafeStart: symbols.frequencies, count: 286)
            let distanceFrequencies = unsafe Span(_unsafeStart: symbols.frequencies + 288, count: 30)
            do {
                var literalLengths = codes.literalLengthLengths.mutableSpan
                var literalCodewords = codes.literalLengthCodewords.mutableSpan
                HuffmanCodeBuilder.build(
                    frequencies: literalFrequencies, maximumLength: 14, lengths: &literalLengths, codewords: &literalCodewords
                )
                literalLengths[286] = 0
                literalLengths[287] = 0
                var distanceLengths = codes.distanceLengths.mutableSpan
                var distanceCodewords = codes.distanceCodewords.mutableSpan
                HuffmanCodeBuilder.build(
                    frequencies: distanceFrequencies, maximumLength: 15, lengths: &distanceLengths, codewords: &distanceCodewords
                )
                distanceLengths[30] = 0
                distanceLengths[31] = 0
            }
            header = DynamicHeader(literalLengths: codes.literalLengthLengths.span, distanceLengths: codes.distanceLengths.span)

            var extraBits = 0
            for slot in 0..<29 {
                extraBits &+= Int(literalFrequencies[257 &+ slot]) &* Int(Deflate.lengthExtraBits[slot])
            }
            for slot in 0..<30 {
                extraBits &+= Int(distanceFrequencies[slot]) &* Int(Deflate.distanceExtraBits[slot])
            }
            dynamicCost = 3 &+ header.bitCount &+ extraBits
            fixedCost = 3 &+ extraBits
            let dynamicLengths = codes.literalLengthLengths.span
            let fixedLengths = fixedCodes.literalLengthLengths.span
            for symbol in 0..<286 {
                let frequency = Int(literalFrequencies[symbol])
                dynamicCost &+= frequency &* Int(dynamicLengths[symbol])
                fixedCost &+= frequency &* Int(fixedLengths[symbol])
            }
            let distanceLengths = codes.distanceLengths.span
            for symbol in 0..<30 {
                let frequency = Int(distanceFrequencies[symbol])
                dynamicCost &+= frequency &* Int(distanceLengths[symbol])
                fixedCost &+= frequency &* 5
            }
        }
        let length = end &- start
        let storedCost = (length / 65535 &+ 1) &* (3 &+ 7 &+ 32) &+ 8 &* length

        if storedCost < min(dynamicCost, fixedCost) {
            writeStoredBlock(buffer, from: start, to: end, isFinal: isFinal)
            return
        }
        let useDynamic = dynamicCost < fixedCost
        let blockCodes = useDynamic ? codes : fixedCodes
        // (Spans, not the fields: indexing an `InlineArray` field of a struct copies the whole array.)
        symbols.set(
            literalCodewords: blockCodes.literalLengthCodewords.span, literalLengths: blockCodes.literalLengthLengths.span,
            distanceCodewords: blockCodes.distanceCodewords.span, distanceLengths: blockCodes.distanceLengths.span
        )
        withWriter { writer in
            writer.add((isFinal ? 1 : 0) | (useDynamic ? 0b100 : 0b010), bitCount: 3)
            // Unsafe and safe as `writeSyncMarker()`: 10 bits at most.
            if useDynamic { header.write(to: &writer) } else { unsafe writer.unsafeFlush() }
        }
        // Unsafe: an address in the input, and one in the staging buffer. Safe: the block's literals and matches cover `start..<end`, and the staging buffer holds
        // the block's worst case (`hasRoom`, as the file's comment says).
        buffer.withUnsafeBytes { input in
            unsafe Self.writeSequences(
                input.baseAddress! + start, sequences.base, count: sequenceCount, literals: symbols.literals, lengths: symbols.lengths, distances: symbols.distances,
                to: staging.base, &stagingEnd, &pendingBits, &pendingBitCount
            )
        }
    }

    /// Writes a block's sequences and its end-of-block code.
    ///
    /// The last literals before a match, up to three, are written without asking how many: what's past them is added as no bits. How many there are is what the
    /// writer can't predict. (As masks: a conditional load, or a choice between what was loaded and zero, LLVM makes a branch.)
    ///
    /// The bits are kept in locals, and the number of them has the codewords of what was added above its low 8 bits (a shift ignores them), which saves separating
    /// the two.
    ///
    /// Unsafe: reads the block's bytes from `input` on, and writes its worst case, and 8 bytes more, from `offset` on.
    ///
    /// - Parameters:
    ///   - literals: As ``SymbolTables/literals``, and so on.
    @unsafe @inline(never)
    static func writeSequences(
        _ input: UnsafeRawPointer, _ sequences: UnsafePointer<UInt64>, count sequenceCount: Int,
        literals: UnsafePointer<UInt32>, lengths: UnsafePointer<UInt64>, distances: UnsafePointer<UInt64>,
        to staging: UnsafeMutablePointer<UInt8>, _ offset: inout Int, _ pendingBits: inout UInt64, _ pendingBitCount: inout Int
    ) {
        // Unsafe: loads of the block's bytes and sequences, and of entries of the tables. Safe: a byte is below 257, and a symbol, of 5 bits, below 32.
        var input = unsafe input
        var output = unsafe UnsafeMutableRawPointer(staging) + offset
        var bits = pendingBits
        var bitCount = UInt64(truncatingIfNeeded: pendingBitCount)
        var sequence = unsafe sequences
        let last = unsafe sequences + (sequenceCount &- 1)
        while true {
            let item = unsafe SequenceItem(bits: sequence.pointee)
            var run = item.run
            // Four per flush: 14 bits each at most.
            while run >= 4 {
                let first = unsafe literals[Int(input.load(as: UInt8.self))]
                let second = unsafe literals[Int(input.load(fromByteOffset: 1, as: UInt8.self))]
                let third = unsafe literals[Int(input.load(fromByteOffset: 2, as: UInt8.self))]
                let fourth = unsafe literals[Int(input.load(fromByteOffset: 3, as: UInt8.self))]
                add(first, &bits, &bitCount)
                add(second, &bits, &bitCount)
                add(third, &bits, &bitCount)
                add(fourth, &bits, &bitCount)
                unsafe flush(&output, &bits, &bitCount)
                unsafe input += 4
                run &-= 4
            }
            if unsafe sequence == last { // Literals alone.
                while run > 0 {
                    add(unsafe literals[Int(input.load(as: UInt8.self))], &bits, &bitCount)
                    unsafe input += 1
                    run &-= 1
                }
                break
            }
            // (A match is three bytes at least, so these are in the block.)
            let first = unsafe literals[Int(input.load(as: UInt8.self))]
            let second = unsafe literals[Int(input.load(fromByteOffset: 1, as: UInt8.self))]
            let third = unsafe literals[Int(input.load(fromByteOffset: 2, as: UInt8.self))]
            add(first & UInt32(truncatingIfNeeded: (0 &- run) &>> 63), &bits, &bitCount)
            add(second & UInt32(truncatingIfNeeded: (1 &- run) &>> 63), &bits, &bitCount)
            add(third & UInt32(truncatingIfNeeded: (2 &- run) &>> 63), &bits, &bitCount)
            unsafe flush(&output, &bits, &bitCount)
            // The match: 47 bits at most.
            let length = unsafe lengths[item.lengthSymbol]
            let distance = unsafe distances[item.distanceSymbol]
            bits |= (length & 0xFFFF | (UInt64(truncatingIfNeeded: item.length) &- (length &>> 16 & 0xFFFF)) &<< (length &>> 32)) &<< bitCount
            bitCount &+= length &>> 40
            bits |= (distance & 0xFFFF | (UInt64(truncatingIfNeeded: item.distance) &- (distance &>> 16 & 0xFFFF)) &<< (distance &>> 32)) &<< bitCount
            bitCount &+= distance &>> 40
            unsafe flush(&output, &bits, &bitCount)
            unsafe input += run &+ item.length
            unsafe sequence += 1
        }
        unsafe flush(&output, &bits, &bitCount)
        add(unsafe literals[256], &bits, &bitCount)
        unsafe flush(&output, &bits, &bitCount)
        offset = unsafe output - UnsafeMutableRawPointer(staging)
        pendingBits = bits
        pendingBitCount = Int(truncatingIfNeeded: bitCount)
    }

    /// Adds a literal's entry. (The count's upper bits are anything until the next flush.)
    @inline(__always)
    private static func add(_ literal: UInt32, _ bits: inout UInt64, _ bitCount: inout UInt64) {
        bits |= UInt64(literal &>> 8) &<< bitCount
        bitCount &+= UInt64(literal)
    }

    /// Stores the bits' whole bytes, of 63 bits at most.
    ///
    /// Unsafe: stores 8 bytes at `output`.
    @unsafe @inline(__always)
    private static func flush(_ output: inout UnsafeMutableRawPointer, _ bits: inout UInt64, _ bitCount: inout UInt64) {
        unsafe output.storeBytes(of: bits.littleEndian, as: UInt64.self)
        unsafe output += Int(truncatingIfNeeded: bitCount &>> 3 & 7)
        bits &>>= bitCount & 0x38
        bitCount &= 7
    }
}

/// A run of literals, and the match after it: what the parsers write and the block writer reads.
struct SequenceItem {
    /// The run's length in bits 0–19 (a block is under 2^19 bytes), the match's in bits 20–28, its symbol less 257 in bits 29–33, the distance's symbol in bits
    /// 34–38, and the distance in bits 48–63. The block's last run has nothing above it.
    let bits: UInt64

    @inline(__always)
    init(bits: UInt64) { self.bits = bits }

    @inline(__always)
    init(run: Int, length: Int = 0, lengthSymbol: Int = 0, distanceSymbol: Int = 0, distance: Int = 0) {
        bits = UInt64(truncatingIfNeeded: run | length &<< 20 | lengthSymbol &<< 29 | distanceSymbol &<< 34 | distance &<< 48)
    }

    var run: Int { @inline(__always) get { Int(truncatingIfNeeded: bits & 0xF_FFFF) } }
    var length: Int { @inline(__always) get { Int(truncatingIfNeeded: bits &>> 20 & 0x1FF) } }
    var lengthSymbol: Int { @inline(__always) get { Int(truncatingIfNeeded: bits &>> 29 & 0x1F) } }
    var distanceSymbol: Int { @inline(__always) get { Int(truncatingIfNeeded: bits &>> 34 & 0x1F) } }
    var distance: Int { @inline(__always) get { Int(truncatingIfNeeded: bits &>> 48) } }
}

/// What's counted and written for each symbol of a block, in one allocation.
@safe
struct SymbolTables: ~Copyable {
    private let memory = CodecWorkspace(byteCount: 3136, zeroed: false)

    // Unsafe, all of these: addresses in the allocation. Safe: the offsets and sizes below are within its 3,136 bytes, each aligned.

    /// How often each symbol was used: 288 literals and lengths, then 32 distances.
    var frequencies: UnsafeMutablePointer<UInt32> { @inline(__always) get { unsafe memory.pointer(0, as: UInt32.self) } }
    /// For each distance symbol (32) its codeword in bits 0–15, its first distance in bits 16–31, the codeword's length in bits 32–39, and above that its length with
    /// the extra bits.
    var distances: UnsafeMutablePointer<UInt64> { @inline(__always) get { unsafe memory.pointer(1280, as: UInt64.self) } }
    /// The same for each length symbol, less 257, and the match's length.
    var lengths: UnsafeMutablePointer<UInt64> { @inline(__always) get { unsafe memory.pointer(1536, as: UInt64.self) } }
    /// Each literal's codeword above its length, which is in the low 8 bits; the same for the end of the block (257).
    var literals: UnsafeMutablePointer<UInt32> { @inline(__always) get { unsafe memory.pointer(1792, as: UInt32.self) } }
    /// Each match length's symbol, less 257 (259).
    var lengthSlots: UnsafeMutablePointer<UInt8> { @inline(__always) get { unsafe memory.pointer(2820, as: UInt8.self) } }

    /// Eight bytes from ``lengthSlots`` on this far that are no table's: where the parsers put, and find, what isn't wanted instead of a table's entry.
    static var unusedOffset: Int { 284 }

    init() {
        // Unsafe: initializing the slots. Safe: 259 of them, and the lengths below are 3 through 258.
        unsafe lengthSlots.initialize(repeating: 0, count: 259)
        for slot in 0..<28 {
            for length in Int(Deflate.lengthBases[slot])..<Int(Deflate.lengthBases[slot &+ 1]) {
                unsafe lengthSlots[length] = UInt8(slot)
            }
        }
        unsafe lengthSlots[258] = 28 // 258 has its own symbol, not 227 + 31.
        clearFrequencies()
    }

    mutating func clearFrequencies() {
        // Unsafe: 320 counts.
        unsafe frequencies.initialize(repeating: 0, count: 320)
    }

    /// Makes what's written from a block's codes.
    @inline(__always)
    mutating func set(literalCodewords: Span<UInt32>, literalLengths: Span<UInt8>, distanceCodewords: Span<UInt32>, distanceLengths: Span<UInt8>) {
        precondition(literalCodewords.count == 288 && literalLengths.count == 288 && distanceCodewords.count == 32 && distanceLengths.count == 32)
        // Unsafe: stores to the tables. Safe: 257 literals, 29 lengths, and 30 distances.
        for literal in 0..<257 {
            unsafe literals[literal] = literalCodewords[literal] &<< 8 | UInt32(literalLengths[literal])
        }
        for slot in 0..<29 {
            unsafe lengths[slot] = Self.entry(literalCodewords[257 &+ slot], literalLengths[257 &+ slot], Deflate.lengthBases[slot], Deflate.lengthExtraBits[slot])
        }
        for slot in 0..<30 {
            unsafe distances[slot] = Self.entry(distanceCodewords[slot], distanceLengths[slot], Deflate.distanceBases[slot], Deflate.distanceExtraBits[slot])
        }
    }

    @inline(__always)
    private static func entry(_ codeword: UInt32, _ length: UInt8, _ base: UInt16, _ extraBits: UInt8) -> UInt64 {
        UInt64(codeword) | UInt64(base) &<< 16 | UInt64(length) &<< 32 | (UInt64(length) &+ UInt64(extraBits)) &<< 40
    }
}

/// A dynamic block's header: the code lengths, run-length coded with the code-length alphabet (RFC 1951,
/// 3.2.7), and that alphabet's own code.
struct DynamicHeader {
    /// Literal/length codes sent (257–286) and distance codes (1–30).
    var literalCount = 257
    var distanceCount = 1
    /// Code-length codes sent, in the permuted order (4–19).
    var codeLengthCount = 4
    /// The run-length items: symbol in bits 0–4, extra bits' value above.
    var items = InlineArray<320, UInt16>(repeating: 0)
    var itemCount = 0
    var codeLengthLengths = InlineArray<19, UInt8>(repeating: 0)
    var codeLengthCodewords = InlineArray<19, UInt32>(repeating: 0)
    /// The header's size in bits, after the block type.
    var bitCount = 0

    /// Built from spans of the codes, into locals, then stored: indexing `InlineArray` fields of structs (a
    /// parameter's, or `self`'s from a nested function) copied the whole array per access, 230 copies per
    /// block.
    init(literalLengths: Span<UInt8>, distanceLengths: Span<UInt8>) {
        var literalCount = 286
        while literalCount > 257 && literalLengths[literalCount &- 1] == 0 {
            literalCount &-= 1
        }
        var distanceCount = 30
        while distanceCount > 1 && distanceLengths[distanceCount &- 1] == 0 {
            distanceCount &-= 1
        }
        self.literalCount = literalCount
        self.distanceCount = distanceCount
        // All lengths in one sequence.
        var lengths = InlineArray<316, UInt8>(repeating: 0)
        for symbol in 0..<literalCount {
            lengths[symbol] = literalLengths[symbol]
        }
        for symbol in 0..<distanceCount {
            lengths[literalCount &+ symbol] = distanceLengths[symbol]
        }
        let total = literalCount &+ distanceCount
        var frequencies = InlineArray<19, UInt32>(repeating: 0)
        var items = InlineArray<320, UInt16>(repeating: 0)
        var itemCount = 0
        var runStart = 0
        func emit(_ symbol: Int, extra: Int = 0) {
            frequencies[symbol] &+= 1
            items[itemCount] = UInt16(symbol | extra &<< 5)
            itemCount &+= 1
        }
        repeat {
            let length = lengths[runStart]
            var runEnd = runStart &+ 1
            while runEnd < total && lengths[runEnd] == length {
                runEnd &+= 1
            }
            if length == 0 {
                while runEnd &- runStart >= 11 {
                    let extra = min(runEnd &- runStart &- 11, 127)
                    emit(18, extra: extra)
                    runStart &+= 11 &+ extra
                }
                if runEnd &- runStart >= 3 {
                    let extra = min(runEnd &- runStart &- 3, 7)
                    emit(17, extra: extra)
                    runStart &+= 3 &+ extra
                }
            } else if runEnd &- runStart >= 4 {
                emit(Int(length))
                runStart &+= 1
                repeat {
                    let extra = min(runEnd &- runStart &- 3, 3)
                    emit(16, extra: extra)
                    runStart &+= 3 &+ extra
                } while runEnd &- runStart >= 3
            }
            while runStart < runEnd {
                emit(Int(length))
                runStart &+= 1
            }
        } while runStart < total

        var codeLengthLengths = InlineArray<19, UInt8>(repeating: 0)
        var codeLengthCodewords = InlineArray<19, UInt32>(repeating: 0)
        do {
            var codeLengths = codeLengthLengths.mutableSpan
            var codewords = codeLengthCodewords.mutableSpan
            HuffmanCodeBuilder.build(frequencies: frequencies.span, maximumLength: 7, lengths: &codeLengths, codewords: &codewords)
        }
        let order = Deflate.codeLengthOrder
        var codeLengthCount = 19
        while codeLengthCount > 4 && codeLengthLengths[Int(order[codeLengthCount &- 1])] == 0 {
            codeLengthCount &-= 1
        }
        var bitCount = 5 &+ 5 &+ 4 &+ 3 &* codeLengthCount
        for symbol in 0..<19 {
            bitCount &+= Int(frequencies[symbol]) &* Int(codeLengthLengths[symbol])
        }
        bitCount &+= 2 &* Int(frequencies[16]) &+ 3 &* Int(frequencies[17]) &+ 7 &* Int(frequencies[18])
        self.items = items
        self.itemCount = itemCount
        self.codeLengthLengths = codeLengthLengths
        self.codeLengthCodewords = codeLengthCodewords
        self.codeLengthCount = codeLengthCount
        self.bitCount = bitCount
    }

    /// Writes the header after the block type.
    func write(to writer: inout BitWriter) {
        // Unsafe: unchecked flushes. Safe: a dynamic header is part of its block's worst case, which the staging
        // buffer was checked for (`DeflateCompressor.hasRoom`).
        writer.add(UInt64(literalCount &- 257) | UInt64(distanceCount &- 1) &<< 5 | UInt64(codeLengthCount &- 4) &<< 10, bitCount: 14)
        unsafe writer.unsafeFlush()
        let order = Deflate.codeLengthOrder
        let lengths = codeLengthLengths.span
        let codewords = codeLengthCodewords.span
        let items = items.span
        for index in 0..<codeLengthCount {
            writer.add(UInt64(lengths[Int(order[index])]), bitCount: 3)
            if index % 16 == 15 { unsafe writer.unsafeFlush() }
        }
        unsafe writer.unsafeFlush()
        for index in 0..<itemCount {
            let item = Int(items[index])
            let symbol = item & 0x1F
            writer.add(UInt64(codewords[symbol]), bitCount: Int(lengths[symbol]))
            switch symbol {
            case 16: writer.add(UInt64(item &>> 5), bitCount: 2)
            case 17: writer.add(UInt64(item &>> 5), bitCount: 3)
            case 18: writer.add(UInt64(item &>> 5), bitCount: 7)
            default: break
            }
            unsafe writer.unsafeFlush()
        }
    }
}
