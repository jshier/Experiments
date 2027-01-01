private import Builtin
internal import Bytes

// The DEFLATE encoder's match finder and parsers, after libdeflate's `hc_matchfinder`, `ht_matchfinder`, and
// `deflate_compress_*` (Eric Biggers): what `DeflateCompressor` runs for a block at levels 1 through 9.
//
// Three things keep these loops as short as libdeflate's:
//
// - All tables are at fixed places from one address (`MatchTables`), and an index is masked by a constant that the
//   compiler knows, so most masks fold away.
// - Where a parser is (`ParsePlace`) is a local of its own, never lent to a function that isn't inlined, so all of it
//   can be in registers. Positions are relative to the window, as in the tables: an entry of a table is an offset from
//   the same address as the position itself.
// - Each parser is compiled twice: for positions far from the data's end (`isFar`), where every match can be 258
//   bytes long and no length has to be checked, and for the rest.
//
// Unsafe: loads from the input and the tables through addresses. Safe: a table's index is masked to its size; what an
// entry says is loaded only if it's above `cutoff`, so a position this stream has seen, or (`parseFastestDeep`) where
// even the lowest an entry can be, 32 KB before the window's start, is in the input; and no load goes past the data's
// end: far from it (`farMargin`) none can, and near it lengths end at `maxLength`, the bytes that are left. Positions
// stay under 64 KB, since a block begins within the window (`DeflateCompressor.parse`) and every search moves it.

/// The match finder's tables, one allocation at a 64-byte boundary, as much of it as the level needs.
///
/// Positions are 16-bit, relative to a base that advances 32 KB at a time (libdeflate's `mf_pos_t`): half the memory of
/// 32-bit ones.
@safe
struct MatchTables: ~Copyable {
    // Where each table begins, in bytes. (Each level's tables are a prefix.)
    //
    // At 0 level 1 has 32,768 buckets of the two newest positions with the same hash of 4 bytes, the newest first, and levels 2 through 9 have 65,536 chains' heads,
    // by a 16-bit hash of 4 bytes.

    /// The newest position with the same hash of 3 bytes: 32,768 of them.
    static var head3Offset: Int { 128 << 10 }
    /// For each position in the window the one before it with the same hash of 4 bytes.
    static var chainOffset: Int { 192 << 10 }
    /// For each position the next four of its chain (``DeflateCompressor/Hops``), for streams whose searches are long.
    static var linkOffset: Int { 256 << 10 }
    static var end: Int { 512 << 10 }

    /// An empty entry: always out of the window.
    static var emptyEntry: Int16 { Int16.min }

    private var memory = GrowableWorkspace()

    init() {}

    /// The tables' size in bytes, which says what they're for.
    var byteCount: Int { memory.byteCount }

    /// Makes the tables `byteCount` bytes long if they're shorter: one of the offsets above. What was there stays; what's new is empty.
    mutating func grow(to byteCount: Int) {
        let old = self.byteCount
        guard byteCount > old else { return }
        memory.grow(to: byteCount, preserving: old, zeroed: false)
        empty(old..<byteCount)
    }

    /// Empties the entries in a range of bytes.
    ///
    /// A cache line at a time (two `stp`), by a pointer that steps, so that the stores post-index.
    mutating func empty(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= byteCount && (range.lowerBound | range.upperBound) & 63 == 0)
        guard !range.isEmpty else { return }
        let line = SIMD32<Int16>(repeating: Self.emptyEntry)
        // Unsafe: raw stores. Safe: whole lines within the range, which the memory holds.
        var address = unsafe memory.base! + range.lowerBound
        let last = unsafe memory.base! + range.upperBound
        while unsafe address < last {
            unsafe address.storeBytes(of: line, as: SIMD32<Int16>.self)
            unsafe address += 64
        }
    }

    /// The tables as the parsers use them, valid while `self` isn't grown or destroyed.
    ///
    /// - Precondition: They're long enough for the level.
    var view: View {
        // Unsafe: an address kept beyond this access. Safe: see above; the parsers keep it for a block.
        unsafe View(base: memory.base!)
    }

    /// The address of the tables, and their entries. Every index is masked to its table.
    @safe
    struct View {
        let base: UnsafeMutableRawPointer

        // Unsafe, all of these: loads and stores within the allocation. Safe: the index is masked to the table's size, and a level uses only the tables it has.

        @inline(__always)
        func bucket(_ hash: Int) -> UnsafeMutablePointer<Int16> { unsafe base.assumingMemoryBound(to: Int16.self) + ((hash & 0x7FFF) &<< 1) }
        @inline(__always)
        func head4(_ hash: Int) -> UnsafeMutablePointer<Int16> { unsafe base.assumingMemoryBound(to: Int16.self) + (hash & 0xFFFF) }
        @inline(__always)
        func head3(_ hash: Int) -> UnsafeMutablePointer<Int16> { unsafe (base + MatchTables.head3Offset).assumingMemoryBound(to: Int16.self) + (hash & 0x7FFF) }
        @inline(__always)
        func chain(_ position: Int) -> UnsafeMutablePointer<Int16> { unsafe (base + MatchTables.chainOffset).assumingMemoryBound(to: Int16.self) + (position & 0x7FFF) }
        @inline(__always)
        func link(_ position: Int) -> UnsafeMutablePointer<UInt64> { unsafe (base + MatchTables.linkOffset).assumingMemoryBound(to: UInt64.self) + (position & 0x7FFF) }

        /// Moves the window's base 32 KB forward in the first `byteCount` bytes of tables: every entry drops by 32,768, and those that fall out of the window
        /// become empty. A loop the vectorizer turns into `smax` and `orr` on 32 entries at a time.
        ///
        /// A `while` over an index, not `for … in indices` or `max`: unoptimized, those are the standard library's unspecialized generics, one tuple-metadata
        /// lookup per entry (~90 ns against ~14), and rebasing was a third of the debug test suite's CPU.
        @inline(never)
        func rebase(_ byteCount: Int) {
            let entries = unsafe base.assumingMemoryBound(to: Int16.self)
            let count = byteCount &>> 1
            var index = 0
            while index < count {
                let entry = unsafe entries[index]
                unsafe entries[index] = (entry < 0 ? 0 : entry) &+ Int16.min
                index &+= 1
            }
        }
    }
}

/// Where a parser is. (In a local of the parser's: see the file's comment.)
@safe
struct ParsePlace {
    /// The input at relative position 0: possibly before its start, but every load is at a position within.
    var window: UnsafeRawPointer
    /// The next position to parse.
    var position: Int
    /// Where the literals since the last match began.
    var literalStart: Int
    /// Where the parser returns, and where the data ends.
    var end: Int
    var dataEnd: Int
    /// Entries at or below this are another stream's, or none.
    var floor: Int
    /// The hashes of the next position, computed when the one before is searched.
    var nextHash3: Int
    var nextHash4: Int
    /// Where the next sequence goes.
    var sequence: UnsafeMutablePointer<UInt64>
    /// How many more symbols the block takes until it has to be looked at (``BlockSplitter``).
    var symbolsLeft: Int
    /// The longest match, and one long enough to stop searching, in the data that's left. (Near the end only.)
    var maxLength = Deflate.maximumMatch
    var niceLength: Int
    /// How many positions the lazy parser's searches have gone on to.
    var walked = 0
    /// Level 1: the most positions after a match that are inserted in three steps and not in seven: 3 where most matches are the shortest, else 0.
    var shortRun = 0

    // Unsafe, all three: loads from the input. Safe: see the file's comment.
    @inline(__always)
    func load32(_ position: Int) -> UInt32 { unsafe WordReads.load32(window, position) }
    @inline(__always)
    func load64(_ position: Int) -> UInt64 { unsafe WordReads.load64(window, position) }
    @inline(__always)
    func byte(_ position: Int) -> Int { Int(unsafe window.load(fromByteOffset: position, as: UInt8.self)) }

    /// A copy for a parser's loop, and back from it when it ends, a property at a time: of a plain copy from and to the `inout` argument the optimizer makes
    /// the argument itself, in memory, and every position's hash and place was stored.
    @inline(__always)
    func inRegisters() -> ParsePlace {
        unsafe ParsePlace(
            window: window, position: position, literalStart: literalStart, end: end, dataEnd: dataEnd, floor: floor, nextHash3: nextHash3, nextHash4: nextHash4,
            sequence: sequence, symbolsLeft: symbolsLeft, maxLength: maxLength, niceLength: niceLength, walked: walked, shortRun: shortRun
        )
    }

    @inline(__always)
    mutating func set(_ other: ParsePlace) {
        unsafe window = other.window
        position = other.position
        literalStart = other.literalStart
        end = other.end
        dataEnd = other.dataEnd
        floor = other.floor
        nextHash3 = other.nextHash3
        nextHash4 = other.nextHash4
        unsafe sequence = other.sequence
        symbolsLeft = other.symbolsLeft
        maxLength = other.maxLength
        niceLength = other.niceLength
        walked = other.walked
        shortRun = other.shortRun
    }

    /// Moves everything relative to the window 32 KB forward.
    @inline(__always)
    mutating func slide() {
        // Unsafe: an address, within the input or before it.
        unsafe window += DeflateCompressor.windowSize
        position &-= DeflateCompressor.windowSize
        literalStart &-= DeflateCompressor.windowSize
        end &-= DeflateCompressor.windowSize
        dataEnd &-= DeflateCompressor.windowSize
        floor = Int(MatchTables.emptyEntry)
    }

    /// Takes the literal at `position`.
    @inline(__always)
    mutating func addLiteral(_ position: Int, _ frequencies: UnsafeMutablePointer<UInt32>, countsDown: Bool = true) {
        // Unsafe: a count in `DeflateCompressor.frequencies`. Safe: a byte is below 288.
        unsafe frequencies[byte(position)] &+= 1
        if countsDown { symbolsLeft &-= 1 }
    }

    /// Takes the match at `start`, and the literals before it.
    @inline(__always)
    mutating func addMatch(
        at start: Int, length: Int, distance: Int, _ lengthSlots: UnsafePointer<UInt8>, _ frequencies: UnsafeMutablePointer<UInt32>, countsDown: Bool = true
    ) {
        // Unsafe: a length's slot, two counts, and a sequence. Safe: lengths are at most 258 and their slots at most 28, distances' slots at most 29, and a
        // block ends before its sequences are more than there's room for.
        let lengthSymbol = Int(unsafe lengthSlots[length])
        unsafe frequencies[257 &+ lengthSymbol] &+= 1
        let distanceSymbol = DeflateCompressor.distanceSlot(distance)
        unsafe frequencies[288 &+ distanceSymbol] &+= 1
        unsafe sequence.pointee = SequenceItem(run: start &- literalStart, length: length, lengthSymbol: lengthSymbol, distanceSymbol: distanceSymbol, distance: distance).bits
        unsafe sequence += 1
        literalStart = start &+ length
        if countsDown { symbolsLeft &-= 1 }
    }
}

/// libdeflate's block-splitting heuristic: literals and matches are sorted into 10 kinds of observation, and every 512 observations the distribution of the
/// newest ones is compared with the block's so far. A large enough difference ends the block. No codes are built to decide.
///
/// The kinds aren't counted one by one: they're sums of the symbols' frequencies, which the parser counts anyway, made when they're needed (a hundred cycles
/// for 512 symbols, where counting took six instructions for each). The parser only counts down to the next time it has to ask.
struct BlockSplitter {
    static var observationsPerCheck: Int { 512 }
    static var minimumBlockLength: Int { 5000 }

    /// The block's observations up to the last comparison, and how many.
    private var observations = InlineArray<10, UInt32>(repeating: 0)
    private var count: UInt32 = 0
    /// The symbols since then, without those the parser hasn't told yet.
    private var newCount = 0
    /// What `symbolsLeft` was set to.
    private var given = 0

    /// How many symbols a new block takes until `endsBlock` has to be asked.
    mutating func start(remaining: Int) -> Int {
        setNext(length: 0, remaining: remaining, sequenceCount: 0)
        return given
    }

    private mutating func setNext(length: Int, remaining: Int, sequenceCount: Int) {
        var symbols = Self.observationsPerCheck &- newCount
        // Not before the block has its shortest length, 258 bytes a symbol at most; and never, if what's left then is too short for another one.
        symbols = max(symbols, (Self.minimumBlockLength &- length &+ Deflate.maximumMatch &- 1) / Deflate.maximumMatch, 1)
        if remaining &- max(Self.minimumBlockLength &- length, 0) < Self.minimumBlockLength { symbols = Int.max }
        given = min(symbols, DeflateCompressor.maximumSequences &- sequenceCount)
    }

    /// Whether to end the block here: because the data changed, or because there's no room for more sequences.
    ///
    /// - Parameters:
    ///   - length: The block's length so far.
    ///   - remaining: The data after it.
    ///   - sequenceCount: Its matches.
    ///   - symbolsLeft: What's left of the symbols it was given; if the block goes on, how many it has until this is asked again.
    ///   - frequencies: The block's symbols, as `DeflateCompressor.frequencies`.
    @inline(never)
    mutating func endsBlock(length: Int, remaining: Int, sequenceCount: Int, symbolsLeft: Int, _ frequencies: UnsafeMutablePointer<UInt32>) -> Bool {
        newCount &+= given &- symbolsLeft
        if sequenceCount >= DeflateCompressor.maximumSequences { return true }
        if newCount >= Self.observationsPerCheck && length >= Self.minimumBlockLength && remaining >= Self.minimumBlockLength {
            if isDifferent(blockLength: length, unsafe Self.totals(frequencies)) { return true }
            newCount = 0
        }
        setNext(length: length, remaining: remaining, sequenceCount: sequenceCount)
        return false
    }

    /// How many symbols until it's asked again.
    var symbols: Int { given }

    /// The symbols by kind: a literal's top two bits and lowest bit make 8, and matches are short (under 9) or long.
    private static func totals(_ frequencies: UnsafeMutablePointer<UInt32>) -> InlineArray<10, UInt32> {
        var totals = InlineArray<10, UInt32>(repeating: 0)
        // Unsafe: loads of counts. Safe: 286 of the 320 there are.
        for quarter in 0..<4 {
            var sum = SIMD4<UInt32>.zero
            var index = quarter &* 64
            let end = index &+ 64
            while index < end {
                sum &+= unsafe UnsafeRawPointer(frequencies + index).loadUnaligned(as: SIMD4<UInt32>.self)
                index &+= 4
            }
            totals[2 &* quarter] = sum[0] &+ sum[2]
            totals[2 &* quarter &+ 1] = sum[1] &+ sum[3]
        }
        for slot in 0..<29 {
            // (Lengths 3 through 8 have a slot each.)
            totals[slot < 6 ? 8 : 9] &+= unsafe frequencies[257 &+ slot]
        }
        return totals
    }

    /// The sum of absolute differences between the old and new distributions, scaled by both counts to stay in integers, against a cutoff of 200/512 (raised
    /// for short blocks, whose Huffman tables cost more). If it's too small for a new block, the new observations join the old.
    private mutating func isDifferent(blockLength: Int, _ totals: InlineArray<10, UInt32>) -> Bool {
        let newCount = UInt32(truncatingIfNeeded: newCount)
        if count > 0 {
            var totalDelta: UInt32 = 0
            for kind in 0..<10 {
                let expected = observations[kind] &* newCount
                let actual = (totals[kind] &- observations[kind]) &* count
                totalDelta &+= actual > expected ? actual &- expected : expected &- actual
            }
            let items = count &+ newCount
            var cutoff = UInt64(newCount &* 200 / 512) &* UInt64(count)
            if blockLength < 10000 && items < 8192 {
                cutoff &+= cutoff &* UInt64(8192 &- items) / 8192
            }
            if UInt64(totalDelta) &+ UInt64(blockLength / 4096) &* UInt64(count) >= cutoff {
                return true
            }
        }
        observations = totals
        count &+= newCount
        return false
    }
}

extension DeflateCompressor {
    /// How far before the data's end the parsers that don't look for it stop: a lazy parser goes on for at most 345 positions before it takes a match (each time
    /// the match is better, by 3 points of 1,032 at least), which is 258 bytes long at most, and its last search compares 258 bytes, in words of 8.
    static var farMargin: Int { 1024 }

    /// The distance's symbol: 0–3 for distances 1–4, then two symbols per power of two.
    @inline(__always)
    static func distanceSlot(_ distance: Int) -> Int {
        let value = UInt32(truncatingIfNeeded: distance &- 1)
        let log = 31 &- value.leadingZeroBitCount
        return value < 4 ? Int(value) : 2 &* log &+ Int(value &>> UInt32(log &- 1) & 1)
    }

    /// The index of the highest set bit.
    @inline(__always)
    static func log2(_ value: Int) -> Int {
        63 &- value.leadingZeroBitCount
    }

    @inline(__always) static func hash(_ value: UInt32, bits: Int) -> Int { LZHash.hash(value, bits: bits) }

    /// How long the strings at the place's position and at `candidate` are the same, from 4 on.
    @inline(__always)
    private static func matchLength(_ place: ParsePlace, _ candidate: Int, from start: Int = 4, isFar: Bool) -> Int {
        let position = place.position
        var length = start
        if isFar {
            repeat {
                let difference = place.load64(position &+ length) ^ place.load64(candidate &+ length)
                if difference != 0 { return min(length &+ difference.trailingZeroBitCount &>> 3, Deflate.maximumMatch) }
                length &+= 8
            } while length < Deflate.maximumMatch
            return Deflate.maximumMatch
        }
        let maxLength = place.maxLength
        while length &+ 8 <= maxLength {
            let difference = place.load64(position &+ length) ^ place.load64(candidate &+ length)
            if difference != 0 { return length &+ difference.trailingZeroBitCount &>> 3 }
            length &+= 8
        }
        while length < maxLength && place.byte(position &+ length) == place.byte(candidate &+ length) {
            length &+= 1
        }
        return length
    }

    /// Near the data's end, the longest match allowed and the length to stop at.
    @inline(__always)
    static func limitLengths(_ place: inout ParsePlace) {
        let left = place.dataEnd &- place.position
        if left < Deflate.maximumMatch {
            place.maxLength = left
            place.niceLength = min(place.niceLength, left)
        }
    }

    // MARK: - Level 1: hash table, greedy

    /// Parses up to the place's end with a table of two-entry buckets (libdeflate's `ht_matchfinder`), or until there's no room for more sequences.
    @inline(always)
    private static func parseFastest(
        isFar: Bool, isDeep: Bool = false, _ tables: MatchTables.View, _ lengthSlots: UnsafePointer<UInt8>, _ frequencies: UnsafeMutablePointer<UInt32>,
        niceLength: Int, sequencesEnd: UnsafeMutablePointer<UInt64>, _ result: inout ParsePlace
    ) {
        var place = result.inRegisters()
        repeat {
            if !isFar {
                limitLengths(&place)
                if place.maxLength < 5 {
                    unsafe place.addLiteral(place.position, frequencies, countsDown: false)
                    place.position &+= 1
                    continue
                }
            }
            if _slowPath(place.position >= windowSize) {
                tables.rebase(MatchTables.head3Offset)
                place.slide()
            }
            let position = place.position
            let cutoff = isFar ? position &- windowSize : max(position &- windowSize, place.floor)
            let sequence = place.load32(position)
            // The newer entry moves up, and the position takes its place. (Two loads and two stores: as one of each, every position of a run, whose bucket is
            // the one of the position before, waited for that one's store, and runs took 2.7 times as long.)
            let bucket = unsafe tables.bucket(place.nextHash4)
            let first = Int(unsafe bucket[0])
            let second = Int(unsafe bucket[1])
            unsafe bucket[0] = Int16(truncatingIfNeeded: position)
            unsafe bucket[1] = Int16(truncatingIfNeeded: first)
            place.nextHash4 = hash(place.load32(position &+ 1), bits: 15)
            var length = 0
            var candidate = first
            if isDeep {
                // Both are compared whatever they are, since an entry that's out of the window is in the input still, and then one branch says that there's no
                // match. Whether an entry is in the window, asked first, can't be predicted where there are few matches: it took two thirds of the time there.
                // (As the smaller of two numbers: LLVM makes branches of conditions joined with `&&`.)
                let firstDifference = place.load32(first) ^ sequence
                let secondDifference = place.load32(second) ^ sequence
                if min(firstDifference, secondDifference) == 0 {
                    if firstDifference == 0 && first > cutoff {
                        length = matchLength(place, first, isFar: true)
                        if length < niceLength && secondDifference == 0 && second > cutoff
                            && place.load32(second &+ length &- 3) == place.load32(position &+ length &- 3) {
                            let other = matchLength(place, second, isFar: true)
                            if other > length {
                                length = other
                                candidate = second
                            }
                        }
                    } else if secondDifference == 0 && second > cutoff {
                        length = matchLength(place, second, isFar: true)
                        candidate = second
                    }
                }
            } else if first > cutoff {
                if place.load32(first) == sequence {
                    length = matchLength(place, first, isFar: isFar)
                    if length < (isFar ? niceLength : place.niceLength) && second > cutoff && place.load32(second) == sequence
                        && place.load32(second &+ length &- 3) == place.load32(position &+ length &- 3) {
                        let other = matchLength(place, second, isFar: isFar)
                        if other > length {
                            length = other
                            candidate = second
                        }
                    }
                } else if second > cutoff && place.load32(second) == sequence {
                    length = matchLength(place, second, isFar: isFar)
                    candidate = second
                }
            }
            guard length != 0 else {
                unsafe place.addLiteral(position, frequencies, countsDown: false)
                place.position = position &+ 1
                continue
            }
            unsafe place.addMatch(at: position, length: length, distance: position &- candidate, lengthSlots, frequencies, countsDown: false)
            place.position = position &+ 1
            // The match's other positions, if 5 bytes remain after them for their hashes.
            var left = length &- 1
            if isFar && place.position &+ left &+ 8 <= windowSize {
                // Eight at a time, and then seven, of which those past the match go to a bucket that's nobody's. How long a match is can't be predicted, and a
                // loop that ends with it cost more than the insertions (8% of this level's time on text).
                let unused = unsafe UnsafeMutableRawPointer(mutating: lengthSlots + SymbolTables.unusedOffset).assumingMemoryBound(to: Int16.self)
                var hash4 = place.nextHash4
                var inserted = place.position
                while left > 7 {
                    var index = 0
                    repeat {
                        let bucket = unsafe tables.bucket(hash4)
                        unsafe bucket[1] = bucket[0]
                        unsafe bucket[0] = Int16(truncatingIfNeeded: inserted)
                        inserted &+= 1
                        index &+= 1
                        hash4 = hash(place.load32(inserted), bits: 15)
                    } while index < 8
                    left &-= 8
                }
                place.position = inserted &+ left
                place.nextHash4 = hash(place.load32(inserted &+ left), bits: 15)
                // (Where most matches are the shortest, as in photos, three steps do for them: 10% fewer instructions. In text that's one more question that can't
                // be predicted, and took 7% more time.)
                let steps = left > place.shortRun ? 7 : 3
                var index = 0
                repeat {
                    let own = unsafe tables.bucket(hash4)
                    let bucket = unsafe index < left ? own : unused
                    unsafe bucket[1] = bucket[0]
                    unsafe bucket[0] = Int16(truncatingIfNeeded: inserted &+ index)
                    index &+= 1
                    hash4 = hash(place.load32(inserted &+ index), bits: 15)
                } while index < steps
            } else if isFar || length &+ 5 <= place.dataEnd &- position {
                repeat {
                    if _slowPath(place.position >= windowSize) {
                        tables.rebase(MatchTables.head3Offset)
                        place.slide()
                    }
                    let end = place.position &+ min(left, windowSize &- place.position)
                    left &-= end &- place.position
                    var inserted = place.position
                    var hash4 = place.nextHash4
                    repeat {
                        let bucket = unsafe tables.bucket(hash4)
                        unsafe bucket[1] = bucket[0]
                        unsafe bucket[0] = Int16(truncatingIfNeeded: inserted)
                        inserted &+= 1
                        hash4 = hash(place.load32(inserted), bits: 15)
                    } while inserted < end
                    place.nextHash4 = hash4
                    place.position = end
                } while left != 0
            } else {
                place.position &+= left
            }
            if unsafe place.sequence >= sequencesEnd { break }
        } while place.position < place.end
        result.set(place)
    }

    @inline(never)
    static func parseFastestFar(
        _ tables: MatchTables.View, _ lengthSlots: UnsafePointer<UInt8>, _ frequencies: UnsafeMutablePointer<UInt32>,
        niceLength: Int, sequencesEnd: UnsafeMutablePointer<UInt64>, _ place: inout ParsePlace
    ) {
        unsafe parseFastest(isFar: true, tables, lengthSlots, frequencies, niceLength: niceLength, sequencesEnd: sequencesEnd, &place)
    }

    @inline(never)
    static func parseFastestNear(
        _ tables: MatchTables.View, _ lengthSlots: UnsafePointer<UInt8>, _ frequencies: UnsafeMutablePointer<UInt32>,
        niceLength: Int, sequencesEnd: UnsafeMutablePointer<UInt64>, _ place: inout ParsePlace
    ) {
        unsafe parseFastest(isFar: false, tables, lengthSlots, frequencies, niceLength: niceLength, sequencesEnd: sequencesEnd, &place)
    }

    /// (From 32 KB on: everything a table can hold is in the input.)
    @inline(never)
    static func parseFastestDeep(
        _ tables: MatchTables.View, _ lengthSlots: UnsafePointer<UInt8>, _ frequencies: UnsafeMutablePointer<UInt32>,
        niceLength: Int, sequencesEnd: UnsafeMutablePointer<UInt64>, _ place: inout ParsePlace
    ) {
        unsafe parseFastest(isFar: true, isDeep: true, tables, lengthSlots, frequencies, niceLength: niceLength, sequencesEnd: sequencesEnd, &place)
    }

    // MARK: - Levels 2–9: hash chains

    /// Where a search is in a hash chain: how its next position is found, and how one is put before the others. Either one position an entry, or four.
    ///
    /// Following single positions is a chain of loads, each waiting for the one before, from tables larger than the first cache. With four in an entry only every
    /// fourth step waits, for a load that began four steps before; putting one before the others takes another load, so it's for data with long searches.
    /// (libdeflate 1.27's `multi_hop`.) The positions visited are the same.
    protocol ChainWalk {
        /// Whether searches are long.
        static var isLong: Bool { get }
        /// How much of the tables has to follow the window.
        static var tablesEnd: Int { get }
        /// Links `current` to the chain that starts at `first`, and starts a search there.
        init(prepending current: Int, to first: Int16, in tables: MatchTables.View)
        /// The position after `node`.
        mutating func next(after node: Int, in tables: MatchTables.View) -> Int
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View)
        /// The same, or if not `isWanted` a store to 8 bytes that are nobody's.
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View, if isWanted: Bool, else unused: UnsafeMutableRawPointer)
    }

    struct SingleHop: ChainWalk {
        static var isLong: Bool { false }
        static var tablesEnd: Int { MatchTables.linkOffset }
        // Unsafe, all three: an entry of the tables. Safe: `MatchTables.View` masks its index.
        @inline(__always)
        init(prepending current: Int, to first: Int16, in tables: MatchTables.View) { unsafe tables.chain(current).pointee = first }
        @inline(__always)
        mutating func next(after node: Int, in tables: MatchTables.View) -> Int { Int(unsafe tables.chain(node).pointee) }
        @inline(__always)
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View) { unsafe tables.chain(current).pointee = first }
        @inline(__always)
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View, if isWanted: Bool, else unused: UnsafeMutableRawPointer) {
            let own = unsafe tables.chain(current)
            unsafe (isWanted ? own : unused.assumingMemoryBound(to: Int16.self)).pointee = first
        }
    }

    /// Four positions in a link, the next in its low 16 bits.
    struct Hops: ChainWalk {
        static var isLong: Bool { true }
        static var tablesEnd: Int { MatchTables.end }
        /// The positions left of the current link, and the link after its last, already loading.
        var link: UInt64
        var following: UInt64
        var left = 4

        // Unsafe, all of these: links of the tables. Safe: `MatchTables.View` masks their index.

        /// The link of what's put before `first`: that, and the first three of its own link. (What follows an empty position or one outside the window is
        /// anything, and never looked at.)
        @inline(__always)
        static func link(before first: Int16, _ tables: MatchTables.View) -> UInt64 {
            unsafe tables.link(Int(first)).pointee &<< 16 | UInt64(UInt16(bitPattern: first))
        }

        @inline(__always)
        static func last(of link: UInt64) -> Int { Int(truncatingIfNeeded: link &>> 48) }

        @inline(__always)
        init(prepending current: Int, to first: Int16, in tables: MatchTables.View) {
            link = unsafe tables.link(Int(first)).pointee
            unsafe tables.link(current).pointee = link &<< 16 | UInt64(UInt16(bitPattern: first))
            following = unsafe tables.link(Self.last(of: link)).pointee
        }

        @inline(__always)
        mutating func next(after node: Int, in tables: MatchTables.View) -> Int {
            let next = Int(Int16(truncatingIfNeeded: link))
            left &-= 1
            if left != 0 {
                link &>>= 16
            } else {
                link = following
                left = 4
                following = unsafe tables.link(Self.last(of: link)).pointee
            }
            return next
        }

        @inline(__always)
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View) { unsafe tables.link(current).pointee = link(before: first, tables) }
        @inline(__always)
        static func prepend(_ current: Int, to first: Int16, in tables: MatchTables.View, if isWanted: Bool, else unused: UnsafeMutableRawPointer) {
            let own = unsafe tables.link(current)
            unsafe (isWanted ? own : unused.assumingMemoryBound(to: UInt64.self)).pointee = link(before: first, tables)
        }
    }

    /// The longest match at the place's position (libdeflate's `hc_matchfinder_longest_match`), inserting it into the tables.
    ///
    /// - Parameters:
    ///   - bestLength: Only longer matches count (the minimum match length minus 1, or the current match's).
    ///   - niceLength: Stop searching at a match this long. (Near the end it's the place's.)
    ///   - prefetches: Whether to ask for the next position's heads, which pays where searches wait for memory.
    ///   - counts: Whether to add the positions gone on to to `place.walked`.
    ///   - depth: The most chain entries to visit.
    /// - Returns: The best length (`bestLength` if nothing longer was found) and its distance.
    @inline(always)
    private static func longestMatch<Walk: ChainWalk>(
        _ walking: Walk.Type, isFar: Bool, prefetches: Bool, counts: Bool,
        _ tables: MatchTables.View, _ place: inout ParsePlace, bestLength initialLength: Int, niceLength: Int, depth: Int
    ) -> (length: Int, distance: Int) {
        var bestLength = initialLength
        if !isFar {
            limitLengths(&place)
            guard place.maxLength >= 5 else { return (bestLength, 0) }
        }
        let niceLength = isFar ? niceLength : place.niceLength
        if _slowPath(place.position >= windowSize) {
            tables.rebase(Walk.tablesEnd)
            place.slide()
        }
        let position = place.position
        let cutoff = isFar ? position &- windowSize : max(position &- windowSize, place.floor)
        // Unsafe: two heads. Safe: `MatchTables.View` masks their index.
        let head3 = unsafe tables.head3(place.nextHash3)
        let head4 = unsafe tables.head4(place.nextHash4)
        let node3 = Int(unsafe head3.pointee)
        let first4 = unsafe head4.pointee
        unsafe head3.pointee = Int16(truncatingIfNeeded: position)
        unsafe head4.pointee = Int16(truncatingIfNeeded: position)
        var walk = Walk(prepending: position, to: first4, in: tables)
        var node4 = Int(first4)
        let next = place.load32(position &+ 1)
        place.nextHash3 = hash(next & 0xFF_FFFF, bits: hash3Bits)
        place.nextHash4 = hash(next, bits: hash4Bits)
        if prefetches { prefetchHeads(tables, place) }

        var remaining = depth
        var bestNode = position
        if bestLength < 4 {
            // A length-3 match: only from the 3-byte table's one entry. A 4-byte match would have updated the
            // 3-byte table too, so an empty entry means none of either.
            guard node3 > cutoff else { return (bestLength, 0) }
            let sequence = place.load32(position)
            if bestLength < 3 && place.load32(node3) & 0xFF_FFFF == sequence & 0xFF_FFFF {
                bestLength = 3
                bestNode = node3
            }
            guard node4 > cutoff else { return (bestLength, position &- bestNode) }
            // The first 4-byte match.
            while place.load32(node4) != sequence {
                guard advance(&walk, &node4, &remaining, cutoff, tables) else { return (bestLength, position &- bestNode) }
            }
            bestNode = node4
            bestLength = matchLength(place, node4, isFar: isFar)
            guard bestLength < niceLength, advance(&walk, &node4, &remaining, cutoff, tables) else { return (bestLength, position &- bestNode) }
        } else {
            guard node4 > cutoff && bestLength < niceLength else { return (bestLength, 0) }
        }
        // Longer matches: a candidate is worth extending only if it agrees at the byte that would make it
        // longer (checked with the 4 bytes ending there) and at the start.
        let head = place.load32(position)
        search: while true {
            let tailOffset = bestLength &- 3
            let tail = place.load32(position &+ tailOffset)
            while place.load32(node4 &+ tailOffset) != tail || place.load32(node4) != head {
                // The depth before the next entry is loaded, a branch of its own: tested together (one `ccmp`), the end of a search that the branch predictor
                // missed was only known when every entry of the chain had come from memory (a fifth of the time).
                guard advance(&walk, &node4, &remaining, cutoff, tables) else { break search }
            }
            let length = matchLength(place, node4, isFar: isFar)
            if length > bestLength {
                bestLength = length
                bestNode = node4
                if bestLength >= niceLength { break }
            }
            guard advance(&walk, &node4, &remaining, cutoff, tables) else { break }
        }
        if counts { place.walked &+= depth &- remaining }
        return (bestLength, position &- bestNode)
    }

    /// Asks for the cache lines of the next position's heads.
    @inline(__always)
    private static func prefetchHeads(_ tables: MatchTables.View, _ place: ParsePlace) {
        // Unsafe: addresses within the tables, not accessed.
        unsafe prefetch(tables.head3(place.nextHash3))
        unsafe prefetch(tables.head4(place.nextHash4))
    }

    /// Asks for a cache line that's written soon (`prfm pstl1keep`).
    @inline(__always)
    private static func prefetch<Entry>(_ address: UnsafeMutablePointer<Entry>) {
        Builtin.int_prefetch_RawPointer(address._rawValue, Int32(1)._value, Int32(3)._value, Int32(1)._value)
    }

    /// Goes to the next position of the chain; `false` at its end, or the search's.
    @inline(__always)
    private static func advance<Walk: ChainWalk>(_ walk: inout Walk, _ node: inout Int, _ remaining: inout Int, _ cutoff: Int, _ tables: MatchTables.View) -> Bool {
        if Walk.isLong {
            remaining &-= 1
            guard remaining > 0 else { return false }
            node = walk.next(after: node, in: tables)
            return node > cutoff
        }
        node = walk.next(after: node, in: tables)
        remaining &-= 1
        return node > cutoff && remaining > 0
    }

    /// Goes `count` positions forward, inserting them without searching (libdeflate's `hc_matchfinder_skip_bytes`), if 5 bytes remain after them for their
    /// hashes.
    @inline(always)
    private static func skip<Walk: ChainWalk>(
        _ walking: Walk.Type, isFar: Bool, prefetches: Bool, masksEnd: Bool, _ tables: MatchTables.View, _ place: inout ParsePlace, count: Int, unused: UnsafeMutableRawPointer
    ) {
        var left = count
        guard left > 0 else { return }
        if !isFar && count &+ 5 > place.dataEnd &- place.position {
            place.position &+= count
            return
        }
        if isFar && place.position &+ left &+ 8 <= windowSize {
            // As at level 1: eight at a time, then seven of which those past `count` go nowhere.
            var h3 = place.nextHash3
            var h4 = place.nextHash4
            var position = place.position
            while left > 7 {
                var index = 0
                repeat {
                    unsafe tables.head3(h3).pointee = Int16(truncatingIfNeeded: position)
                    let head4 = unsafe tables.head4(h4)
                    Walk.prepend(position, to: unsafe head4.pointee, in: tables)
                    unsafe head4.pointee = Int16(truncatingIfNeeded: position)
                    position &+= 1
                    index &+= 1
                    let next = place.load32(position)
                    h3 = hash(next & 0xFF_FFFF, bits: hash3Bits)
                    h4 = hash(next, bits: hash4Bits)
                } while index < 8
                left &-= 8
            }
            if !masksEnd {
                place.nextHash3 = h3
                place.nextHash4 = h4
                place.position = position
                if left > 0 { insertOneByOne(Walk.self, tables, &place, count: left) }
                if prefetches { prefetchHeads(tables, place) }
                return
            }
            place.position = position &+ left
            let next = place.load32(position &+ left)
            place.nextHash3 = hash(next & 0xFF_FFFF, bits: hash3Bits)
            place.nextHash4 = hash(next, bits: hash4Bits)
            if prefetches { prefetchHeads(tables, place) }
            var index = 0
            repeat {
                let isWanted = index < left
                let own3 = unsafe tables.head3(h3), own4 = unsafe tables.head4(h4)
                unsafe (isWanted ? own3 : unused.assumingMemoryBound(to: Int16.self)).pointee = Int16(truncatingIfNeeded: position &+ index)
                let head4 = unsafe isWanted ? own4 : unused.assumingMemoryBound(to: Int16.self)
                unsafe Walk.prepend(position &+ index, to: head4.pointee, in: tables, if: isWanted, else: unused)
                unsafe head4.pointee = Int16(truncatingIfNeeded: position &+ index)
                index &+= 1
                let next = place.load32(position &+ index)
                h3 = hash(next & 0xFF_FFFF, bits: hash3Bits)
                h4 = hash(next, bits: hash4Bits)
            } while index < 7
            return
        }
        repeat {
            if _slowPath(place.position >= windowSize) {
                tables.rebase(Walk.tablesEnd)
                place.slide()
            }
            let fitting = min(left, windowSize &- place.position)
            left &-= fitting
            insertOneByOne(Walk.self, tables, &place, count: fitting)
        } while left != 0
        if prefetches { prefetchHeads(tables, place) }
    }

    /// Inserts `count` positions, one at least, all within the window's tables.
    @inline(__always)
    private static func insertOneByOne<Walk: ChainWalk>(_ walking: Walk.Type, _ tables: MatchTables.View, _ place: inout ParsePlace, count: Int) {
        var position = place.position
        let end = position &+ count
        var h3 = place.nextHash3
        var h4 = place.nextHash4
        repeat { // Not `for … in`: see `rebase`.
            // Unsafe: two heads. Safe: `MatchTables.View` masks their index.
            unsafe tables.head3(h3).pointee = Int16(truncatingIfNeeded: position)
            let head4 = unsafe tables.head4(h4)
            Walk.prepend(position, to: unsafe head4.pointee, in: tables)
            unsafe head4.pointee = Int16(truncatingIfNeeded: position)
            position &+= 1
            let next = place.load32(position)
            h3 = hash(next & 0xFF_FFFF, bits: hash3Bits)
            h4 = hash(next, bits: hash4Bits)
        } while position < end
        place.nextHash3 = h3
        place.nextHash4 = h4
        place.position = end
    }

    /// Whether the block ends at the place, asked only when the symbols it was given are used up.
    @inline(__always)
    private static func endsBlock(_ place: inout ParsePlace, _ block: inout BlockInProgress) -> Bool {
        let position = unsafe (place.window - block.input) &+ place.position
        let ends = unsafe block.splitter.endsBlock(
            length: position &- block.start, remaining: block.dataEnd &- position, sequenceCount: place.sequence - block.sequences,
            symbolsLeft: place.symbolsLeft, block.frequencies
        )
        place.symbolsLeft = block.splitter.symbols
        return ends
    }

    /// What the parsers need to know of the block, and keep of it, but not in registers.
    @safe
    struct BlockInProgress {
        /// The input, the block's first byte in it, and where it ends.
        let input: UnsafeRawPointer
        let start: Int
        let dataEnd: Int
        let sequences: UnsafeMutablePointer<UInt64>
        let frequencies: UnsafeMutablePointer<UInt32>
        let lengthSlots: UnsafePointer<UInt8>
        var splitter = BlockSplitter()
    }

    /// Greedy parsing: take the longest match at each position (libdeflate's levels 2–4). Returns whether the block ends, before the place's end or at it.
    @inline(always)
    private static func parseGreedy(
        isFar: Bool, _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int, _ block: inout BlockInProgress, _ result: inout ParsePlace
    ) -> Bool {
        var place = result.inRegisters()
        let frequencies = unsafe block.frequencies
        let lengthSlots = unsafe block.lengthSlots
        let unused = unsafe UnsafeMutableRawPointer(mutating: lengthSlots + SymbolTables.unusedOffset)
        let depth = parameters.maxSearchDepth
        let niceLength = parameters.niceLength
        var ends = false
        repeat {
            let (length, distance) = longestMatch(
                SingleHop.self, isFar: isFar, prefetches: true, counts: false, tables, &place, bestLength: minimumMatch &- 1, niceLength: niceLength, depth: depth
            )
            // A 3-byte match far away costs about as much as its literals.
            if length >= minimumMatch && (length > 3 || distance <= 4096) {
                unsafe place.addMatch(at: place.position, length: length, distance: distance, lengthSlots, frequencies)
                place.position &+= 1
                unsafe skip(SingleHop.self, isFar: isFar, prefetches: true, masksEnd: true, tables, &place, count: length &- 1, unused: unused)
            } else {
                unsafe place.addLiteral(place.position, frequencies)
                place.position &+= 1
            }
            if place.symbolsLeft <= 0 && endsBlock(&place, &block) {
                ends = true
                break
            }
        } while place.position < place.end
        result.set(place)
        return ends
    }

    @inline(never)
    static func parseGreedyFar(
        _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int, _ block: inout BlockInProgress, _ place: inout ParsePlace
    ) -> Bool {
        parseGreedy(isFar: true, tables, parameters, minimumMatch: minimumMatch, &block, &place)
    }

    @inline(never)
    static func parseGreedyNear(
        _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int, _ block: inout BlockInProgress, _ place: inout ParsePlace
    ) -> Bool {
        parseGreedy(isFar: false, tables, parameters, minimumMatch: minimumMatch, &block, &place)
    }

    /// Lazy parsing: before taking a match, look for a better one at the next position (and with `lazy2`,
    /// the one after), weighing a longer length against a farther distance (libdeflate's levels 5–9). Returns as `parseGreedy`.
    @inline(always)
    private static func parseLazy<Walk: ChainWalk>(
        _ walking: Walk.Type, isFar: Bool, _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int,
        _ block: inout BlockInProgress, _ result: inout ParsePlace
    ) -> Bool {
        var place = result.inRegisters()
        let frequencies = unsafe block.frequencies
        let lengthSlots = unsafe block.lengthSlots
        let unused = unsafe UnsafeMutableRawPointer(mutating: lengthSlots + SymbolTables.unusedOffset)
        let lazy2 = parameters.strategy == .lazy2
        let depth = parameters.maxSearchDepth
        let niceLength = parameters.niceLength
        var ends = false
        repeat {
            var (length, distance) = longestMatch(
                Walk.self, isFar: isFar, prefetches: Walk.isLong, counts: true, tables, &place, bestLength: minimumMatch &- 1, niceLength: niceLength, depth: depth
            )
            if length < minimumMatch || (length == 3 && distance > 8192) {
                unsafe place.addLiteral(place.position, frequencies)
                place.position &+= 1
            } else {
                place.position &+= 1
                // A match at the position before the place's.
                while true {
                    if length >= (isFar ? niceLength : place.niceLength) {
                        unsafe place.addMatch(at: place.position &- 1, length: length, distance: distance, lengthSlots, frequencies)
                        unsafe skip(Walk.self, isFar: isFar, prefetches: Walk.isLong, masksEnd: false, tables, &place, count: length &- 1, unused: unused)
                        break
                    }
                    // Half the depth for the lookahead: the first search matters more.
                    let (nextLength, nextDistance) = longestMatch(
                        Walk.self, isFar: isFar, prefetches: Walk.isLong, counts: true, tables, &place, bestLength: length &- 1, niceLength: niceLength, depth: depth &>> 1
                    )
                    place.position &+= 1
                    if nextLength >= length && 4 &* (nextLength &- length) &+ (log2(distance) &- log2(nextDistance)) > 2 {
                        unsafe place.addLiteral(place.position &- 2, frequencies)
                        length = nextLength
                        distance = nextDistance
                        continue
                    }
                    if lazy2 {
                        let (thirdLength, thirdDistance) = longestMatch(
                            Walk.self, isFar: isFar, prefetches: Walk.isLong, counts: true, tables, &place, bestLength: length &- 1, niceLength: niceLength, depth: depth &>> 2
                        )
                        place.position &+= 1
                        if thirdLength >= length && 4 &* (thirdLength &- length) &+ (log2(distance) &- log2(thirdDistance)) > 6 {
                            unsafe place.addLiteral(place.position &- 3, frequencies)
                            unsafe place.addLiteral(place.position &- 2, frequencies)
                            length = thirdLength
                            distance = thirdDistance
                            continue
                        }
                        unsafe place.addMatch(at: place.position &- 3, length: length, distance: distance, lengthSlots, frequencies)
                        unsafe skip(Walk.self, isFar: isFar, prefetches: Walk.isLong, masksEnd: false, tables, &place, count: length &- 3, unused: unused)
                    } else {
                        unsafe place.addMatch(at: place.position &- 2, length: length, distance: distance, lengthSlots, frequencies)
                        unsafe skip(Walk.self, isFar: isFar, prefetches: Walk.isLong, masksEnd: false, tables, &place, count: length &- 2, unused: unused)
                    }
                    break
                }
            }
            if place.symbolsLeft <= 0 && endsBlock(&place, &block) {
                ends = true
                break
            }
        } while place.position < place.end
        result.set(place)
        return ends
    }

    @inline(never)
    static func parseLazyFar<Walk: ChainWalk>(
        _ walking: Walk.Type, _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int, _ block: inout BlockInProgress, _ place: inout ParsePlace
    ) -> Bool {
        parseLazy(Walk.self, isFar: true, tables, parameters, minimumMatch: minimumMatch, &block, &place)
    }

    @inline(never)
    static func parseLazyNear<Walk: ChainWalk>(
        _ walking: Walk.Type, _ tables: MatchTables.View, _ parameters: DeflateLevelParameters, minimumMatch: Int, _ block: inout BlockInProgress, _ place: inout ParsePlace
    ) -> Bool {
        parseLazy(Walk.self, isFar: false, tables, parameters, minimumMatch: minimumMatch, &block, &place)
    }
}
