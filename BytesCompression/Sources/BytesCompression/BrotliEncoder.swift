public import Bytes

/// A Brotli (RFC 7932) encoder, in one call or as input arrives: HTTP's `Content-Encoding: br`.
///
/// ```swift
/// var encoder = BrotliEncoder(quality: 5)
/// try encoder.compressAll(body, into: &output)              // a whole stream
///
/// encoder.reset()                                           // the next stream, in pieces
/// var progress = try encoder.compress(chunk, into: &output)
/// progress = try encoder.compress(lastChunk, into: &output, flush: .finish)
/// ```
///
/// A fast encoder in the style of Google's lower qualities: a hash table of 4-byte prefixes with buckets of
/// recent positions (deeper as the quality rises), the last distances tried first (1, 2, or 4 of them by
/// quality), and lazy matching from quality 3 on, scored as Google's is (bytes saved against the distance's
/// cost). Incompressible data goes in uncompressed meta-blocks. Qualities 1 through 9 differ in search depth; 0 is 1, and
/// 10 and 11 are 9.
///
/// Qualities 4 to 9 also look up words in Brotli's static dictionary, and code meta-blocks of up to 512 KB with several
/// block types and literals modeled by the bytes before them, as Google's do. The others' meta-blocks, of up to
/// 256 KB, have one code each for literals, commands, and distances.
///
/// Hash tables are as large as the stream needs: for 1 KB some 5 KB, for megabytes 2.6 MB at quality 5 and 21 MB at 8 and 9. They're
/// made with the first input, and kept for the streams after.
///
/// Quality 1 in one call (``compressAll(_:into:)``) with a window of 18 bits or more is Google's quality 1 instead,
/// bit for bit: each window's worth of input compressed on its own in two passes (a one-entry hash table, then
/// codes from the histograms), about half the instructions of the search above. Its output is 1–6% larger on text
/// than the search's, and up to 19% on inputs of a few KB, the same as Google's. Streams, and smaller windows,
/// keep the search at every quality.
///
/// Encoding allocates nothing after initialization (quality 1's one-shot buffers: after the first call of a size).
/// Table positions are absolute and offset per stream, so ``reset()`` normally doesn't clear the tables (only when
/// positions near 2^32).
@safe
public struct BrotliEncoder: ~Copyable {
    /// The quality, 1 through 9.
    public let quality: Int
    /// log2 of the window size, 10 through 24.
    public let windowBits: Int

    private var engine: BrotliEngine
    /// The streaming window: the stream's window of history, then room for input. Uninitialized until input is copied
    /// in (4 MB and more, which a one-shot encoder never touches): meta-blocks read only bytes before `windowEnd`.
    private var window: StagingBuffer
    private var windowEnd = 0
    /// The next window byte to compress.
    private var position = 0
    private var headerWritten = false
    private var isFinished = false
    private var flushed = false
    /// Quality 1's one-shot encoder: Google's two-pass fragment encoder, the same bytes as Google's quality 1. Its
    /// buffers are made on its first input, so an encoder that never takes that path allocates nothing for it.
    private var fragment = BrotliFragmentEncoder()
    /// Whether ``compressAll(_:into:)`` at quality 1 takes the fragment encoder (on by default); tests and size
    /// reports turn it off to reach the engine's one-shot.
    public var allowsFragments = true

    /// Input room in the streaming window beyond the history.
    static var area: Int { 256 << 10 }
    /// Input kept back from compression until more arrives, so matches can reach past it.
    static var lookahead: Int { 1024 }

    /// Creates an encoder, allocating its tables and window.
    ///
    /// - Parameters:
    ///   - quality: 1 (fastest) through 9; 0 runs as 1, 10 and 11 (and higher) as 9. Negative qualities trap;
    ///     `Compressor` throws for them instead.
    ///   - windowBits: log2 of the window (how far back matches reach), 10 through 24; others trap. The streaming
    ///     window takes `2^windowBits` bytes plus 256 KB.
    public init(quality: Int = 5, windowBits: Int = 22) {
        precondition(quality >= 0, "Brotli qualities are 0 through 11")
        precondition((10...24).contains(windowBits), "Brotli windows are 10 through 24 bits")
        self.quality = min(max(quality, 1), 9)
        self.windowBits = windowBits
        engine = BrotliEngine(quality: self.quality, windowBits: self.windowBits)
        window = StagingBuffer(count: (1 &<< self.windowBits) &+ Self.area)
    }

    /// Prepares to encode a new stream, discarding anything not delivered. Keeps the allocations.
    public mutating func reset() {
        // The engine is untouched until a stream's header is written (quality 1's one-shot never touches it).
        if headerWritten { engine.reset() }
        windowEnd = 0
        position = 0
        headerWritten = false
        isFinished = false
        flushed = false
    }

    /// Starts the next stream's table positions at `base + 1`: tests start a stream just below 2^32 so its positions
    /// wrap within it (`BrotliMatcher.streamBase` says why that's harmless), which would otherwise take 4 GiB of input.
    /// Call on a new or reset encoder.
    package mutating func setStreamBase(_ base: UInt32) {
        engine.setStreamBase(base)
    }

    /// An upper bound on the compressed size of `byteCount` bytes, for one ``compressAll(_:into:)`` call:
    /// the input in uncompressed meta-blocks, with their headers.
    ///
    /// - Parameter byteCount: The input's size.
    /// - Returns: A size no stream of that input exceeds.
    public static func maximumCompressedSize(forByteCount byteCount: Int) -> Int {
        byteCount &+ (byteCount &>> 14) &* 8 &+ 32
    }

    /// Encodes `input` as one whole stream, appending it to `output`.
    ///
    /// Every call starts a new stream: an encoder used before (by any call) starts over as after ``reset()``,
    /// keeping its memory; a fresh or reset one pays nothing for that.
    ///
    /// - Parameters:
    ///   - input: All the data.
    ///   - output: Where to append the stream.
    /// - Throws: ``BytesError/insufficientCapacity`` if the stream doesn't fit (`output` then holds part of
    ///   it). ``maximumCompressedSize(forByteCount:)`` bytes of free capacity are always enough.
    public mutating func compressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) {
        if headerWritten { reset() }
        // Quality 1 one-shot: Google's fragment encoder, about half the engine's instructions, Google's bytes. Only
        // whole inputs (a fragment meta-block inside an engine stream would desynchronize the decoder's last
        // distances) and windows of 18 bits and up (its header says at least 18 while its calls are the window's
        // size, so a smaller window could get distances past it). The engine isn't touched: `headerWritten` stays
        // false, and the next call starts a new stream without resetting it.
        if quality == 1 && windowBits >= 18 && allowsFragments {
            try fragment.compressAll(input, windowBits: windowBits, into: &output)
            return
        }
        engine.writeStreamHeader()
        headerWritten = true
        var position = 0
        let end = input.byteCount
        while position < end {
            try deliverAll(into: &output)
            position = engine.compressMetablock(input, from: position, limit: end, dataEnd: end, origin: 0, isWhole: true)
        }
        engine.writeLastEmptyMetablock()
        try deliverAll(into: &output)
    }

    private mutating func deliverAll(into output: inout OutputRawSpan) throws(BytesError) {
        _ = deliver(into: &output)
        guard engine.stagedByteCount == 0 else { throw .insufficientCapacity }
    }

    /// Encodes as much of `input` as it can, appending output to `output`, continuing the current stream.
    ///
    /// Input is copied into the encoder's window; ``TransformProgress/consumed`` falls short of `input` only when
    /// the output is full. Keep calling with the same `flush` until the status is `needsInput` (or
    /// `finished`).
    ///
    /// - Parameters:
    ///   - input: The next bytes to compress.
    ///   - output: Where to append compressed bytes.
    ///   - flush: ``TransformFlush/flush`` ends the output on a byte boundary the decoder can decode everything
    ///     up to (an empty metadata block after the current meta-block); ``TransformFlush/finish`` ends the stream.
    /// - Returns: What was consumed and produced, and why it returned.
    public mutating func compress(
        _ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush = .none
    ) throws(BytesError) -> TransformProgress {
        if !headerWritten {
            engine.writeStreamHeader()
            headerWritten = true
        }
        var consumed = 0
        var produced = 0
        while true {
            produced &+= deliver(into: &output)
            if engine.stagedByteCount > 0 {
                return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput)
            }
            if isFinished {
                return TransformProgress(consumed: consumed, produced: produced, status: .finished)
            }
            if consumed < input.byteCount {
                let room = window.count &- windowEnd
                if room > 0 {
                    let count = min(room, input.byteCount &- consumed)
                    var span = window.mutableSpan
                    span.copyBytes(from: input.extracting(consumed..<(consumed &+ count)), toByteOffset: windowEnd)
                    windowEnd &+= count
                    consumed &+= count
                    flushed = false
                } else if position < windowEnd &- Self.lookahead {
                    compressMetablock(limit: windowEnd &- Self.lookahead)
                } else {
                    slide()
                }
                continue
            }
            switch flush {
            case .none:
                return TransformProgress(consumed: consumed, produced: produced, status: .needsInput)
            case .flush:
                if position < windowEnd {
                    compressMetablock(limit: windowEnd)
                } else if !flushed {
                    engine.writeFlushMarker()
                    flushed = true
                } else {
                    return TransformProgress(consumed: consumed, produced: produced, status: .needsInput)
                }
            case .finish:
                if position < windowEnd {
                    compressMetablock(limit: windowEnd, isWhole: true)
                } else {
                    engine.writeLastEmptyMetablock()
                    isFinished = true
                }
            }
        }
    }

    private mutating func compressMetablock(limit: Int, isWhole: Bool = false) {
        let span = window.span.bytes
        position = engine.compressMetablock(span, from: position, limit: limit, dataEnd: windowEnd, origin: engine.windowOrigin, isWhole: isWhole)
    }

    /// Keeps the window's history before ``position`` and everything after it, moving them to the front.
    private mutating func slide() {
        let start = max(0, position &- engine.windowSize)
        guard start > 0 else { return }
        var span = window.mutableSpan
        span.copyBytes(within: start..<windowEnd, toByteOffset: 0)
        position &-= start
        windowEnd &-= start
        engine.windowOrigin &+= start
    }

    private mutating func deliver(into output: inout OutputRawSpan) -> Int {
        let count = min(engine.stagedByteCount, output.freeCapacity)
        guard count > 0 else { return 0 }
        output.append(copying: engine.stagedBytes.extracting(0..<count))
        engine.consumeStaged(count)
        return count
    }
}

/// A command: a run of literals, then a copy (or, for the meta-block's last, nothing).
///
/// `@usableFromInline`: Swift 6.4's default cross-module optimization inlined the encoder's destructor into
/// clients, which then referenced this type's metadata, unexported for an internal type: a link error.
@usableFromInline
struct BrotliCommand: BitwiseCopyable {
    var insert: UInt32
    var copy: UInt32
    /// The distance's code: 0 through 15 for the last distances, otherwise the distance plus 15.
    var distanceCode: UInt32
    /// The insert-and-copy symbol; below 128, the distance is implicit (the last one).
    var symbol: UInt16
    /// How many bytes longer the copy is as coded: a dictionary word whose transform cuts off its end.
    var wordExcess: UInt16 = 0
}

/// The encoder's engine: the hash table, the commands of the meta-block being built, and staged output.
@safe
struct BrotliEngine: ~Copyable {
    let windowSize: Int
    let windowBits: Int
    /// Qualities 1 and 2: a position (absolute, plus 1; 0 is empty) for each hash. Made on the first input (quality 1's one call never uses it).
    private var single = UniqueArray<UInt32>()
    /// Quality 3's and 4's table, and that of 5 to 9: as large as the longest stream so far needed, none until the first (`prepareFinder`).
    private var direct = BrotliDirectTable(bits: 0)
    private var tagged = BrotliTaggedTable(bucketBits: 0, ways: 0)
    /// The parser's settings, stream position base, and last distances.
    var matcher: BrotliMatcher
    /// Scratch for meta-blocks with block types and contexts (`writeSplitMetablock`).
    var metablock = BrotliMetablockWorkspace()
    /// The stream position of the streaming window's byte 0 (0 for one-shot input).
    var windowOrigin = 0

    /// The meta-block's commands, uninitialized until parsed: a meta-block reads only the ones its parse wrote.
    var commands: UninitializedBuffer<BrotliCommand>
    static var maximumCommands: Int { 65536 }
    /// The same for the meta-blocks with block types (`writeSplitMetablock`), and the most commands they have.
    static var splitMetablockLength: Int { 1 << 19 }
    static var maximumSplitCommands: Int { 1 << 17 }
    /// The longest copy the parser makes.
    static var maximumCopy: Int { 1 << 20 }
    /// The stream's end in the table's position space so far: where the next stream's positions start.
    private var streamEnd = 0
    /// The longest meta-block: shorter ones adapt their codes faster, longer ones pay for codes less often.
    static var metablockLength: Int { 1 << 18 }

    /// Uninitialized until written: only the bytes from `stagingStart` to `stagingEnd`, which the writer wrote, are read.
    var staging: StagingBuffer
    private var stagingStart = 0
    var stagingEnd = 0
    var pendingBits: UInt64 = 0
    var pendingBitCount = 0
    static var stagingCapacity: Int { max(2 &* (metablockLength &+ 24 << 10), splitMetablockLength &+ 24 << 10) }

    init(quality: Int, windowBits: Int) {
        self.windowBits = windowBits
        let windowSize = (1 &<< windowBits) &- 16
        self.windowSize = windowSize
        matcher = BrotliMatcher(quality: quality, windowSize: windowSize)
        commands = UninitializedBuffer(count: matcher.usesFinder ? Self.maximumSplitCommands : Self.maximumCommands)
        staging = StagingBuffer(count: Self.stagingCapacity)
    }

    mutating func reset() {
        movePositions()
        windowOrigin = 0
        streamEnd = 0
        matcher.startStream()
        stagingStart = 0
        stagingEnd = 0
        pendingBits = 0
        pendingBitCount = 0
    }

    /// Moves the table's position space past everything inserted so far and a window more: those entries are then too far
    /// back to match. At a multiple of 4: a direct table's slots are positions' low bits, and a stream's output may not
    /// depend on the streams before it.
    private mutating func movePositions() {
        let next = (UInt64(matcher.streamBase) &+ UInt64(streamEnd) &+ UInt64(windowSize) &+ 4) & ~3
        if next > UInt64(UInt32.max) &- (1 << 30) {
            var span = single.mutableSpan
            span.update(repeating: 0)
            tagged.clear()
            direct.clear()
            matcher.streamBase = 0
        } else {
            matcher.streamBase = UInt32(next)
        }
    }

    // MARK: - Staging

    var stagedByteCount: Int { stagingEnd &- stagingStart }

    var stagedBytes: RawSpan {
        @_lifetime(borrow self)
        get { staging.span.bytes.extracting(stagingStart..<stagingEnd) }
    }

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
    /// - Precondition: The output is byte-aligned (after a flush marker or the last meta-block).
    mutating func takeStaged(swapping buffer: inout StagingBuffer) -> Range<Int> {
        precondition(pendingBitCount == 0 && buffer.count == Self.stagingCapacity)
        swap(&staging, &buffer)
        let range = stagingStart..<stagingEnd
        stagingStart = 0
        stagingEnd = 0
        return range
    }

    /// Runs `body` with a bit writer at the end of the staged output, then keeps what it wrote. The writers
    /// flush unchecked (`unsafeFlush`): a meta-block is written compressed only if all of it is smaller than its data stored,
    /// so it takes at most its input plus a few bytes, and its header before that's known under 24 KB. ``stagingCapacity``
    /// holds 512 KB of input and that. The one-shot and streaming encoders deliver the staged bytes before each meta-block,
    /// and a parallel lane's chunk, two meta-blocks or more, is at most 512 KB in all.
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

    /// WBITS (RFC 7932, 9.1).
    mutating func writeStreamHeader() {
        let bits = windowBits
        withWriter { writer in
            switch bits {
            case 16: writer.add(0, bitCount: 1)
            case 17: writer.add(0b000_0001, bitCount: 7)
            case 18...24: writer.add(UInt64(bits &- 17) &<< 1 | 1, bitCount: 4)
            default: writer.add(UInt64(bits &- 8) &<< 4 | 1, bitCount: 7) // 10 through 15
            }
        }
    }

    /// ISLAST and ISLASTEMPTY, padded to a byte.
    mutating func writeLastEmptyMetablock() {
        withWriter { writer in
            writer.add(0b11, bitCount: 2)
            writer.alignToByte()
        }
    }

    /// An empty metadata block, padded to a byte: everything before it can be decoded (Google's flush).
    mutating func writeFlushMarker() {
        withWriter { writer in
            // ISLAST 0, MNIBBLES 3 (metadata), reserved 0, MSKIPBYTES 0.
            writer.add(0b00_0_11_0, bitCount: 6)
            writer.alignToByte()
        }
    }

    // MARK: - Compressing

    /// Compresses `buffer[start..<limit]` (or less: the meta-block length, the command store) into one
    /// meta-block, matches reaching up to `dataEnd` and back up to the window.
    ///
    /// - Parameters:
    ///   - origin: The stream position of `buffer[0]`.
    ///   - isWhole: Whether the stream ends at `dataEnd`, so that its tables need be no larger than that takes.
    /// - Returns: Where the meta-block ended.
    mutating func compressMetablock(_ buffer: RawSpan, from start: Int, limit: Int, dataEnd: Int, origin: Int, isWhole: Bool) -> Int {
        let end = min(limit, start &+ (matcher.splitsBlocks ? Self.splitMetablockLength : Self.metablockLength))
        let commandCount: Int
        let parsedEnd: Int
        let distancesBefore = matcher.distanceCache
        if matcher.usesFinder {
            prepareFinder(byteCount: origin &+ dataEnd, isWhole: isWhole, start: start, origin: origin)
            var commands = commands.mutableSpan
            switch matcher.quality {
            case 3: (parsedEnd, commandCount) = matcher.parseTwoWays(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, direct)
            case 4: (parsedEnd, commandCount) = matcher.parseFourWays(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, direct)
            case 5: (parsedEnd, commandCount) = matcher.parseTagged(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, tagged)
            default: (parsedEnd, commandCount) = matcher.parseDeep(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, tagged)
            }
        } else {
            makeSingle()
            var commands = commands.mutableSpan
            var table = single.mutableSpan
            (parsedEnd, commandCount) = matcher.parseSingle(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, &table)
        }
        let isCompressed = matcher.splitsBlocks
            ? writeSplitMetablock(buffer, from: start, to: parsedEnd, commandCount: commandCount)
            : writeMetablock(buffer, from: start, to: parsedEnd, commandCount: commandCount)
        if !isCompressed {
            // Stored uncompressed: the decoder never sees these commands, so their distances never reach its
            // last distances. Neither may they reach the encoder's.
            matcher.distanceCache = distancesBefore
        }
        streamEnd = max(streamEnd, origin &+ parsedEnd)
        return parsedEnd
    }

    /// Chooses the finder's table for a stream of `byteCount` bytes so far: at its start, and again when it outgrows the
    /// one it has. Then the history goes into the new one (`BrotliMatcher.parse` inserts it: what `insertedEnd` says is missing).
    private mutating func prepareFinder(byteCount: Int, isWhole: Bool, start: Int, origin: Int) {
        guard byteCount > matcher.shape.capacity else { return }
        let isFirst = matcher.shape.capacity == 0
        matcher.chooseShape(byteCount: byteCount, isWhole: isWhole)
        makeTable()
        guard !isFirst else { return }
        // This stream's entries were put where the smaller table's hash said: none may look like the new one's.
        streamEnd = max(streamEnd, origin &+ start)
        movePositions()
        matcher.insertedEnd = origin &+ max(0, start &- windowSize)
    }

    private mutating func makeSingle() {
        if single.isEmpty { single = UniqueArray(repeating: 0, count: 1 &<< BrotliMatcher.singleBits) }
    }

    /// Makes the finder's table if there's none as large as the stream's shape.
    private mutating func makeTable() {
        let bits = matcher.shape.bits
        if matcher.quality < 5 {
            if direct.bits < bits { direct = BrotliDirectTable(bits: bits) }
        } else if tagged.bucketBits < bits {
            tagged = BrotliTaggedTable(bucketBits: bits, ways: matcher.ways)
        }
    }

    /// Inserts `buffer[start..<end]` into the hash table without emitting anything: history for a stream
    /// that continues at `end` in another engine's output (a parallel encoder's chunk, which ends with the buffer). Call after
    /// ``reset()``.
    mutating func prime(_ buffer: RawSpan, from start: Int, to end: Int, origin: Int) {
        if matcher.usesFinder {
            // The parse inserts them: the history is what it's missing.
            matcher.chooseShape(byteCount: buffer.byteCount &- start, isWhole: true)
            makeTable()
            matcher.insertedEnd = origin &+ start
            return
        }
        makeSingle()
        var table = single.mutableSpan
        matcher.primeSingle(buffer, from: start, to: min(end, buffer.byteCount &- 8), origin: origin, &table)
    }

    /// Starts the next stream's table positions at `base + 1`: tests start a stream just below 2^32 so its positions
    /// wrap within it, which would otherwise take 4 GiB of input. Call on a new or reset engine.
    mutating func setStreamBase(_ base: UInt32) {
        matcher.streamBase = base
    }

    /// Forgets the last distances, for a stream that continues another engine's: the decoder's are then
    /// unknown here. Each becomes a distance beyond any window, which no match equals or comes within 3 of,
    /// so no command refers to one until this engine's own distances have replaced it, and the stream decodes
    /// the same whatever the decoder's were.
    mutating func forgetDistances() {
        let unknown = 1 << 40
        matcher.distanceCache = [unknown, unknown, unknown, unknown]
    }

    // Google's scores: a literal byte saved is worth 135, a bit of distance costs 30.
    static var scoreBase: Int { 1920 }

    @inline(__always)
    static func score(length: Int, distance: Int) -> Int {
        scoreBase &+ 135 &* length &- 30 &* (63 &- distance.leadingZeroBitCount)
    }

    @inline(__always)
    static func lastDistanceScore(length: Int, cacheIndex: Int) -> Int {
        let penalty = cacheIndex == 0 ? 0 : 39 &+ ((0x1CA10 &>> (cacheIndex & 0xE)) & 0xE)
        return 135 &* length &+ scoreBase &+ 15 &- penalty
    }
}

/// The parser's settings and state, a value apart from the engine's tables and buffers: the parse borrows
/// those mutably, which a method of the engine itself couldn't do.
///
/// Here with the parse of qualities 1 and 2, whose table has one entry a hash; `BrotliMatchFinders.swift` has that of 3 to 9.
struct BrotliMatcher {
    let quality: Int
    let windowSize: Int
    /// The absolute position of the current stream's byte 0: streams follow each other in the table's
    /// position space, so older streams' entries are out of every window and the table needn't be cleared.
    ///
    /// Positions are `UInt32`s, and a stream past 4 GiB wraps them. Every comparison of two is a wrapping difference
    /// (`absolute &- entry`), which is the exact distance for anything a window apart, so the wrap is harmless: an
    /// entry 2^32 or more back reads as a nearer position, but every candidate is a position in the window whose bytes
    /// are compared before it's used (as for any stale entry). In the one-entry table (qualities 1 and 2) one position
    /// in 2^32 is stored as 0 and read as empty; in buckets, empty slots read as near positions for a window's worth after
    /// the wrap, and are compared like the rest (so a stream that wraps may differ by some bytes from a fresh encoder's).
    /// Tests: `BrotliEncoderTests.positionsWrapWithinAStream` (from just below 2^32), and a 4.5 GiB stream in the bulk set.
    var streamBase: UInt32 = 0
    /// The last four distances, the most recent first.
    var distanceCache: InlineArray<4, Int> = [4, 11, 15, 16]
    /// The finder's table for this stream, chosen where it starts and when it outgrows it.
    var shape = Shape()
    /// The stream position up to which the finder's parse has inserted positions (or passed over them).
    var insertedEnd = 0
    /// The static dictionary's lookups this stream, and how many found a word: it's looked in while one in 128 does (Google's rule).
    var dictionaryLookups = 0
    var dictionaryMatches = 0

    init(quality: Int, windowSize: Int) {
        self.quality = quality
        self.windowSize = windowSize
    }

    /// Whether the parse is that of `BrotliMatchFinders.swift`, with its tables: quality 3 and up.
    var usesFinder: Bool { quality >= 3 }
    /// Whether meta-blocks have block types and literal contexts (`writeSplitMetablock`), and so are longer: quality 4 and up.
    var splitsBlocks: Bool { quality >= 4 }

    /// A finder's table: how much of the one there is a stream uses, and how it hashes. A stream's own data decides, never what the table held
    /// before: a used encoder writes what a fresh one does.
    struct Shape {
        /// log2 of a direct table's entries (qualities 3 and 4), or of a tagged one's buckets.
        var bits = 0
        /// How many bytes are hashed.
        var hashLength = 0
        /// The stream's length up to which this is its shape; 0 before there is one.
        var capacity = 0
    }

    /// The entries of a tagged table's bucket (Google's, but that its quality 5 has 16 and 6 has 32 only from 1 MB on).
    var ways: Int {
        switch quality {
        case ...5: 16
        case 6: 32
        case 7: 64
        case 8: 128
        default: 256
        }
    }

    /// The input from which on quality 4 has 2^20 entries of 7-byte strings, and that from which 5 and up hash 5 bytes, not 4.
    static var largeInput: Int { 1 << 20 }
    static var longerHashInput: Int { 100_000 }

    /// Chooses the shape for a stream of `byteCount` bytes so far: of `isWhole`, all of it. Small tables for small streams: making (and zeroing) a large one costs more than compressing a few KB does. A
    /// stream that goes on gets one for eight times what it has, 64 KB at least, so growing stays a small part of its work.
    mutating func chooseShape(byteCount: Int, isWhole: Bool) {
        let expected = min(isWhole ? byteCount : max(byteCount &* 8, 1 << 16), windowSize)
        let log = 64 &- max(expected &- 1, 1).leadingZeroBitCount
        // Google's shapes for inputs from 1 MB on: longer inputs have enough longer matches, and buckets of longer strings reach farther back.
        let isLarge = byteCount >= Self.largeInput
        let largest: Int
        switch quality {
        case 3: (shape.bits, largest, shape.hashLength) = (min(max(log &+ 2, 10), 17), 17, 5)
        case 4: (shape.bits, largest, shape.hashLength) = isLarge ? (20, 20, 7) : (min(max(log &+ 2, 10), 17), 17, 5)
        default:
            // Entries for each position: 4 at quality 5, 2 above, and 1 at 9, whose buckets even them out (2 there make a large text 0.4%
            // smaller, for 42 MB in place of 21).
            let spare = quality == 5 ? 2 : quality < 9 ? 1 : 0
            let wayBits = ways.trailingZeroBitCount
            (shape.bits, largest, shape.hashLength) = (min(max(log &+ spare, 10) &- wayBits, 15), 15, byteCount >= Self.longerHashInput ? 5 : 4)
        }
        if isWhole {
            shape.capacity = .max
        } else if shape.bits < largest && expected < windowSize {
            shape.capacity = expected
        } else {
            // A longer hash is still to come, or nothing is.
            shape.capacity = quality == 4 && !isLarge ? Self.largeInput : quality > 4 && shape.hashLength == 4 ? Self.longerHashInput : .max
        }
    }

    /// Forgets the stream before: its last distances and what was chosen for it.
    mutating func startStream() {
        distanceCache = [4, 11, 15, 16]
        shape = Shape()
        insertedEnd = 0
        dictionaryLookups = 0
        dictionaryMatches = 0
    }

    // The engine's helpers, by their short names.
    @inline(__always) static func command(insert: Int, copy: Int, distanceCode: Int) -> BrotliCommand {
        BrotliEngine.command(insert: insert, copy: copy, distanceCode: distanceCode)
    }

    static var maximumCopy: Int { BrotliEngine.maximumCopy }

    /// Google's `ComputeDistanceCode`: a short code for the last distances and the last two plus or minus 1
    /// to 3, or the distance plus 15.
    @inline(__always)
    static func distanceCode(_ distance: Int, _ distanceCache: InlineArray<4, Int>) -> Int {
        let last = distanceCache[0]
        let second = distanceCache[1]
        if distance == last { return 0 }
        if distance == second { return 1 }
        let offset0 = distance &+ 3 &- last
        if offset0 >= 0 && offset0 < 7 { return (0x975_0468 &>> (4 &* offset0)) & 0xF }
        let offset1 = distance &+ 3 &- second
        if offset1 >= 0 && offset1 < 7 { return (0xFDB_1ACE &>> (4 &* offset1)) & 0xF }
        if distance == distanceCache[2] { return 2 }
        if distance == distanceCache[3] { return 3 }
        return distance &+ 15
    }

    // MARK: Qualities 1 and 2

    /// log2 of the one-entry table's entries.
    static var singleBits: Int { 17 }
    /// Bytes the one-entry table hashes and compares: its matches' minimum length.
    static var singleHashLength: Int { 6 }
    /// The positions at a copy's end inserted into it.
    static var singleInsertions: Int { 5 }

    /// The one-entry table's hash: the first `singleHashLength` bytes, multiplied (Google's `kHashMul64`).
    @inline(__always)
    static func singleKey(_ buffer: RawSpan, _ position: Int) -> (key: Int, head: UInt64) {
        let head = WordReads.load64(buffer, position) & (UInt64.max &>> UInt64(64 &- 8 &* singleHashLength))
        let key = Int(truncatingIfNeeded: ((head &<< UInt64(64 &- 8 &* singleHashLength)) &* 0x1FE3_5A7B_D357_9BD3) &>> UInt64(64 &- singleBits))
        return (key, head)
    }

    /// The best match at `position`: the last distance, then the table's position (``singleHashLength`` bytes hashed and
    /// compared). Inserts `position`.
    @inline(always)
    func findSingleMatch(
        _ buffer: RawSpan, _ position: Int, maxLength: Int, maxDistance: Int, origin: Int, _ table: inout MutableSpan<UInt32>
    ) -> (length: Int, distance: Int, score: Int) {
        var best = (length: 0, distance: 0, score: 0)
        let last = distanceCache[0]
        if last <= maxDistance {
            let length = DeflateCompressor.extend(buffer, position, position &- last, from: 0, maxLength: maxLength)
            if length >= 3 { best = (length, last, BrotliEngine.lastDistanceScore(length: length, cacheIndex: 0)) }
        }
        let absolute = streamBase &+ UInt32(truncatingIfNeeded: origin &+ position) &+ 1
        let (key, head) = Self.singleKey(buffer, position)
        let entry = table[key]
        table[key] = absolute
        let distance = Int(absolute &- entry)
        if entry != 0 && distance <= maxDistance && distance > 0 && maxLength >= Self.singleHashLength {
            let candidate = position &- distance
            let mask = UInt64.max &>> UInt64(64 &- 8 &* Self.singleHashLength)
            if WordReads.load64(buffer, candidate) & mask == head {
                let length = DeflateCompressor.extend(buffer, position, candidate, from: Self.singleHashLength, maxLength: maxLength)
                let score = BrotliEngine.score(length: length, distance: distance)
                if score > best.score {
                    best = (length, distance, score)
                }
            }
        }
        return best
    }

    /// Inserts positions `start..<end` (each with 8 bytes after it) without searching.
    func primeSingle(_ buffer: RawSpan, from start: Int, to end: Int, origin: Int, _ table: inout MutableSpan<UInt32>) {
        var position = start
        while position < end {
            insertSingle(buffer, position, origin: origin, &table)
            position &+= 1
        }
    }

    /// Inserts `position` without searching.
    @inline(__always)
    private func insertSingle(_ buffer: RawSpan, _ position: Int, origin: Int, _ table: inout MutableSpan<UInt32>) {
        table[Self.singleKey(buffer, position).key] = streamBase &+ UInt32(truncatingIfNeeded: origin &+ position) &+ 1
    }

    /// Parses `buffer[start..<end]` into commands (Google's `CreateBackwardReferences`, not lazy).
    ///
    /// - Returns: Where parsing ended, and the number of commands, the last one literals only.
    @inline(never)
    mutating func parseSingle(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int,
        _ commands: inout MutableSpan<BrotliCommand>, _ table: inout MutableSpan<UInt32>
    ) -> (end: Int, commandCount: Int) {
        var position = start
        var insert = 0
        var count = 0
        let limit = BrotliEngine.maximumCommands &- 1
        let skipWindow = 64
        var skipFrom = position &+ skipWindow
        // A match needs 8 bytes to hash and compare; near the end, only literals.
        while position &+ 8 <= end && count < limit {
            // Capped so a meta-block stays far below Brotli's 2^24-byte limit.
            let maxLength = min(dataEnd &- position, Self.maximumCopy)
            let maxDistance = min(origin &+ position, windowSize)
            let match = findSingleMatch(buffer, position, maxLength: maxLength, maxDistance: maxDistance, origin: origin, &table)
            guard match.length >= 4 || (match.length == 3 && match.distance == distanceCache[0]) else {
                insert &+= 1
                position &+= 1
                // Long without a match: skip ahead, hashing less often (incompressible data).
                if position > skipFrom {
                    let step = position > skipFrom &+ 4 &* skipWindow ? 4 : 2
                    let jump = min(position &+ step &* 4, end &- 8)
                    while position < jump {
                        insertSingle(buffer, position, origin: origin, &table)
                        insert &+= step
                        position &+= step
                    }
                }
                continue
            }
            let code = Self.distanceCode(match.distance, distanceCache)
            if code != 0 {
                distanceCache[3] = distanceCache[2]
                distanceCache[2] = distanceCache[1]
                distanceCache[1] = distanceCache[0]
                distanceCache[0] = match.distance
            }
            commands[count] = Self.command(insert: insert, copy: match.length, distanceCode: code)
            count &+= 1
            // Insert the copy's last 5 positions, as Google's fast qualities do (the search inserted the first). Against all of them: 4–22% faster,
            // output -10% (xml: an entry keeps a later position) to +4.4% (Main.css); 2 or 8 move further along that
            // curve (see Benchmarks/RESULTS.md).
            let copyEnd = min(position &+ match.length, end &- 8)
            var inserted = max(position &+ 1, copyEnd &- Self.singleInsertions)
            while inserted < copyEnd {
                insertSingle(buffer, inserted, origin: origin, &table)
                inserted &+= 1
            }
            position &+= match.length
            insert = 0
            skipFrom = position &+ 2 &* match.length &+ skipWindow
        }
        if position < end {
            insert &+= end &- position
            position = end
        }
        commands[count] = BrotliCommand(insert: UInt32(insert), copy: 0, distanceCode: 0, symbol: 0)
        return (position, count &+ 1)
    }
}

extension BrotliEngine {
    /// A command, with its insert-and-copy symbol (Google's `GetInsertLengthCode`, `GetCopyLengthCode`, and
    /// `CombineLengthCodes`).
    @inline(__always)
    static func command(insert: Int, copy: Int, distanceCode: Int) -> BrotliCommand {
        let insertCode = insertLengthCode(insert)
        let copyCode = copyLengthCode(copy)
        let low = (copyCode & 7) | (insertCode & 7) &<< 3
        let symbol: Int
        if distanceCode == 0 && insertCode < 8 && copyCode < 16 {
            symbol = copyCode < 8 ? low : low | 64
        } else {
            var offset = 2 &* ((copyCode &>> 3) &+ 3 &* (insertCode &>> 3))
            offset = (offset &<< 5) &+ 0x40 &+ ((0x52_0D40 &>> offset) & 0xC0)
            symbol = offset | low
        }
        return BrotliCommand(insert: UInt32(insert), copy: UInt32(copy), distanceCode: UInt32(distanceCode), symbol: UInt16(symbol))
    }

    @inline(__always)
    static func insertLengthCode(_ length: Int) -> Int {
        if length < 6 { return length }
        if length < 130 {
            let bits = (63 &- (length &- 2).leadingZeroBitCount) &- 1
            return (bits &<< 1) &+ ((length &- 2) &>> bits) &+ 2
        }
        if length < 2114 { return (63 &- (length &- 66).leadingZeroBitCount) &+ 10 }
        if length < 6210 { return 21 }
        if length < 22594 { return 22 }
        return 23
    }

    @inline(__always)
    static func copyLengthCode(_ length: Int) -> Int {
        if length < 10 { return length &- 2 }
        if length < 134 {
            let bits = (63 &- (length &- 6).leadingZeroBitCount) &- 1
            return (bits &<< 1) &+ ((length &- 6) &>> bits) &+ 4
        }
        if length < 2118 { return (63 &- (length &- 70).leadingZeroBitCount) &+ 12 }
        return 23
    }

    /// The distance symbol and its extra bits (NPOSTFIX 0, NDIRECT 0): `code` itself below 16, otherwise
    /// two symbols per power of two of the distance plus 3.
    @inline(__always)
    static func distanceSymbol(_ code: Int) -> (symbol: Int, extraBits: Int, extra: Int) {
        guard code >= 16 else { return (code, 0, 0) }
        let value = code &- 12 // The distance plus 3.
        let bits = (63 &- value.leadingZeroBitCount) &- 1
        let prefix = (value &>> bits) & 1
        return (16 &+ 2 &* (bits &- 1) &+ prefix, bits, value &- ((2 &+ prefix) &<< bits))
    }

    // MARK: - Writing meta-blocks

    /// Writes the meta-block of `buffer[start..<end]` from the parsed commands: compressed with three prefix
    /// codes, or uncompressed if that's smaller.
    ///
    /// - Returns: Whether it was written compressed (with the commands).
    private mutating func writeMetablock(_ buffer: RawSpan, from start: Int, to end: Int, commandCount: Int) -> Bool {
        let length = end &- start
        guard length > 0 else { return true }
        if !Self.shouldCompress(buffer, from: start, to: end, commands.span.extracting(0..<commandCount)) {
            writeUncompressedMetablock(buffer, from: start, to: end)
            return false
        }
        var literalCounts = InlineArray<256, UInt32>(repeating: 0)
        var commandCounts = InlineArray<704, UInt32>(repeating: 0)
        var distanceCounts = InlineArray<64, UInt32>(repeating: 0)
        let lastSymbol: Int
        do {
            let commandList = commands.span.extracting(0..<commandCount)
            var position = start
            for index in 0..<commandCount {
                let command = commandList[index]
                for offset in 0..<Int(command.insert) {
                    literalCounts[Int(WordReads.byte(buffer, position &+ offset))] &+= 1
                }
                position &+= Int(command.insert) &+ Int(command.copy)
                guard command.copy > 0 else { continue }
                commandCounts[Int(command.symbol)] &+= 1
                if command.symbol >= 128 {
                    distanceCounts[Self.distanceSymbol(Int(command.distanceCode)).symbol] &+= 1
                }
            }
            // The last command has no copy: its insert-and-copy symbol still has to be coded (copy length code
            // 0 means a copy of 2, ignored at the meta-block's end).
            let last = commandList[commandCount &- 1]
            lastSymbol = Int(Self.command(insert: Int(last.insert), copy: 2, distanceCode: 0).symbol)
            if last.insert > 0 {
                commandCounts[lastSymbol] &+= 1
            }
        }

        var literalCodes = BrotliCode<256>()
        var commandCodes = BrotliCode<704>()
        var distanceCodes = BrotliCode<64>()
        literalCodes.build(literalCounts.span, maximumLength: 15)
        commandCodes.build(commandCounts.span, maximumLength: 15)
        distanceCodes.build(distanceCounts.span, maximumLength: 15)

        // Estimate: the codes' bits for the data, against storing it.
        var bits = 0
        do {
            let lengths = literalCodes.lengths.span
            let counts = literalCounts.span
            for symbol in 0..<256 {
                bits &+= Int(counts[symbol]) &* Int(lengths[symbol])
            }
        }
        do {
            let lengths = commandCodes.lengths.span
            let counts = commandCounts.span
            for symbol in 0..<704 where counts[symbol] != 0 {
                let cell = symbol &>> 6
                let insertCode = Int(Brotli.cellInsertCodes[cell]) &+ (symbol &>> 3 & 7)
                let copyCode = Int(Brotli.cellCopyCodes[cell]) &+ (symbol & 7)
                bits &+= Int(counts[symbol]) &* (Int(lengths[symbol]) &+ Int(Brotli.insertExtraBits[insertCode]) &+ Int(Brotli.copyExtraBits[copyCode]))
            }
        }
        do {
            let lengths = distanceCodes.lengths.span
            let counts = distanceCounts.span
            for symbol in 0..<64 where counts[symbol] != 0 {
                let extra = symbol < 16 ? 0 : 1 &+ ((symbol &- 16) &>> 1)
                bits &+= Int(counts[symbol]) &* (Int(lengths[symbol]) &+ extra)
            }
        }
        // The trees cost about 300 bytes at most; data that doesn't shrink by more goes uncompressed, at qualities 1 and 2 before they're made.
        if matcher.quality < 3 && bits / 8 &+ 300 >= length {
            writeUncompressedMetablock(buffer, from: start, to: end)
            return false
        }

        // Unsafe: unchecked flushes, here and in the functions writing the codes and commands. Safe: the
        // codes' descriptions take under 1 KB, and the commands are written only when all of it is smaller than the data stored,
        // which the staging buffer holds (see `withWriter`).
        var span = staging.mutableSpan
        var writer = BitWriter(MutableRawSpan(mutating: &span), byteOffset: stagingEnd, bits: pendingBits, bitCount: pendingBitCount)
        let firstBit = writer.bitPosition
        Self.writeMetablockLength(length, isUncompressed: false, to: &writer)
        // One block type per category, NPOSTFIX 0, NDIRECT 0, context mode 0 (LSB6), one literal tree, one
        // distance tree: 1 + 1 + 1 + 2 + 4 + 2 + 1 + 1 bits.
        writer.add(0, bitCount: 13)
        unsafe writer.unsafeFlush()
        literalCodes.store(to: &writer)
        commandCodes.store(to: &writer)
        distanceCodes.store(to: &writer)
        // And what they did cost: all of it, against the data stored (a header of 3 to 4 bytes, and a byte's padding). Nothing before
        // `stagingEnd` has changed, so the meta-block is forgotten by not moving it.
        if writer.bitPosition &- firstBit &+ bits >= (length &+ 4) &* 8 {
            writeUncompressedMetablock(buffer, from: start, to: end)
            return false
        }
        Self.writeCommands(
            buffer, from: start, commands.span.extracting(0..<commandCount), lastSymbol: lastSymbol,
            literals: literalCodes, commands: commandCodes, distances: distanceCodes, to: &writer
        )
        stagingEnd = writer.byteOffset
        pendingBits = writer.pendingBits
        pendingBitCount = writer.pendingBitCount
        return true
    }

    /// Google's `ShouldCompress`: false for a meta-block of almost only literals (fewer commands than one per 256
    /// bytes, over 99% literals) whose literals, sampled every 13th byte, carry more than 7.92 bits each. Such a
    /// block is stored without counting every literal and building its codes, which incompressible input otherwise
    /// paid for each meta-block before storing it anyway.
    ///
    /// - Parameter piece: How many bytes to sample at a time, for meta-blocks that change their codes along the way: different alphabets one
    ///   after the other look like none together (Google's quality 4 stores them). At least 64 KB, for enough samples of 256 values.
    static func shouldCompress(_ buffer: RawSpan, from start: Int, to end: Int, _ commands: Span<BrotliCommand>, piece: Int = .max) -> Bool {
        let length = end &- start
        guard commands.count < (length &>> 8) &+ 2 else { return true }
        var literals = 0
        for index in commands.indices {
            literals &+= Int(commands[index].insert)
        }
        guard literals &* 100 > length &* 99 else { return true }
        var start = start
        while (end &- start) / 2 >= piece {
            if isCompressible(buffer, from: start, to: start &+ piece) { return true }
            start &+= piece
        }
        return isCompressible(buffer, from: start, to: end)
    }

    /// Whether the bytes, sampled every 13th, carry at most 7.92 bits each.
    private static func isCompressible(_ buffer: RawSpan, from start: Int, to end: Int) -> Bool {
        let length = end &- start
        let sampleRate = 13
        var histogram = InlineArray<256, UInt32>(repeating: 0)
        var position = start
        var samples = 0
        while position < end {
            histogram[Int(WordReads.byte(buffer, position))] &+= 1
            position &+= sampleRate
            samples &+= 1
        }
        // Shannon's bits for the sample, at least one a symbol (Google's `BitsEntropy`).
        var bits = Double(samples) * log2(Double(samples))
        for symbol in 0..<256 where histogram[symbol] != 0 {
            let count = Double(histogram[symbol])
            bits -= count * log2(count)
        }
        return max(bits, Double(samples)) <= Double(length) * 7.92 / Double(sampleRate)
    }

    /// log2 of a positive `x`, to about 1e-6: the exponent, plus the significand's from the series
    /// ln m = 2 atanh((m - 1) / (m + 1)).
    static func log2(_ x: Double) -> Double {
        let m = x.significand
        let z = (m - 1) / (m + 1)
        let z2 = z * z
        let ln = 2 * z * (1 + z2 * (1.0 / 3 + z2 * (1.0 / 5 + z2 * (1.0 / 7 + z2 * (1.0 / 9)))))
        return Double(x.exponent) + ln * 1.442_695_040_888_963_4
    }

    /// ISLAST 0, MNIBBLES, MLEN - 1, ISUNCOMPRESSED.
    static func writeMetablockLength(_ length: Int, isUncompressed: Bool, to writer: inout BitWriter) {
        // Unsafe: an unchecked flush. Safe: the writer is the staging buffer's, which has room for the meta-block
        // this header starts (see `withWriter`).
        let value = length &- 1
        let nibbles = value < 1 &<< 16 ? 4 : value < 1 &<< 20 ? 5 : 6
        writer.add(UInt64(nibbles &- 4) &<< 1, bitCount: 3)
        writer.add(UInt64(value), bitCount: nibbles &* 4)
        writer.add(isUncompressed ? 1 : 0, bitCount: 1)
        unsafe writer.unsafeFlush()
    }

    mutating func writeUncompressedMetablock(_ buffer: RawSpan, from start: Int, to end: Int) {
        withWriter { writer in
            Self.writeMetablockLength(end &- start, isUncompressed: true, to: &writer)
            writer.alignToByte()
            writer.write(buffer.extracting(start..<end))
        }
    }

    /// Writes the commands: each insert-and-copy code and lengths' extra bits, its literals, and its
    /// distance code if it has one.
    @inline(never)
    private static func writeCommands(
        _ buffer: RawSpan, from start: Int, _ commands: Span<BrotliCommand>, lastSymbol: Int,
        literals: borrowing BrotliCode<256>, commands commandCode: borrowing BrotliCode<704>,
        distances: borrowing BrotliCode<64>, to writer: inout BitWriter
    ) {
        // Unsafe: unchecked flushes. Safe: the meta-block's estimate, which these bits are, fits the staging
        // buffer (see `writeMetablock` and `withWriter`).
        let literalCodewords = literals.codewords.span
        let literalLengths = literals.lengths.span
        let commandCodewords = commandCode.codewords.span
        let commandLengths = commandCode.lengths.span
        let distanceCodewords = distances.codewords.span
        let distanceLengths = distances.lengths.span
        var position = start
        for index in commands.indices {
            let command = commands[index]
            let insert = Int(command.insert)
            let copy = Int(command.copy)
            if copy == 0 && insert == 0 { break }
            let symbol = copy == 0 ? lastSymbol : Int(command.symbol)
            let cell = symbol &>> 6
            let insertCode = Int(Brotli.cellInsertCodes[cell]) &+ (symbol &>> 3 & 7)
            let copyCode = Int(Brotli.cellCopyCodes[cell]) &+ (symbol & 7)
            writer.add(UInt64(commandCodewords[symbol]), bitCount: Int(commandLengths[symbol]))
            writer.add(UInt64(insert &- Int(Brotli.insertBases[insertCode])), bitCount: Int(Brotli.insertExtraBits[insertCode]))
            unsafe writer.unsafeFlush()
            let copyValue = copy == 0 ? 0 : copy &- Int(Brotli.copyBases[copyCode])
            writer.add(UInt64(copyValue), bitCount: Int(Brotli.copyExtraBits[copyCode]))
            unsafe writer.unsafeFlush()
            var remaining = insert
            while remaining >= 3 {
                for offset in 0..<3 {
                    let literal = Int(WordReads.byte(buffer, position &+ offset))
                    writer.add(UInt64(literalCodewords[literal]), bitCount: Int(literalLengths[literal]))
                }
                unsafe writer.unsafeFlush()
                position &+= 3
                remaining &-= 3
            }
            while remaining > 0 {
                let literal = Int(WordReads.byte(buffer, position))
                writer.add(UInt64(literalCodewords[literal]), bitCount: Int(literalLengths[literal]))
                position &+= 1
                remaining &-= 1
            }
            unsafe writer.unsafeFlush()
            guard copy > 0 else { break }
            if symbol >= 128 {
                let (distanceSymbol, extraBits, extra) = distanceSymbol(Int(command.distanceCode))
                writer.add(UInt64(distanceCodewords[distanceSymbol]), bitCount: Int(distanceLengths[distanceSymbol]))
                writer.add(UInt64(extra), bitCount: extraBits)
                unsafe writer.unsafeFlush()
            }
            position &+= copy
        }
    }
}

/// A prefix code over an alphabet of `size` symbols: built from counts, written in Brotli's simple or
/// complex form (RFC 7932, 3.4 and 3.5), the complex form's lengths run-length coded as Google's encoder does.
struct BrotliCode<let size: Int> {
    var lengths = InlineArray<size, UInt8>(repeating: 0)
    var codewords = InlineArray<size, UInt32>(repeating: 0)
    /// The used symbols if at most 4, ordered by code length.
    var symbols = InlineArray<4, Int>(repeating: 0)
    var symbolCount = 0

    mutating func build(_ counts: Span<UInt32>, maximumLength: Int) {
        symbolCount = 0
        for symbol in 0..<size where counts[symbol] != 0 {
            if symbolCount < 4 { symbols[symbolCount] = symbol }
            symbolCount &+= 1
            if symbolCount > 4 { break }
        }
        if symbolCount <= 1 {
            // One symbol or none (then symbol 0 stands in): a code of no bits.
            if symbolCount == 0 { symbols[0] = 0 }
            var lengths = lengths.mutableSpan
            for index in 0..<size {
                lengths[index] = 0
            }
            return
        }
        var lengths = lengths.mutableSpan
        var codewords = codewords.mutableSpan
        HuffmanCodeBuilder.build(frequencies: counts, maximumLength: maximumLength, lengths: &lengths, codewords: &codewords)
        if symbolCount <= 4 {
            // Simple codes list symbols by code length (then value).
            for i in 0..<symbolCount {
                for j in (i &+ 1)..<symbolCount where lengths[symbols[j]] < lengths[symbols[i]] {
                    let swap = symbols[i]
                    symbols[i] = symbols[j]
                    symbols[j] = swap
                }
            }
        }
    }

    /// The bits that represent `size - 1`: a simple code's symbol width.
    static var symbolBits: Int {
        var bits = 0
        while (size &- 1) &>> bits != 0 {
            bits &+= 1
        }
        return bits
    }

    func store(to writer: inout BitWriter) {
        store(symbolBits: Self.symbolBits, to: &writer)
    }

    /// `store` for an alphabet of `alphabet` symbols, known at run time, all used ones among them: a simple code's symbols take as many bits as
    /// that one's last.
    func store(alphabet: Int, to writer: inout BitWriter) {
        store(symbolBits: 64 &- (alphabet &- 1).leadingZeroBitCount, to: &writer)
    }

    private func store(symbolBits: Int, to writer: inout BitWriter) {
        if symbolCount <= 4 {
            storeSimple(symbolBits: symbolBits, to: &writer)
        } else {
            storeComplex(to: &writer)
        }
    }

    private func storeSimple(symbolBits: Int, to writer: inout BitWriter) {
        // Unsafe: unchecked flushes. Safe: a code's description is part of its meta-block's estimate, which fits
        // the staging buffer (see `BrotliEngine.withWriter`); so for `storeComplex`.
        let count = max(symbolCount, 1)
        writer.add(1 | UInt64(count &- 1) &<< 2, bitCount: 4) // HSKIP 1, NSYM - 1
        for index in 0..<count {
            writer.add(UInt64(symbols[index]), bitCount: symbolBits)
            unsafe writer.unsafeFlush()
        }
        if count == 4 {
            writer.add(lengths[symbols[0]] == 1 ? 1 : 0, bitCount: 1) // Tree select: 1, 2, 3, 3 or all 2.
        }
        unsafe writer.unsafeFlush()
    }

    /// Google's `BrotliStoreHuffmanTree`: the lengths run-length coded with repeat codes 16 and 17, those
    /// symbols' own code (at most 5 bits, built by the length-limited builder), and its lengths with a fixed code;
    /// the run lengths and the writing are `HuffmanCodeBuilder`'s, shared with the fragment encoder.
    private func storeComplex(to writer: inout BitWriter) {
        var items = InlineArray<size, UInt8>(repeating: 0)
        var extras = InlineArray<size, UInt8>(repeating: 0)
        var itemSpan = items.mutableSpan
        var extraSpan = extras.mutableSpan
        let (itemCount, counts) = HuffmanCodeBuilder.brotliRunLengths(lengths.span, items: &itemSpan, extras: &extraSpan)
        // The code-length code: the fragment encoder's differs (Google's tree), the rest is shared.
        var used = 0
        var only = 0
        for symbol in 0..<18 where counts[symbol] != 0 {
            used &+= 1
            only = symbol
        }
        // Literals, not `init(repeating:)`, whose closure stayed out of line.
        var codeLengths: InlineArray<18, UInt8> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var codeCodewords: InlineArray<18, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        if used == 1 {
            codeLengths[only] = 1 // Sent as length 1; the symbols then take no bits.
        } else {
            var lengthSpan = codeLengths.mutableSpan
            var codewordSpan = codeCodewords.mutableSpan
            HuffmanCodeBuilder.build(frequencies: counts.span, maximumLength: 5, lengths: &lengthSpan, codewords: &codewordSpan)
        }
        // Unsafe: unchecked flushes. Safe: the code's description is part of its meta-block's estimate, which fits
        // the staging buffer (see `storeSimple`).
        unsafe HuffmanCodeBuilder.writeBrotliTree(
            items: itemSpan.span.extracting(0..<itemCount), extras: extraSpan.span.extracting(0..<itemCount), codeLengths: codeLengths.span,
            codewords: codeCodewords.span, to: &writer
        )
    }
}
