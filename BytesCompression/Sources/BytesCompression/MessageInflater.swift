internal import Bytes

// The message decoder's engine. `InflateStream`'s design with three differences: output goes into the caller's room, so a
// match that begins before it copies from a ring of the last window (`history`); the fast loop also runs over a message's
// last bytes, which come with zeros after them (`padding`), and whether it ran past the end is checked once, after it; and
// without entries for two symbols the literal table's root is at most 10 bits, not 11: half the entries to write for each
// dynamic block, of which a small message has one, and tables half the size for a connection that only has those.

/// Where a connection's messages are decoded: the block being read, its tables, and the history.
@safe
struct MessageInflater: ~Copyable {
    let windowBits: Int

    /// The fixed codes' tables: one copy for all decoders with the largest window.
    private let fixedTables: [UInt32]
    private let prototypes = MessageTables.prototypes
    /// The current dynamic block's tables: literals and lengths, distances, and the header's own code. Laid out as
    /// ``smallLayout`` until a block is worth entries for two symbols, and as ``largeLayout`` from then on.
    private var tables = UninitializedBuffer<UInt32>(count: 1)
    /// The root's width in the current dynamic block's literal table.
    private var literalRootBits = 0
    /// The bytes the current block has made so far, and all that the message's last one did: how large the next may be.
    private var blockByteCount = 0
    private var lastBlockByteCount = Int.max

    /// The last output, a ring of a window's size.
    private var history = StagingBuffer(count: 1)
    /// Where the ring's next byte goes, and how many it holds.
    private var historyEnd = 0
    private var historyCount = 0

    private enum Stage {
        case blockHeader, stored, fixed, dynamic
    }

    private var stage = Stage.blockHeader
    private var isFinalBlock = false
    private var storedRemaining = 0
    /// The rest of a match that the room ended within.
    private var matchRemaining = 0
    private var matchDistance = 0

    static var distanceRootBits: Int { InflateStream.distanceRootBits }
    /// Room for any code's tables: 1,334 entries for literals and lengths with a 10-bit root (zlib's `enough 286 10 15`),
    /// 402 for distances with 8. 9 KB.
    static var smallLayout: InflateTableLayout {
        InflateTableLayout(literals: 0, literalCount: 1536, literalRootBits: 10, distances: 1536, codeLengths: 2048)
    }

    /// Room for entries for two symbols too: 20 KB.
    static var largeLayout: InflateTableLayout { .large(literalRootBits: 10) }

    private var layout: InflateTableLayout { tables.count == Self.largeLayout.count ? Self.largeLayout : Self.smallLayout }

    /// The zeros a message's end needs after it: the bit buffer starts up to 8 bytes past it, and an iteration of
    /// the fast loop needs ``fastInput`` from there.
    static var padding: Int { 40 }
    /// Input the fast loop needs from the byte its bit buffer loads next.
    static var fastInput: Int { 32 }
    static var fastRoom: Int { DeflateDecoder.fastRoom }

    init(windowBits: Int) {
        self.windowBits = windowBits
        fixedTables = windowBits == 15
            ? MessageTables.fixed : MessageTables.makeFixed(MessageTables.prototypes, distanceCodes: 2 &* windowBits)
    }

    var allocatedByteCount: Int { tables.count &* 4 &+ history.count }

    /// Whether a block's header is next.
    var awaitsHeader: Bool { stage == .blockHeader }

    mutating func endMessage() {
        stage = .blockHeader
        isFinalBlock = false
        storedRemaining = 0
        matchRemaining = 0
        lastBlockByteCount = .max
    }

    mutating func forgetHistory() {
        historyEnd = 0
        historyCount = 0
    }

    mutating func releaseMemory() {
        tables = UninitializedBuffer(count: 1)
        if historyCount == 0 { history = StagingBuffer(count: 1) }
    }

    /// Adds a call's output to the history.
    mutating func remember(_ bytes: RawSpan) {
        let windowSize = 1 &<< windowBits
        guard bytes.byteCount > 0 else { return }
        if history.count == 1 { history = StagingBuffer(count: windowSize) }
        let kept = min(bytes.byteCount, windowSize)
        let bytes = bytes.extracting((bytes.byteCount &- kept)...)
        let first = min(kept, windowSize &- historyEnd)
        var span = history.mutableSpan
        span.copyBytes(from: bytes.extracting(0..<first), toByteOffset: historyEnd)
        if first < kept { span.copyBytes(from: bytes.extracting(first...), toByteOffset: 0) }
        historyEnd = (historyEnd &+ kept) & (windowSize &- 1)
        historyCount = min(historyCount &+ kept, windowSize)
    }

    // MARK: - Blocks

    enum Stop {
        case needsInput, outputFull, finished
    }

    /// Decodes from bit `position` of `input` until bit `limit`, the room's end, or, with `isEnd`, the message's end, which
    /// `limit` then is.
    ///
    /// - Parameters:
    ///   - input: The compressed bytes. With `isEnd`, ``padding`` zeros follow the byte `limit` ends.
    ///   - position: Advanced past what was decoded: to the start of the code or header that isn't all there.
    ///   - produced: The bytes of `room` written so far, the message's output just before it is in the history; advanced.
    /// - Throws: ``BytesError/invalidValue``; ``BytesError/insufficientData`` with `isEnd` and no end where it should be.
    mutating func run(
        _ input: RawSpan, from position: inout Int, to limit: Int, isEnd: Bool, into room: inout MutableRawSpan, at produced: inout Int
    ) throws(BytesError) -> Stop {
        while true {
            switch stage {
            case .blockHeader:
                // The four bytes that weren't sent, where a block's header should be: a message without its last empty block.
                if isEnd && position == limit || isEnd && position == limit &- 32 { return .finished }
                guard try readBlockHeader(input, at: &position, limit: limit, room: room.byteCount &- produced) else {
                    if isEnd { throw .insufficientData }
                    return .needsInput
                }
            case .stored:
                let offset = position &>> 3
                let count = min(min(storedRemaining, limit &>> 3 &- offset), room.byteCount &- produced)
                room.copyBytes(from: input.extracting(offset..<(offset &+ count)), toByteOffset: produced)
                position &+= count &<< 3
                produced &+= count
                storedRemaining &-= count
                guard storedRemaining == 0 else {
                    if produced == room.byteCount { return .outputFull }
                    if isEnd { throw .insufficientData }
                    return .needsInput
                }
                stage = .blockHeader
            case .fixed, .dynamic:
                let start = produced
                if matchRemaining > 0 {
                    let count = min(matchRemaining, room.byteCount &- produced)
                    // The distance was checked when the match began.
                    copyMatch(&room, at: produced, distance: matchDistance, length: count)
                    produced &+= count
                    matchRemaining &-= count
                    guard matchRemaining == 0 else {
                        blockByteCount &+= count
                        return .outputFull
                    }
                }
                let history = MessageHistory(ring: history.span.bytes, end: historyEnd, count: historyCount)
                let result: (position: Int, end: Int, stop: SymbolStop)
                if stage == .fixed {
                    result = Self.decodeSymbols(
                        input, from: position, to: limit, isEnd: isEnd, literals: fixedTables.span.extracting(MessageTables.fixedLiterals),
                        rootBits: MessageTables.fixedLiteralRootBits, distances: fixedTables.span.extracting(MessageTables.fixedDistances),
                        into: &room, at: produced, history
                    )
                } else {
                    let layout = layout
                    result = Self.decodeSymbols(
                        input, from: position, to: limit, isEnd: isEnd, literals: tables.span.extracting(layout.literalRange),
                        rootBits: literalRootBits, distances: tables.span.extracting(layout.distanceRange), into: &room, at: produced, history
                    )
                }
                position = result.position
                produced = result.end
                blockByteCount &+= produced &- start
                switch result.stop {
                case .endOfBlock:
                    guard position <= limit else { throw .insufficientData }
                    if isFinalBlock { position = (position &+ 7) & ~7 }
                    stage = .blockHeader
                    lastBlockByteCount = blockByteCount
                case .outputFull:
                    return .outputFull
                case let .partOfMatch(distance, remaining):
                    matchDistance = distance
                    matchRemaining = remaining
                    return .outputFull
                case .needsInput, .nearEnd:
                    if isEnd { throw .insufficientData }
                    return .needsInput
                case .invalid:
                    throw position > limit ? .insufficientData : .invalidValue
                }
            }
        }
    }

    /// Reads a block's header and prepares for its data.
    ///
    /// - Returns: `false` if it isn't all there: nothing has changed then but the dynamic tables.
    private mutating func readBlockHeader(_ input: RawSpan, at position: inout Int, limit: Int, room: Int) throws(BytesError) -> Bool {
        guard limit &- position >= 3 else { return false }
        let header = UInt32(WordReads.byte(input, position &>> 3)) | (position & 7 > 5 ? UInt32(WordReads.byte(input, position &>> 3 &+ 1)) &<< 8 : 0)
        let bits = header &>> UInt32(position & 7) & 7
        switch bits &>> 1 {
        case 0:
            let start = (position &+ 3 &+ 7) &>> 3
            guard start &+ 4 <= limit &>> 3 else { return false }
            let lengths = WordReads.load32(input, start)
            guard lengths & 0xFFFF == ~lengths &>> 16 else { throw .invalidValue }
            storedRemaining = Int(lengths & 0xFFFF)
            position = (start &+ 4) &<< 3
            stage = .stored
        case 1:
            position &+= 3
            stage = .fixed
        case 2:
            let makesPairs = MessageTables.isWorthPairs(input: (limit &- position) &>> 3, room: room, last: lastBlockByteCount)
            if makesPairs {
                if tables.count != Self.largeLayout.count { tables = UninitializedBuffer(count: Self.largeLayout.count) }
            } else if tables.count == 1 {
                tables = UninitializedBuffer(count: Self.smallLayout.count)
            }
            let layout = layout
            var reader = try BitBuffer(input.extracting(0..<(limit &>> 3)), atBitPosition: position &+ 3, bitOrder: .leastSignificantFirst)
            var span = tables.mutableSpan
            do throws(BytesError) {
                guard let rootBits = try MessageTables.read(
                    &reader, into: &span, layout, prototypes.span, variant: .deflate, distanceCodes: 2 &* windowBits, makesPairs: makesPairs
                ) else { return false }
                literalRootBits = rootBits
            } catch .insufficientData {
                return false
            }
            position = reader.bitPosition
            stage = .dynamic
        default:
            throw .invalidValue
        }
        isFinalBlock = bits & 1 != 0
        blockByteCount = 0
        return true
    }

    // MARK: - Symbols

    enum SymbolStop {
        case endOfBlock, outputFull, needsInput, nearEnd, invalid
        /// The room ended within a match, `remaining` bytes before its end.
        case partOfMatch(distance: Int, remaining: Int)
    }

    /// The fast loop, then the careful one.
    @inline(__always)
    private static func decodeSymbols(
        _ input: RawSpan, from position: Int, to limit: Int, isEnd: Bool, literals: Span<UInt32>, rootBits: Int, distances: Span<UInt32>,
        into room: inout MutableRawSpan, at end: Int, _ history: MessageHistory
    ) -> (position: Int, end: Int, stop: SymbolStop) {
        // At a message's end, the zeros after it let the loop run to its last symbol, which the bit buffer is 8 bytes ahead of.
        let lastByte = isEnd ? limit &>> 3 &+ 8 : limit &>> 3 &- fastInput
        var result = (position: position, end: end, stop: SymbolStop.nearEnd)
        if position &>> 3 <= lastByte && end <= room.byteCount &- fastRoom {
            result = decodeFast(
                input, from: position, lastByte: lastByte, literals: literals, rootBits: rootBits, distances: distances, into: &room, at: end, history
            )
        }
        if case .nearEnd = result.stop {
            result = decodeCarefully(
                input, from: result.position, to: limit, literals: literals, rootBits: rootBits, distances: distances, into: &room, at: result.end,
                history
            )
        }
        return result
    }

    /// Decodes symbols while the bit buffer's next byte is at most `lastByte` and the room has ``fastRoom`` left.
    ///
    /// `InflateStream.decodeSymbols`'s loop: see there for its order of work. An iteration consumes at most 72 bits and loads
    /// 8 bytes from at most 17 bytes past the one it started at.
    ///
    /// - Precondition: 32 bytes of `input` from `lastByte` on, and the literal table's root.
    /// - Returns: `nearEnd`, `endOfBlock`, or `invalid`, and where.
    @inline(never)
    private static func decodeFast(
        _ input: RawSpan, from bitPosition: Int, lastByte: Int, literals: Span<UInt32>, rootBits: Int, distances: Span<UInt32>,
        into room: inout MutableRawSpan, at end: Int, _ history: MessageHistory
    ) -> (position: Int, end: Int, stop: SymbolStop) {
        precondition(rootBits > 0 && rootBits <= MessageTables.pairRootBits && literals.count >= 1 &<< rootBits)
        precondition(distances.count == InflateStream.distanceTableSize)
        precondition(bitPosition >= 0 && lastByte &+ fastInput <= input.byteCount && bitPosition &>> 3 <= lastByte)
        let roomLimit = room.byteCount &- fastRoom
        precondition(end >= 0 && end <= roomLimit)
        var bits = InflateStream.FastBits(input, at: bitPosition)
        var out = end
        var buffer = room._mutatingExtracting(0..<room.byteCount)
        let rootMask = 1 &<< UInt64(truncatingIfNeeded: rootBits) &- 1
        var entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
        while bits.next <= lastByte && out <= roomLimit {
            var saved = bits.buffer
            bits.consume(entry)
            if entry.isLiteral {
                let first = entry
                entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
                saved = bits.buffer
                bits.consume(entry)
                InflateStream.store(first, &buffer, at: out)
                out &+= first.literalCount
                if entry.isLiteral {
                    let second = entry
                    entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
                    saved = bits.buffer
                    bits.consume(entry)
                    InflateStream.store(second, &buffer, at: out)
                    out &+= second.literalCount
                    if entry.isLiteral {
                        let third = entry
                        entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
                        bits.refill(input)
                        InflateStream.store(third, &buffer, at: out)
                        out &+= third.literalCount
                        continue
                    }
                }
            }
            if entry.isExceptional {
                if entry.isSubtable {
                    entry = InflateStream.subtableEntry(entry, literals, bits.buffer, rootBits: rootBits)
                    saved = bits.buffer
                    bits.consume(entry)
                    if entry.isLiteral {
                        let literal = entry
                        entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
                        bits.refill(input)
                        InflateStream.store(literal, &buffer, at: out)
                        out &+= 1
                        continue
                    }
                }
                if entry.isExceptional {
                    return (bits.position, out, entry.isEndOfBlock ? .endOfBlock : .invalid)
                }
            }
            // The literal before the length, or a zero where the match goes.
            InflateStream.storeLiteral(before: entry, &buffer, at: out)
            out &+= entry.literalCount
            let length = entry.lengthBase &+ entry.extra(saved: saved)
            entry = InflateStream.rootEntry(distances, bits.buffer, rootBits: distanceRootBits)
            if entry.isExceptional {
                bits.refill(input)
                guard entry.isSubtable else { return (bits.position, out, .invalid) }
                entry = InflateStream.subtableEntry(entry, distances, bits.buffer, rootBits: distanceRootBits)
                guard !entry.isExceptional else { return (bits.position, out, .invalid) }
            } else if bits.count < distanceRootBits &+ 13 &+ MessageTables.pairRootBits {
                bits.refill(input)
            }
            saved = bits.buffer
            bits.consume(entry)
            let distance = entry.value &+ entry.extra(saved: saved)
            entry = InflateStream.literalEntry(literals, bits.buffer, mask: rootMask)
            bits.refill(input)
            if distance <= out {
                if out >= 16 {
                    InflateStream.copyMatchFast(&buffer, at: out, distance: distance, length: length)
                } else {
                    copyBytewise(&buffer, at: out, distance: distance, length: length)
                }
            } else {
                // From the history. Most such matches are short, whole within it, and away from the ring's end.
                let back = distance &- out
                guard back <= history.count else { return (bits.position, out, .invalid) }
                let source = history.end &- back
                if length <= 32 && back >= length && source >= 0 && source &+ 32 <= history.ring.byteCount {
                    // Unsafe: unchecked moves. Safe: the source was just checked, and the room has `length + 32` bytes.
                    let bytes = unsafe history.ring.unsafeLoadUnaligned(fromUncheckedByteOffset: source, as: SIMD32<UInt8>.self)
                    unsafe buffer.storeBytes(of: bytes, toUncheckedByteOffset: out, as: SIMD32<UInt8>.self)
                } else {
                    copyFromHistory(&buffer, at: out, distance: distance, length: length, history)
                }
            }
            out &+= length
        }
        return (bits.position, out, .nearEnd)
    }

    /// Decodes symbols one at a time, each only if its bits are all there, into whatever room there is: near the room's end,
    /// and near the end of input that isn't the message's last.
    ///
    /// - Returns: The start of the symbol it couldn't finish, unless it's a match that the room ended within.
    @inline(never)
    private static func decodeCarefully(
        _ input: RawSpan, from bitPosition: Int, to limit: Int, literals: Span<UInt32>, rootBits: Int, distances: Span<UInt32>,
        into room: inout MutableRawSpan, at end: Int, _ history: MessageHistory
    ) -> (position: Int, end: Int, stop: SymbolStop) {
        precondition(distances.count == InflateStream.distanceTableSize)
        precondition(bitPosition >= 0 && end >= 0 && end <= room.byteCount && limit <= input.byteCount &<< 3)
        var position = bitPosition
        var out = end
        var buffer = room._mutatingExtracting(0..<room.byteCount)
        // The last byte a load can start at. (Input without zeros after it leaves its last symbols to the carry.)
        let lastLoad = input.byteCount &- 8
        while true {
            guard position &>> 3 <= lastLoad else { return (position, out, .needsInput) }
            // 57 bits or more: a length's 20 and a distance's 28.
            let word = WordReads.load64(input, position &>> 3) &>> UInt64(truncatingIfNeeded: position & 7)
            let entry = InflateStream.lookup(literals, word, rootBits: rootBits)
            if entry.literalCount != 0 {
                // Of an entry for two symbols the literal alone.
                let literal = entry.isLiteral ? entry.literal : entry.literalBeforeLength
                let after = position &+ (entry.isLiteral ? entry.codeLength : MessageTables.literalLength(literal, literals))
                guard after <= limit else { return (position, out, .needsInput) }
                guard out < buffer.byteCount else { return (position, out, .outputFull) }
                buffer.storeBytes(of: literal, toByteOffset: out, as: UInt8.self)
                out &+= 1
                position = after
                continue
            }
            let afterCode = position &+ entry.totalBits
            if entry.isExceptional {
                // Bits past the limit can look like a code that isn't one.
                guard entry.isEndOfBlock ? afterCode <= limit : position &+ 15 <= limit else { return (position, out, .needsInput) }
                return (afterCode, out, entry.isEndOfBlock ? .endOfBlock : .invalid)
            }
            let length = entry.lengthBase &+ entry.extra(word)
            let rest = word &>> UInt64(truncatingIfNeeded: entry.totalBits)
            let distanceEntry = InflateStream.lookup(distances, rest, rootBits: distanceRootBits)
            guard !distanceEntry.isExceptional else {
                return (position, out, afterCode &+ 15 <= limit ? .invalid : .needsInput)
            }
            let after = afterCode &+ distanceEntry.totalBits
            guard after <= limit else { return (position, out, .needsInput) }
            let distance = distanceEntry.value &+ distanceEntry.extra(rest)
            guard distance <= out &+ history.count else { return (position, out, .invalid) }
            guard out < buffer.byteCount else { return (position, out, .outputFull) }
            let count = min(length, buffer.byteCount &- out)
            copyMatch(&buffer, at: out, distance: distance, length: count, history)
            out &+= count
            position = after
            guard count == length else { return (position, out, .partOfMatch(distance: distance, remaining: length &- count)) }
        }
    }

    // MARK: - Matches

    /// A match of exactly `length` bytes that fit, from the room or the history.
    private func copyMatch(_ room: inout MutableRawSpan, at offset: Int, distance: Int, length: Int) {
        Self.copyMatch(
            &room, at: offset, distance: distance, length: length,
            MessageHistory(ring: history.span.bytes, end: historyEnd, count: historyCount)
        )
    }

    @inline(__always)
    private static func copyMatch(_ room: inout MutableRawSpan, at offset: Int, distance: Int, length: Int, _ history: MessageHistory) {
        if distance > offset {
            copyFromHistory(&room, at: offset, distance: distance, length: length, history)
        } else if offset >= 16 && room.byteCount &- offset >= length &+ 32 {
            InflateStream.copyMatchFast(&room, at: offset, distance: distance, length: length)
        } else {
            copyBytewise(&room, at: offset, distance: distance, length: length)
        }
    }

    /// A match within the room: in one move if it doesn't overlap itself, else a byte at a time.
    @inline(never)
    private static func copyBytewise(_ room: inout MutableRawSpan, at offset: Int, distance: Int, length: Int) {
        if distance >= length {
            room.copyBytes(within: (offset &- distance)..<(offset &- distance &+ length), toByteOffset: offset)
            return
        }
        var index = offset
        while index < offset &+ length {
            room.storeBytes(of: room.bytes.load(fromByteOffset: index &- distance, as: UInt8.self), toByteOffset: index, as: UInt8.self)
            index &+= 1
        }
    }

    /// A match that begins `distance - offset` bytes before the room's start: up to two pieces of the ring, then from the
    /// room's own start on, if it's longer.
    ///
    /// - Precondition: The history has those bytes, and the room `length` from `offset` on.
    @inline(never)
    private static func copyFromHistory(_ room: inout MutableRawSpan, at offset: Int, distance: Int, length: Int, _ history: MessageHistory) {
        let back = distance &- offset
        let count = min(back, length)
        var source = history.end &- back
        if source < 0 { source &+= history.ring.byteCount }
        let first = min(count, history.ring.byteCount &- source)
        room.copyBytes(from: history.ring.extracting(source..<(source &+ first)), toByteOffset: offset)
        if first < count {
            room.copyBytes(from: history.ring.extracting(0..<(count &- first)), toByteOffset: offset &+ first)
        }
        if count < length { copyBytewise(&room, at: offset &+ count, distance: distance, length: length &- count) }
    }
}

/// The history as the loops read it: the ring, where its next byte goes, and how many it holds.
struct MessageHistory: ~Escapable {
    let ring: RawSpan
    let end: Int
    let count: Int

    @_lifetime(copy ring)
    init(ring: RawSpan, end: Int, count: Int) {
        self.ring = ring
        self.end = end
        self.count = count
    }
}
