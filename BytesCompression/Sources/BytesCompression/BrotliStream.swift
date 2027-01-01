internal import Bytes

/// A meta-block's prefix codes, packed in one arena: each tree's root table (8-bit index), then its
/// subtables. Entries: bits 0–4 the code length (a subtable's index width, for links), bits 5–6 the kind
/// (0 symbol, 1 subtable link, 2 invalid), bits 8–23 the symbol (a link's offset from the tree's start). A command's or a
/// distance's symbol also has, in bits 24–29, its code's length and its extra bits' together, and a command's in bits 18–19 the
/// distance context (its symbol is below 704, bits 8–17): ``Followers``.
///
/// The arena only grows, and is kept across streams: after the first, reading codes allocates nothing. It's allocated
/// uninitialized: every entry a decode reads was written by the table it's in (each tree is built before a symbol is
/// decoded with it, and `HuffmanTable.build` writes every entry of a complete code's root and subtables; a
/// single-symbol code writes its root), so making a decoder touches none of it (RESULTS.md, 2026-11-24).
@safe
struct BrotliPrefixCodes: ~Copyable {
    private var arena: UninitializedBuffer<UInt32>
    private var used = 0
    /// Scratch for reading a code, kept so nothing is zeroed per code: the used symbols in value order
    /// (``Scratch/symbols``), their lengths, and the symbols in canonical order. In the stream's workspace, which
    /// owns it and outlives these codes (both are the stream's).
    private let scratch: UnsafeMutableRawPointer
    static var rootBits: Int { 8 }

    /// The scratch's layout: 704 `UInt16`s, 704 more, then 704 bytes.
    enum Scratch {
        static var symbols: Int { 0 }
        static var sorted: Int { 704 &* 2 }
        static var lengths: Int { 704 &* 4 }
        static var byteCount: Int { 704 &* 5 }
    }

    /// What follows a code's symbols in the stream, noted in their entries so that the fast loop can move past both at once: what
    /// it decodes next then waits for this entry alone, not for the extra bits' count from another table.
    /// (Safe: the table it may hold is read in ``entry(symbol:length:)`` alone, during the ``read(_:alphabetSize:followers:)`` it's
    /// passed to.)
    @safe
    enum Followers {
        case nothing
        /// An insert-and-copy symbol's extra bits, from the command table.
        case commands(UnsafePointer<UInt64>)
        /// A distance code's.
        case distances(directCodes: Int, postfixBits: Int)

        /// `symbol`'s entry, its code `length` bits.
        @inline(__always)
        func entry(symbol: Int, length: Int) -> UInt32 {
            let entry = UInt32(truncatingIfNeeded: length | symbol &<< 8)
            switch self {
            case .nothing:
                return entry
            case let .commands(table):
                // Unsafe: an unchecked load. Safe: the table has the alphabet's 704 entries, and `symbol` is in the alphabet.
                assert(symbol >= 0 && symbol < 704)
                let command = unsafe table[symbol]
                let extra = Int(truncatingIfNeeded: command &>> 32 & 0xFF) &+ Int(truncatingIfNeeded: command &>> 40 & 0xFF)
                // The copy's length, 2, 3, 4, or more (lengths up to 9 have no extra bits): the distance's context.
                let context = min(Int(truncatingIfNeeded: command &>> 16 & 0xFFFF), 5) &- 2
                return entry | UInt32(truncatingIfNeeded: context &<< 18 | (length &+ extra) &<< 24)
            case let .distances(directCodes, postfixBits):
                let value = symbol &- directCodes &- 16
                let extra = value >= 0 ? 1 &+ value &>> (postfixBits &+ 1) : 0
                return entry | UInt32(truncatingIfNeeded: (length &+ extra) &<< 24)
            }
        }
    }

    /// An entry's symbol, but a command's.
    @inline(__always)
    static func symbol(_ entry: UInt32) -> Int { Int(entry &>> 8 & 0xFFFF) }

    /// Codes reading with `scratch` (``Scratch/byteCount`` bytes, aligned for `UInt16`), which must outlive them.
    init(scratch: UnsafeMutableRawPointer) {
        arena = UninitializedBuffer(count: 64 << 10)
        unsafe self.scratch = scratch
    }

    /// Forgets the codes, for the next meta-block.
    mutating func removeAll() {
        used = 0
    }

    /// The arena's entries in use: a mark to drop the tables built after it (``removeAll(after:)``).
    var mark: Int { used }

    /// Drops the tables built since `mark`: a part of a header that ran past the input's end, read again later.
    mutating func removeAll(after mark: Int) {
        used = mark
    }

    /// Decodes a symbol with the tree at `tree`. 15 bits must be buffered.
    @inline(__always)
    func decode(_ bits: inout BitBuffer, tree: Int) -> Int {
        Self.decode(&bits, table: arena.span, tree: tree)
    }

    /// The arena's start, for the fast loop's unchecked loads: valid while the codes live and no code is read (only
    /// ``read(_:alphabetSize:)`` grows the arena).
    var arenaBase: UnsafePointer<UInt32> {
        // Unsafe: the arena's address. Safe: as the property says; its users hold it only within one call.
        @inline(__always) get { unsafe UnsafePointer(arena.base) }
    }

    /// ``decode(_:table:tree:)`` without bounds checks (the fast loop's form): every entry it reads is in the arena's
    /// first `used` entries, which `limit` is (checked in debug builds).
    ///
    /// The invariant, which every `tree` the fast loop passes satisfies: `tree` is a table's offset from ``read``, which
    /// built its root (256 entries) and subtables at `tree..<tree + maximumTableSize(alphabet)`, within `used`, with
    /// every entry written and every link's offset plus its index inside its own table. The fast loop's trees come from
    /// slots indexed by block types below their counts (``BrotliBlocks/switchBlock(_:category:table:)`` keeps them
    /// below, and throws for a category of one type, whose codes another meta-block may have left) and
    /// by context map values below the tree counts (read below them, and inverse move-to-front keeps values at positions
    /// below a count below it); slots past the counts aren't read, and a zeroed slot is offset 0, the meta-block's
    /// first table, which every meta-block builds. A code cut short by the input's end builds the one-symbol table.
    @unsafe @inline(__always)
    static func decode(_ bits: inout BitRegister<LeastSignificantFirst>, arena: UnsafePointer<UInt32>, limit: Int, tree: Int) -> Int {
        let entry = unsafe entry(bits.bits, arena: arena, limit: limit, tree: tree)
        // `consume(bitCount:)`, its shift by the entry as it is: a shift takes its count's low 6 bits, the length and the
        // kind's low bit, which only a link has set. The next symbol waits for this shift, not for a mask before it.
        bits.bits = bits.bits &>> UInt64(truncatingIfNeeded: entry)
        bits.bitCount &-= Int(entry & 0x1F)
        return symbol(entry)
    }

    /// The entry of the symbol that `window` starts with, in the tree at `tree`: ``decode(_:arena:limit:tree:)`` without moving
    /// past it.
    @unsafe @inline(__always)
    static func entry(_ window: UInt64, arena: UnsafePointer<UInt32>, limit: Int, tree: Int) -> UInt32 {
        assert(tree >= 0 && tree &+ (1 &<< rootBits) <= limit, "a tree outside the arena's tables")
        // Unsafe: unchecked loads. Safe: `decode`'s invariant.
        let root = unsafe arena + tree
        var entry = unsafe root[Int(truncatingIfNeeded: window & 0xFF)]
        // (Bit 5 alone says a link: the kinds are 0 to 2.)
        if entry & 0x20 != 0 {
            let index = Int(truncatingIfNeeded: window &>> 8) & ((1 &<< Int(entry & 0x1F)) &- 1)
            assert(tree &+ Int(entry &>> 8) &+ index < limit, "a subtable outside the arena's tables")
            entry = unsafe root[Int(entry &>> 8) &+ index]
        }
        assert(entry & 0x20 == 0, "a link in a subtable")
        return entry
    }

    /// The arena, for decoding many symbols without re-borrowing it each time.
    var table: Span<UInt32> {
        @_lifetime(borrow self)
        get { arena.span }
    }

    /// Decodes a symbol with the tree at `tree` in `table`. 15 bits must be buffered.
    @inline(__always)
    static func decode(_ bits: inout BitBuffer, table: Span<UInt32>, tree: Int) -> Int {
        var entry = table[tree &+ Int(truncatingIfNeeded: bits.bits & 0xFF)]
        if entry & 0x60 == 0x20 {
            let index = Int(truncatingIfNeeded: bits.bits &>> 8) & ((1 &<< Int(entry & 0x1F)) &- 1)
            entry = table[tree &+ Int(entry &>> 8) &+ index]
        }
        bits.consume(bitCount: Int(entry & 0x1F))
        return symbol(entry)
    }

    /// Reads a prefix code (RFC 7932, 3.4 and 3.5) and builds its table at the end of the arena.
    ///
    /// - Returns: The table's offset in the arena.
    /// - Throws: ``BytesError/invalidValue`` for an invalid code. Past the end of the input, zeros are read and
    ///   the caller checks for the overrun.
    mutating func read(_ bits: inout BitBuffer, alphabetSize: Int, followers: Followers = .nothing) throws(BytesError) -> Int32 {
        var counts = InlineArray<17, Int>(repeating: 0)
        var symbolCount = 0
        // Unsafe (the three): spans over the scratch's arrays. Safe: each holds 704 values of its type, aligned for it,
        // in the stream's workspace, which outlives this call; the spans are locals, one per array.
        var readSymbols = unsafe MutableSpan(_unsafeStart: (scratch + Scratch.symbols).assumingMemoryBound(to: UInt16.self), count: 704)
        var readLengths = unsafe MutableSpan(_unsafeStart: (scratch + Scratch.lengths).assumingMemoryBound(to: UInt8.self), count: 704)
        var sorted = unsafe MutableSpan(_unsafeStart: (scratch + Scratch.sorted).assumingMemoryBound(to: UInt16.self), count: 704)
        bits.refill()
        let skip = Int(bits.read(bitCount: 2))
        var singleSymbol = -1
        if skip == 1 {
            // Simple: 1 to 4 symbols with fixed lengths.
            var alphabetBits = 0
            while (1 &<< alphabetBits) < alphabetSize {
                alphabetBits &+= 1
            }
            let count = Int(bits.read(bitCount: 2)) &+ 1
            var symbols = InlineArray<4, Int>(repeating: 0)
            for index in 0..<count {
                bits.refill()
                let symbol = Int(bits.read(bitCount: alphabetBits))
                guard symbol < alphabetSize || bits.isOverrun else { throw .invalidValue }
                symbols[index] = min(symbol, alphabetSize &- 1)
                for other in 0..<index where symbols[other] == symbols[index] && !bits.isOverrun {
                    throw .invalidValue
                }
            }
            var lengths = InlineArray<4, Int>(repeating: 0)
            switch count {
            case 1:
                singleSymbol = symbols[0]
            case 2:
                lengths = [1, 1, 0, 0]
            case 3:
                lengths = [1, 2, 2, 0]
            default:
                lengths = bits.read(bitCount: 1) == 0 ? [2, 2, 2, 2] : [1, 2, 3, 3]
            }
            if count > 1 {
                // Canonical order, by length then value: an insertion sort of at most four keys.
                var keys = InlineArray<4, Int>(repeating: 0)
                for index in 0..<count {
                    var slot = index
                    let key = lengths[index] &<< 16 | symbols[index]
                    while slot > 0 && keys[slot &- 1] > key {
                        keys[slot] = keys[slot &- 1]
                        slot &-= 1
                    }
                    keys[slot] = key
                }
                for index in 0..<count {
                    sorted[index] = UInt16(truncatingIfNeeded: keys[index])
                    counts[keys[index] &>> 16] &+= 1
                }
                symbolCount = count
            }
        } else {
            symbolCount = try Self.readComplexCodeLengths(
                &bits, skip: skip, alphabetSize: alphabetSize, symbols: &readSymbols, lengths: &readLengths, counts: &counts
            )
            // A counting sort of the used symbols, read in value order, into canonical order.
            // `while` loops, not `for … in`: unoptimized, a range's iterator is an unspecialized generic call per
            // symbol (`LESSONS.md`, "Debug test time is `for … in` over ranges").
            var offsets = InlineArray<17, Int>(repeating: 0)
            var length = 1
            while length < 16 {
                offsets[length &+ 1] = offsets[length] &+ counts[length]
                length &+= 1
            }
            var index = 0
            while index < symbolCount {
                let length = Int(readLengths[index]) & 0xF
                sorted[offsets[length]] = readSymbols[index]
                offsets[length] &+= 1
                index &+= 1
            }
        }
        if bits.isOverrun {
            // Truncated: the lengths may not be a valid code, and the caller starts over. A trivial table keeps
            // the arena consistent meanwhile.
            singleSymbol = 0
        }
        // Built at the end of the arena, which grows if needed.
        let capacity = Brotli.maximumTableSize(alphabetSize: alphabetSize)
        reserve(capacity)
        let offset = used
        var all = arena.mutableSpan
        var table = all._mutatingExtracting(offset..<(offset &+ capacity))
        if singleSymbol >= 0 {
            // One symbol, with a code of no bits.
            let entry = followers.entry(symbol: singleSymbol, length: 0)
            for index in 0..<(1 << Self.rootBits) {
                table[index] = entry
            }
            used &+= 1 << Self.rootBits
        } else {
            used &+= try HuffmanTable.build(
                sortedSymbols: sorted.span.extracting(0..<symbolCount), counts: counts,
                bitOrder: .leastSignificantFirst, rootBits: Self.rootBits, maximumCodeLength: 15,
                allowingIncomplete: false, into: &table, invalid: 2 &<< 5,
                symbol: { symbol, length in followers.entry(symbol: symbol, length: length) },
                subtable: { offset, bits in UInt32(truncatingIfNeeded: bits | offset &<< 8) | 1 &<< 5 }
            )
        }
        return Int32(truncatingIfNeeded: offset)
    }

    /// Makes room for `capacity` entries after those in use, keeping these.
    private mutating func reserve(_ capacity: Int) {
        if used &+ capacity > arena.count {
            var bigger = UninitializedBuffer<UInt32>(count: max(arena.count &* 2, used &+ capacity))
            do {
                var target = bigger.mutableSpan
                let old = arena.span
                for index in 0..<used {
                    target[index] = old[index]
                }
            }
            arena = bigger
        }
    }

    /// Adds `count` entries that aren't a code's, for the fast loop to find trees by (``BrotliStream/addContextTrees()``): `body`
    /// writes each that's going to be read.
    ///
    /// - Returns: Their offset in the arena.
    mutating func append(count: Int, _ body: (inout MutableSpan<UInt32>) -> Void) -> Int {
        reserve(count)
        let offset = used
        var all = arena.mutableSpan
        var entries = all._mutatingExtracting(offset..<(offset &+ count))
        body(&entries)
        used &+= count
        return offset
    }

    /// Reads a complex prefix code's code lengths: the code-length code's lengths in a fixed order, then the
    /// symbols' lengths with repeat codes 16 (the last nonzero length) and 17 (zeros). Collects only the
    /// used symbols, in value order, with their lengths, and counts each length; runs of zeros cost nothing.
    ///
    /// - Returns: The number of used symbols.
    private static func readComplexCodeLengths(
        _ bits: inout BitBuffer, skip: Int, alphabetSize: Int,
        symbols: inout MutableSpan<UInt16>, lengths: inout MutableSpan<UInt8>, counts: inout InlineArray<17, Int>
    ) throws(BytesError) -> Int {
        // The code-length code's own lengths, 0 through 5, each coded in 2 to 4 bits (Google's `kCodeLengthPrefixLength` and `kCodeLengthPrefixValue`,
        // a nibble for each value of the next 4 bits). 14 fit a refill.
        let prefixLengths: UInt64 = 0x4222_3222_4222_3222, prefixValues: UInt64 = 0x5340_2340_1340_2340
        let order = Brotli.codeLengthOrder
        // The symbols of each length, a bit each.
        var symbolsOfLength: InlineArray<8, UInt32> = [0, 0, 0, 0, 0, 0, 0, 0]
        var space = 32
        var codes = 0
        var index = skip
        while index < 18 && space > 0 {
            bits.refill()
            var window = bits.bits
            var taken = 0
            let stop = min(index &+ 14, 18)
            while index < stop && space > 0 {
                let shift = (window & 15) &<< 2
                let length = Int(truncatingIfNeeded: prefixLengths &>> shift & 15), value = Int(truncatingIfNeeded: prefixValues &>> shift & 7)
                window &>>= UInt64(truncatingIfNeeded: length)
                taken &+= length
                symbolsOfLength[value] |= 1 &<< UInt32(order[index])
                space &-= (32 &>> value) & (value == 0 ? 0 : 63)
                codes &+= value == 0 ? 0 : 1
                index &+= 1
            }
            bits.consume(bitCount: taken)
        }
        if bits.isOverrun { return 0 }
        guard codes == 1 || space == 0 else { throw .invalidValue }
        // Decoded with a direct table of the next 5 bits, `symbol << 8 | length`: canonical codes in order are runs of it, its index read from its highest bit
        // down (so the n-th entry of all goes where n's 5 bits reversed say).
        var table = InlineArray<32, UInt16>(repeating: 0)
        if codes == 1 {
            // The one symbol, in no bits.
            let used = symbolsOfLength[1] | symbolsOfLength[2] | symbolsOfLength[3] | symbolsOfLength[4] | symbolsOfLength[5]
            let entry = UInt16(truncatingIfNeeded: used.trailingZeroBitCount &<< 8)
            for index in 0..<32 {
                table[index] = entry
            }
        } else {
            let reversed: InlineArray<32, UInt8> = [
                0, 16, 8, 24, 4, 20, 12, 28, 2, 18, 10, 26, 6, 22, 14, 30, 1, 17, 9, 25, 5, 21, 13, 29, 3, 19, 11, 27, 7, 23, 15, 31,
            ]
            var next = 0
            for length in 1...5 {
                var symbols = symbolsOfLength[length]
                while symbols != 0 {
                    let entry = UInt16(truncatingIfNeeded: symbols.trailingZeroBitCount &<< 8 | length)
                    symbols &= symbols &- 1
                    // (`space == 0`: the runs fill the table exactly.)
                    for _ in 0..<(32 &>> length) {
                        table[Int(reversed[next & 31])] = entry
                        next &+= 1
                    }
                }
            }
        }
        precondition(symbols.count >= alphabetSize && lengths.count >= alphabetSize)
        var used = 0
        var symbol = 0
        var previous = 8
        var repeatCount = 0
        var repeatLength = 0
        var remaining = 32768
        while symbol < alphabetSize && remaining > 0 {
            // As many codes as a refill holds (7 at least, of 5 bits and 3 extra ones at most), from a window in a register: `bits` is memory here, and each
            // code waits for the one before it. Past the input's end the codes are zeros: `symbol` still moves on, and the overrun is found below.
            bits.refill()
            var window = bits.bits
            var taken = 0
            repeat {
                let entry = Int(table[Int(truncatingIfNeeded: window & 31)])
                let code = entry &>> 8
                window &>>= UInt64(truncatingIfNeeded: entry & 0xFF)
                taken &+= entry & 0xFF
                if code < 16 {
                    // A symbol's length or, as likely, none: the same stores either way, kept only for a length. (`used <= symbol`.)
                    let isUsed = code == 0 ? 0 : 1
                    symbols[used] = UInt16(truncatingIfNeeded: symbol)
                    lengths[used] = UInt8(truncatingIfNeeded: code)
                    used &+= isUsed
                    counts[code] &+= 1
                    previous = code == 0 ? previous : code
                    remaining &-= (32768 &>> code) & (0 &- isUsed)
                    repeatCount = 0
                    symbol &+= 1
                } else {
                    let extraBits = code == 16 ? 2 : 3
                    let length = code == 16 ? previous : 0
                    if repeatLength != length {
                        repeatCount = 0
                        repeatLength = length
                    }
                    let old = repeatCount
                    if repeatCount > 0 {
                        repeatCount = (repeatCount &- 2) &<< extraBits
                    }
                    repeatCount &+= Int(truncatingIfNeeded: window) & ((1 &<< extraBits) &- 1) &+ 3
                    window &>>= UInt64(truncatingIfNeeded: extraBits)
                    taken &+= extraBits
                    let delta = repeatCount &- old
                    guard symbol &+ delta <= alphabetSize else {
                        bits.consume(bitCount: taken)
                        if bits.isOverrun { return used }
                        throw .invalidValue
                    }
                    if length != 0 {
                        for offset in 0..<delta {
                            symbols[used &+ offset] = UInt16(truncatingIfNeeded: symbol &+ offset)
                            lengths[used &+ offset] = UInt8(truncatingIfNeeded: length)
                        }
                        used &+= delta
                        counts[length] &+= delta
                        remaining &-= delta &<< (15 &- length)
                    }
                    symbol &+= delta
                }
            } while taken <= BitBuffer.minimumRefill &- 8 && symbol < alphabetSize && remaining > 0
            bits.consume(bitCount: taken)
        }
        counts[0] = 0
        if bits.isOverrun { return used }
        guard remaining == 0 else { throw .invalidValue }
        return used
    }

    /// Reads a block count with the tree at `tree`: up to 15 + 24 bits.
    @inline(__always)
    func readBlockCount(_ bits: inout BitBuffer, tree: Int) -> Int {
        let code = decode(&bits, tree: tree)
        return Int(Brotli.blockCountBases[code]) &+ Int(bits.read(bitCount: Int(Brotli.blockCountExtraBits[code])))
    }
}

/// Block switching for the three categories: literals (0), commands (1), distances (2).
struct BrotliBlocks {
    var typeCounts = InlineArray<3, Int>(repeating: 1)
    var types = InlineArray<3, Int>(repeating: 0)
    var previousTypes = InlineArray<3, Int>(repeating: 1)
    /// Symbols left in each category's current block.
    var lengths = InlineArray<3, Int>(repeating: 1 << 24)
    var typeTrees = InlineArray<3, Int32>(repeating: 0)
    var countTrees = InlineArray<3, Int32>(repeating: 0)

    /// Switches `category` to its next block type: a block-type code and a block count, up to 15 + 15 + 24
    /// bits, read from `window` (the bit buffer's bits after a refill: 56 or more).
    ///
    /// Out of line: rare, and inlined three times it pushed the command loop past the inliner's budget. It
    /// takes the bits by value and returns how many it used, so the caller's bit buffer never has its
    /// address taken: passed `inout` to a call, it lived in memory for the whole loop (stored and reloaded
    /// around every literal, with its bit order tested at run time).
    ///
    /// A category with one block type has no block-type or block-count code: its single block is 2^24 symbols long,
    /// and running past it (zero-output commands, such as dictionary words whose transform omits the whole word, let a
    /// meta-block hold more) is an error, as in Google's decoder (`DecodeBlockTypeAndLength`). Reading on would use
    /// another meta-block's codes, and types outside the count, which the fast loop's unchecked decodes rely on not
    /// seeing. With two or more types the codes are this meta-block's: a type code is below the count plus 2, so
    /// `code - 2`, the previous type, and the last type plus 1 (wrapped once) are all below the count.
    ///
    /// - Returns: The bits used.
    /// - Throws: ``BytesError/invalidValue`` if the category has one block type.
    @inline(never)
    mutating func switchBlock(_ window: UInt64, category: Int, table: Span<UInt32>) throws(BytesError) -> Int {
        guard typeCounts[category] >= 2 else { throw .invalidValue }
        var used = 0
        let code = Self.decode(window, table: table, tree: Int(UInt32(bitPattern: typeTrees[category])), used: &used)
        var type: Int = switch code {
        case 0: previousTypes[category]
        case 1: types[category] &+ 1
        default: code &- 2
        }
        if type >= typeCounts[category] { type &-= typeCounts[category] }
        previousTypes[category] = types[category]
        types[category] = type
        let countCode = Self.decode(window &>> UInt64(used), table: table, tree: Int(UInt32(bitPattern: countTrees[category])), used: &used)
        let extraBits = Int(Brotli.blockCountExtraBits[countCode])
        let extra = Int(truncatingIfNeeded: (window &>> UInt64(used)) & ((1 &<< UInt64(extraBits)) &- 1))
        lengths[category] = Int(Brotli.blockCountBases[countCode]) &+ extra
        return used &+ extraBits
    }

    /// Decodes a symbol from the low bits of `window` with the tree at `tree`, adding its length to `used`.
    @inline(__always)
    static func decode(_ window: UInt64, table: Span<UInt32>, tree: Int, used: inout Int) -> Int {
        var entry = table[tree &+ Int(truncatingIfNeeded: window & 0xFF)]
        if entry & 0x60 == 0x20 {
            let index = Int(truncatingIfNeeded: window &>> 8) & ((1 &<< Int(entry & 0x1F)) &- 1)
            entry = table[tree &+ Int(entry &>> 8) &+ index]
        }
        used &+= Int(entry & 0x1F)
        return BrotliPrefixCodes.symbol(entry)
    }
}

/// A Brotli stream's state, tables, and context maps, decoding into whatever buffer it's given.
@safe
package struct BrotliStream: ~Copyable {
    /// The stream's tables, the codes' scratch, and the padded tail, in one zeroed allocation (``Layout``): making a
    /// decoder took 13 mallocs, one per table (RESULTS.md, 2026-12-20). Its tables, by offset:
    ///
    /// - The insert-and-copy symbols' lengths (``commandTable``).
    /// - Each literal, command, and distance tree's offset in the codes' arena (256 `Int32`s each), and for each
    ///   literal block type whose 64 contexts all map to one tree, that tree's offset (the "trivial" trees).
    /// - Each literal block type's context mode, times 512: the offset of its lookup table.
    /// - The literal context map (64 entries per block type) and the distance context map (4 per block type). Zeroed:
    ///   uninitialized, the literal map (16 KB) saved its fill but the fast loop ran up to 0.4% more instructions on
    ///   Brotli's decode rows (RESULTS.md, 2026-11-24, E1).
    ///
    /// Zeroed, every tree offset is a table's: offset 0 is the meta-block's first table, and every meta-block builds
    /// one before its commands.
    private let workspace: CodecWorkspace
    /// The fast loop's tables' addresses in ``workspace``, each stored: made from the workspace's base and constant
    /// offsets, the loop ran up to 0.5% more instructions on the large rows (the offsets rematerialized in it,
    /// RESULTS.md, 2026-12-20), as separate loads it runs as with an allocation per table.
    private let fastTables: FastTables
    private var codes: BrotliPrefixCodes

    /// See ``fastTables``.
    @unsafe
    private struct FastTables {
        let commandTable: UnsafePointer<UInt64>
        let literalTrees: UnsafePointer<Int32>
        let commandTrees: UnsafePointer<Int32>
        let distanceTrees: UnsafePointer<Int32>
        let trivialTrees: UnsafePointer<Int32>
        let contextModes: UnsafePointer<UInt16>
        let literalMap: UnsafePointer<UInt8>
        let distanceMap: UnsafePointer<UInt8>
    }

    private var blocks = BrotliBlocks()

    /// ``workspace``'s regions: offsets in bytes.
    private enum Layout {
        static var commandTable: Int { 0 } // 704 `UInt64`s.
        static var literalTrees: Int { 704 &* 8 } // 256 `Int32`s each.
        static var commandTrees: Int { literalTrees &+ 1024 }
        static var distanceTrees: Int { commandTrees &+ 1024 }
        static var trivialTrees: Int { distanceTrees &+ 1024 }
        static var contextModes: Int { trivialTrees &+ 1024 } // 256 `UInt16`s.
        static var literalMap: Int { contextModes &+ 512 } // 64 × 256 bytes.
        static var distanceMap: Int { literalMap &+ 64 &* 256 } // 4 × 256 bytes.
        static var scratch: Int { distanceMap &+ 4 &* 256 } // `BrotliPrefixCodes.Scratch`.
        static var tail: Int { scratch &+ BrotliPrefixCodes.Scratch.byteCount } // `tailBytes`.
        static var byteCount: Int { tail &+ BrotliStream.tailBytes }
    }

    /// A span over `count` values of `workspace` from `offset`.
    @_lifetime(borrow workspace)
    @inline(__always)
    private static func region<T: BitwiseCopyable>(
        _ workspace: borrowing CodecWorkspace, _ offset: Int, count: Int, as type: T.Type
    ) -> Span<T> {
        // Unsafe: a span over the workspace. Safe: ``Layout`` puts `count` values of `T` at `offset`, aligned for it,
        // and the span borrows the workspace, which owns the memory.
        let span = unsafe Span(_unsafeStart: workspace.pointer(offset, as: T.self), count: count)
        return unsafe _overrideLifetime(span, borrowing: workspace)
    }

    /// The same, to write.
    @_lifetime(borrow workspace)
    @inline(__always)
    private static func mutableRegion<T: BitwiseCopyable>(
        _ workspace: borrowing CodecWorkspace, _ offset: Int, count: Int, as type: T.Type
    ) -> MutableSpan<T> {
        // Unsafe: as `region`; callers hold one span over a region at a time, and nothing else reaches the regions.
        let span = unsafe MutableSpan(_unsafeStart: workspace.pointer(offset, as: T.self), count: count)
        return unsafe _overrideLifetime(span, borrowing: workspace)
    }

    enum Stage {
        case streamHeader
        case metablockHeader
        case metadata(remaining: Int)
        case uncompressed(remaining: Int)
        case compressedHeader
        case commands
        case done
    }

    private(set) var stage = Stage.streamHeader
    /// Bits of the next call's first input byte already consumed.
    var bitOffset = 0
    /// The window size the stream declared: how far back a copy may reach.
    private(set) var windowSize = (1 << 16) &- 16
    /// Bytes decoded since the stream's start.
    private var position = 0
    private var isLastMetablock = false
    /// Bytes left in the current meta-block.
    private var metablockRemaining = 0

    private var postfixBits = 0
    private var directCodes = 0
    private var distanceAlphabetSize = 16

    /// The part of a compressed meta-block's header ``readCompressedHeader(_:at:)`` reads next. Each part is read
    /// whole or not at all, and the parts before it stay read: input that arrives a little at a time costs each part
    /// once, and the most input a call needs at once is the largest part (``maximumPartBits``), not the header.
    private enum HeaderPart {
        /// A category's block type count, its block-type and block-count codes, and its first block's count
        /// (categories 0, 1, 2: literals, commands, distances).
        case blockTypes(Int)
        /// The distance parameters, the literal block types' context modes, the literal tree count, and the literal
        /// context map's code.
        case literalMapStart
        /// The literal context map's entries from ``mapIndex``, one at a time.
        case literalMap
        /// The literal context map's move-to-front bit.
        case literalMapEnd
        /// The distance tree count and the distance context map's code.
        case distanceMapStart
        case distanceMap
        case distanceMapEnd
        /// Each tree, one at a time.
        case literalTrees(Int)
        case commandTrees(Int)
        case distanceTrees(Int)
    }

    private var headerPart = HeaderPart.blockTypes(0)
    /// Where the arena has each literal block type's 64 contexts' trees, and each distance block type's 4
    /// (``addContextTrees()``).
    private var literalContextTrees = 0
    private var distanceContextTrees = 0
    private var literalTreeCount = 1
    private var distanceTreeCount = 1
    /// The context map being read: its next entry, its code's offset in the arena, and its longest zero-run code.
    private var mapIndex = 0
    private var mapTree = 0
    private var mapMaximumRun = 0

    /// The last four distances, the most recent at `distanceIndex - 1`.
    private var distances = InlineArray<4, Int>(repeating: 0)
    private var distanceIndex = 0

    // The command in progress.
    private enum CommandPhase {
        case start
        case literals
        case distance
        case copy
    }

    private var phase = CommandPhase.start
    private var insertRemaining = 0
    private var copyLength = 0
    private var copyRemaining = 0
    private var copyDistance = 0
    /// The command's distance is the last one, without a distance code (insert-and-copy cells 0 and 1).
    private var implicitDistance = false

    // The command table (``Layout/commandTable``): each insert-and-copy symbol's lengths, one load in the fast loop:
    // insert base (bits 0–15), copy base (16–31), insert extra bits (32–39), copy extra bits (40–47), and bit 48 for an
    // implicit distance. A copy of `brotliCommandTable`, a literal (RESULTS.md, 2026-11-24): computing it was 79% of
    // making a decoder, and the fast loop reading the global itself ran 1.1–1.7% more instructions than with this copy.

    /// The command table's derivation, which tests check the literal against.
    package static func makeCommandTable() -> [UInt64] {
        var table = [UInt64](repeating: 0, count: 704)
        var span = table.mutableSpan
        for symbol in 0..<704 {
            let cell = symbol &>> 6
            let insertCode = Int(Brotli.cellInsertCodes[cell]) &+ (symbol &>> 3 & 7)
            let copyCode = Int(Brotli.cellCopyCodes[cell]) &+ (symbol & 7)
            span[symbol] = UInt64(Brotli.insertBases[insertCode]) | UInt64(Brotli.copyBases[copyCode]) &<< 16
                | UInt64(Brotli.insertExtraBits[insertCode]) &<< 32 | UInt64(Brotli.copyExtraBits[copyCode]) &<< 40
                | (cell < 2 ? 1 &<< 48 : 0)
        }
        return table
    }

    /// The length of a category's single block when it has one block type: 2^24 (RFC 7932, 9.2). Tests set it lower to
    /// reach the end of that block without 2^24 commands.
    private let singleTypeBlockLength: Int

    init(singleTypeBlockLength: Int = 1 << 24) {
        self.singleTypeBlockLength = singleTypeBlockLength
        workspace = CodecWorkspace(byteCount: Layout.byteCount)
        // Unsafe: the scratch's address. Safe: in the workspace, which the stream keeps as long as the codes.
        codes = unsafe BrotliPrefixCodes(scratch: workspace.pointer(Layout.scratch))
        // Unsafe: the tables' addresses. Safe: in the workspace, which the stream keeps as long as these.
        unsafe fastTables = FastTables(
            commandTable: UnsafePointer(workspace.pointer(Layout.commandTable, as: UInt64.self)),
            literalTrees: UnsafePointer(workspace.pointer(Layout.literalTrees, as: Int32.self)),
            commandTrees: UnsafePointer(workspace.pointer(Layout.commandTrees, as: Int32.self)),
            distanceTrees: UnsafePointer(workspace.pointer(Layout.distanceTrees, as: Int32.self)),
            trivialTrees: UnsafePointer(workspace.pointer(Layout.trivialTrees, as: Int32.self)),
            contextModes: UnsafePointer(workspace.pointer(Layout.contextModes, as: UInt16.self)),
            literalMap: UnsafePointer(workspace.pointer(Layout.literalMap, as: UInt8.self)),
            distanceMap: UnsafePointer(workspace.pointer(Layout.distanceMap, as: UInt8.self))
        )
        distances = [16, 15, 11, 4]
        var commands = Self.mutableRegion(workspace, Layout.commandTable, count: 704, as: UInt64.self)
        let source = brotliCommandTable
        for index in 0..<704 {
            commands[index] = source[index]
        }
    }

    mutating func reset() {
        stage = .streamHeader
        bitOffset = 0
        windowSize = (1 << 16) &- 16
        position = 0
        isLastMetablock = false
        metablockRemaining = 0
        phase = .start
        distances = [16, 15, 11, 4]
        distanceIndex = 0
    }

    var isDone: Bool {
        if case .done = stage { return true }
        return false
    }

    // MARK: - Running

    enum Stop: Equatable {
        case needsInput, outputFull, finished
        /// The careful loop is at a command's start with room again: back to the fast loop (internal to `run`).
        case fastAgain
    }

    /// The fast loop runs while this much input remains at a command's start, and this much output room.
    ///
    /// A command's lengths take at most 117 bits (a block switch, 15 + 15 + 24; the insert-and-copy code, 15;
    /// its extra bits, 24 + 24), leaving 267 of these 384 for its literals, which stop with ``literalMargin`` left (a
    /// literal block switch, 54, comes first). 128 bytes kept small streams in the careful loop: most of a 269-byte stream.
    static var fastInput: Int { 48 }
    static var fastRoom: Int { 64 }

    /// The input bits the fast loop's literals leave: enough for the rest of a command, and for its refills to load 8
    /// bytes each without a check (``refill(_:_:)``).
    ///
    /// The proof, with N the input's bits. A refill leaves at most 63 bits in the register, and the next refill loads the
    /// 8 bytes after them, however many of them were consumed in between: **a refill's load ends at most 63 + 64 = 127
    /// bits past where the refill before it was made** (or past where it is itself, which is never nearer). The most each
    /// step takes: a block switch 54 bits (two codes of 15, and 24 extra), any other code 15, an insert's, copy's, or
    /// distance's extra bits 24. So, in the order the loop takes them, whichever of the three switches there are:
    ///
    /// | Step | Starts at most at | Its refills | load up to |
    /// |---|---|---|---|
    /// | A command: switch, code, the insert's and the copy's extra bits | C = N − 384 (the guard) | at C, C + 54, and (read again) its end, C + 117 | N − 203 |
    /// | A literal block: switch, then a run | L = N − 128: C + 117, or a run's end | at L, L + 54 | N − 1 |
    /// | Its run: `(N − P − 128) · 17 / 256` literals (under a 15th), or none and the loop stops | P < N − 128 | each before the run's end, N − 128 | N − 1 |
    /// | A distance: switch; code and extra bits | D = N − 128: C + 117, or the last run's end | at D, D + 54 | N − 1 |
    ///
    /// Two refills after a block switch would break it: the second's load could end at N − 128 + 54 + 127, past the input.
    /// So a code and its extra bits (15 + 24, of the 56 a refill leaves) share one. (A command's code and its two lengths' extra
    /// bits are up to 63, all in the register too: 64 of its bits are the stream's after a refill. Past the 56 it surely counts,
    /// it's started again where they end, a load of the 8 bytes there.) The next refill is a command's, after
    /// its guard, and nothing else moves the register: a copy or a dictionary word reads no input.
    /// `BrotliFastMarginTests` decodes such commands, cut at every byte, with the input's end at an unreadable page.
    static var literalMargin: Int { 128 }

    /// Refills the fast loop's register, unchecked.
    @unsafe @inline(__always)
    static func refill(_ bits: inout BitRegister<LeastSignificantFirst>, _ input: RawSpan) {
        assert(bits.nextByte >= 0 && bits.nextByte &+ 8 <= input.byteCount, "a refill past the fast loop's margin")
        // Unsafe: an unchecked 8-byte load. Safe: within the input by ``literalMargin``'s proof (checked in debug builds).
        let word = unsafe input.unsafeLoadUnaligned(fromUncheckedByteOffset: bits.nextByte, as: UInt64.self)
        bits.refill(with: UInt64(littleEndian: word))
    }

    /// The padded tail's size: the last input bytes (fewer than ``fastInput``) and zeros after them, at least
    /// ``fastInput`` + 16 (so the fast loop's guard holds until it's 16 bytes past the input's end), plus a refill's
    /// 8-byte load.
    static var tailBytes: Int { 128 }

    /// Input within which units are checked for overrunning the end: more than any unit needs.
    static var safeInput: Int { 16 }

    /// Decodes from bit `start` of `input` into `output` from `outputStart` until more input is needed, the
    /// output is full, or the stream ends. Bytes before `outputStart` are the latest output (history).
    ///
    /// With `inputIsFinal`, nothing follows `input`: running past its end is a truncated stream
    /// (``BytesError/insufficientData``), and the fast loop decodes the last commands from a zero-padded copy of the
    /// input's tail (``decodeTailFast(_:from:into:at:)``).
    mutating func run(
        _ input: RawSpan, from start: Int, into output: inout MutableRawSpan, at outputStart: Int, inputIsFinal: Bool = false
    ) throws(BytesError) -> (position: Int, end: Int, stop: Stop) {
        var bitPosition = start
        var end = outputStart
        let inputBits = input.byteCount &<< 3
        /// Whether the input's last commands go through the fast loop (until it fails once).
        var tailFast = inputIsFinal
        while true {
            switch stage {
            case .done:
                return (bitPosition, end, .finished)
            case .streamHeader:
                var bits = try BitBuffer(input, atBitPosition: bitPosition, bitOrder: .leastSignificantFirst)
                bits.refill()
                let windowBits: Int
                if bits.read(bitCount: 1) == 0 {
                    windowBits = 16
                } else {
                    let n = Int(bits.read(bitCount: 3))
                    if n != 0 {
                        windowBits = 17 &+ n
                    } else {
                        let m = Int(bits.read(bitCount: 3))
                        // Large windows: RFC 7932 calls the pattern invalid, but Google's large-window extension
                        // defines it, so the stream may be valid: `unsupported`, not corrupt.
                        guard m != 1 else { throw .unsupported }
                        windowBits = m == 0 ? 17 : 8 &+ m
                    }
                }
                guard bits.bitPosition <= inputBits else { return (bitPosition, end, .needsInput) }
                windowSize = (1 << windowBits) &- 16
                bitPosition = bits.bitPosition
                stage = .metablockHeader
            case .metablockHeader:
                guard try readMetablockHeader(input, at: &bitPosition) else { return (bitPosition, end, .needsInput) }
            case let .metadata(remaining):
                let byteOffset = bitPosition &>> 3
                let count = min(remaining, input.byteCount &- byteOffset)
                bitPosition &+= count &<< 3
                if count < remaining {
                    stage = .metadata(remaining: remaining &- count)
                    return (bitPosition, end, .needsInput)
                }
                stage = isLastMetablock ? .done : .metablockHeader
            case let .uncompressed(remaining):
                let byteOffset = bitPosition &>> 3
                let count = min(min(remaining, input.byteCount &- byteOffset), output.byteCount &- end)
                var writer = try AlignedBytesWriter(&output, atByteOffset: end)
                try writer.write(input.extracting(byteOffset..<(byteOffset &+ count)))
                bitPosition &+= count &<< 3
                end &+= count
                position &+= count
                guard count == remaining else {
                    stage = .uncompressed(remaining: remaining &- count)
                    return (bitPosition, end, end == output.byteCount ? .outputFull : .needsInput)
                }
                stage = .metablockHeader // An uncompressed meta-block is never the last.
            case .compressedHeader:
                guard try readCompressedHeader(input, at: &bitPosition) else { return (bitPosition, end, .needsInput) }
                stage = .commands
                phase = .start
            case .commands:
                var done = false
                if phase == .start && output.byteCount &- end >= Self.fastRoom {
                    if input.byteCount &- (bitPosition &>> 3) >= Self.fastInput {
                        let fast = try decodeCommandsFast(input, from: bitPosition, into: &output, at: end)
                        bitPosition = fast.position
                        end = fast.end
                        done = fast.metablockDone
                    } else if tailFast {
                        if let fast = try decodeTailFast(input, from: bitPosition, into: &output, at: end) {
                            bitPosition = fast.position
                            end = fast.end
                            done = fast.metablockDone
                        } else {
                            tailFast = false // The careful loop finds the error.
                        }
                    }
                }
                if !done {
                    let result = try decodeCommands(input, from: bitPosition, into: &output, at: end, tailFast: tailFast)
                    bitPosition = result.position
                    end = result.end
                    if result.stop == .fastAgain { continue }
                    guard result.metablockDone else { return (bitPosition, end, result.stop) }
                }
                if isLastMetablock {
                    // The rest of the last byte must be zeros.
                    if bitPosition & 7 != 0 {
                        var bits = try BitBuffer(input, atBitPosition: bitPosition, bitOrder: .leastSignificantFirst)
                        bits.refill()
                        guard bits.read(bitCount: 8 &- bitPosition & 7) == 0 else { throw .invalidValue }
                        guard bits.bitPosition <= inputBits else { return (bitPosition, end, .needsInput) }
                        bitPosition = bits.bitPosition
                    }
                    stage = .done
                } else {
                    stage = .metablockHeader
                }
            }
        }
    }

    // MARK: - Headers

    /// Reads a meta-block header up to its compressed part (or a metadata or uncompressed block's length),
    /// all or nothing.
    private mutating func readMetablockHeader(_ input: RawSpan, at bitPosition: inout Int) throws(BytesError) -> Bool {
        // Each read refills as it needs to, zeros past the end.
        var bits = try BitBuffer(input, atBitPosition: bitPosition, bitOrder: .leastSignificantFirst)
        let isLast = bits.read(Bool.self)
        if isLast && bits.read(Bool.self) {
            // ISLASTEMPTY: the stream ends, padded with zeros to a byte (bits present, if they aren't zeros).
            guard bits.alignToByteRequiringZeros() else { throw .invalidValue }
            guard !bits.isOverrun else { return false }
            bitPosition = bits.bitPosition
            stage = .done
            return true
        }
        // Fields are checked only once the header is known to be all there: past the end, zeros are read, and
        // a truncated header isn't an invalid one.
        var invalid = false
        let nibbles = bits.read(Int.self, as: Crumb.self)
        if nibbles == 3 {
            // Metadata: a reserved bit, the skip length's byte count, the length, then padding. Google's decoder
            // accepts metadata as the last meta-block, ending the stream after it, so this does too.
            invalid = bits.read(Bool.self)
            let byteCount = bits.read(Int.self, as: Crumb.self)
            var skip = 0
            for index in 0..<byteCount {
                let byte = bits.read(Int.self, as: Byte.self)
                if index == byteCount &- 1 && byteCount > 1 && byte == 0 { invalid = true }
                skip |= byte &<< (8 &* index)
            }
            if byteCount > 0 { skip &+= 1 }
            if !bits.alignToByteRequiringZeros() { invalid = true }
            guard !bits.isOverrun else { return false }
            guard !invalid else { throw .invalidValue }
            bitPosition = bits.bitPosition
            isLastMetablock = isLast
            stage = .metadata(remaining: skip)
            return true
        }
        let nibbleCount = 4 &+ nibbles
        var length = 0
        for index in 0..<nibbleCount {
            let nibble = bits.read(Int.self, as: Nibble.self)
            if index == nibbleCount &- 1 && nibbleCount > 4 && nibble == 0 { invalid = true }
            length |= nibble &<< (4 &* index)
        }
        length &+= 1
        // ISUNCOMPRESSED, only in a meta-block that isn't the last; its data starts at a byte, after zeros.
        let isUncompressed = !isLast && bits.read(Bool.self)
        if isUncompressed && !bits.alignToByteRequiringZeros() { invalid = true }
        guard !bits.isOverrun else { return false }
        guard !invalid else { throw .invalidValue }
        bitPosition = bits.bitPosition
        isLastMetablock = isLast
        metablockRemaining = length
        if isUncompressed {
            stage = .uncompressed(remaining: length)
        } else {
            stage = .compressedHeader
            headerPart = .blockTypes(0)
            codes.removeAll()
        }
        return true
    }

    /// The most bits a prefix code of `alphabetSize` symbols takes (RFC 7932, 3.4 and 3.5): a complex code's 2-bit
    /// HSKIP and up to 18 code-length code lengths of at most 4 bits, then at most 5 bits a symbol (the code-length
    /// code's longest code; a repeat code's 7 or 8 bits cover at least 3 symbols). A simple code takes at most 45.
    static func maximumPrefixCodeBits(alphabetSize: Int) -> Int { 2 &+ 18 &* 4 &+ 5 &* alphabetSize }

    /// The most bits a part of a compressed header (``HeaderPart``) takes: a command tree's code, 704 symbols, 3,594
    /// bits. The others: a category's block types (11 + codes of up to 258 and 26 symbols + 39 = 1,618), the distance
    /// parameters, context modes, and literal map's start (6 + 512 + 11 + 5 + a code of up to 272 symbols = 1,968), a
    /// context map entry (a 15-bit code and up to 16 run bits), a distance map's start (1,450), a literal tree (1,354),
    /// and a distance tree (up to 520 symbols: 2,674).
    static var maximumPartBits: Int { maximumPrefixCodeBits(alphabetSize: 704) }

    /// Reads a compressed meta-block's header: block types and counts, distance parameters, context modes and
    /// maps, and all its prefix codes.
    ///
    /// It reads a part at a time (``HeaderPart``), each whole: a part that runs past the input's end is read again from
    /// its start on the next call (the tables it built dropped), and the parts before it are kept. So input that
    /// arrives a byte at a time costs each part about its size squared, not the header's, and the most input a call
    /// needs at once is the largest part (``maximumPartBits``).
    ///
    /// - Returns: Whether the header is complete. `bitPosition` is after the last whole part (context map entries are
    ///   parts of their own) either way.
    private mutating func readCompressedHeader(_ input: RawSpan, at bitPosition: inout Int) throws(BytesError) -> Bool {
        var bits = try BitBuffer(input, atBitPosition: bitPosition, bitOrder: .leastSignificantFirst)
        while true {
            // The part's tables, built at the end of the arena, are dropped if it isn't all there.
            let mark = codes.mark
            let next: HeaderPart?
            switch headerPart {
            case let .blockTypes(category):
                bits.refill()
                let count = Self.readVariableLengthUInt8(&bits) &+ 1
                blocks.typeCounts[category] = count
                blocks.types[category] = 0
                blocks.previousTypes[category] = 1
                if count >= 2 {
                    blocks.typeTrees[category] = try codes.read(&bits, alphabetSize: count &+ 2)
                    blocks.countTrees[category] = try codes.read(&bits, alphabetSize: 26)
                    bits.refill()
                    blocks.lengths[category] = codes.readBlockCount(&bits, tree: Int(blocks.countTrees[category]))
                } else {
                    blocks.lengths[category] = singleTypeBlockLength
                }
                next = category < 2 ? .blockTypes(category &+ 1) : .literalMapStart
            case .literalMapStart:
                bits.refill()
                postfixBits = Int(bits.read(bitCount: 2))
                directCodes = Int(bits.read(bitCount: 4)) &<< postfixBits
                distanceAlphabetSize = 16 &+ directCodes &+ (48 &<< postfixBits)
                do {
                    var modes = Self.mutableRegion(workspace, Layout.contextModes, count: 256, as: UInt16.self)
                    for type in 0..<blocks.typeCounts[0] {
                        bits.refill()
                        modes[type] = UInt16(bits.read(bitCount: 2)) &<< 9
                    }
                }
                bits.refill()
                literalTreeCount = Self.readVariableLengthUInt8(&bits) &+ 1
                if try startContextMap(&bits, treeCount: literalTreeCount) {
                    next = .literalMap
                } else {
                    var map = Self.mutableRegion(workspace, Layout.literalMap, count: 64 &* 256, as: UInt8.self)
                    Self.clear(&map, count: 64 &* blocks.typeCounts[0])
                    next = .distanceMapStart
                }
            case .literalMap:
                var map = Self.mutableRegion(workspace, Layout.literalMap, count: 64 &* 256, as: UInt8.self)
                let complete = try Self.readContextMapEntries(
                    &bits, index: &mapIndex, size: 64 &* blocks.typeCounts[0], tree: mapTree, maximumRun: mapMaximumRun,
                    table: codes.table, into: &map, position: &bitPosition
                )
                guard complete else { return false }
                next = .literalMapEnd
            case .literalMapEnd:
                var map = Self.mutableRegion(workspace, Layout.literalMap, count: 64 &* 256, as: UInt8.self)
                guard Self.finishContextMap(&bits, size: 64 &* blocks.typeCounts[0], into: &map) else { return false }
                next = .distanceMapStart
            case .distanceMapStart:
                bits.refill()
                distanceTreeCount = Self.readVariableLengthUInt8(&bits) &+ 1
                if try startContextMap(&bits, treeCount: distanceTreeCount) {
                    next = .distanceMap
                } else {
                    var map = Self.mutableRegion(workspace, Layout.distanceMap, count: 4 &* 256, as: UInt8.self)
                    Self.clear(&map, count: 4 &* blocks.typeCounts[2])
                    next = .literalTrees(0)
                }
            case .distanceMap:
                var map = Self.mutableRegion(workspace, Layout.distanceMap, count: 4 &* 256, as: UInt8.self)
                let complete = try Self.readContextMapEntries(
                    &bits, index: &mapIndex, size: 4 &* blocks.typeCounts[2], tree: mapTree, maximumRun: mapMaximumRun,
                    table: codes.table, into: &map, position: &bitPosition
                )
                guard complete else { return false }
                next = .distanceMapEnd
            case .distanceMapEnd:
                var map = Self.mutableRegion(workspace, Layout.distanceMap, count: 4 &* 256, as: UInt8.self)
                guard Self.finishContextMap(&bits, size: 4 &* blocks.typeCounts[2], into: &map) else { return false }
                next = .literalTrees(0)
            case let .literalTrees(tree):
                let offset = try codes.read(&bits, alphabetSize: 256)
                var trees = Self.mutableRegion(workspace, Layout.literalTrees, count: 256, as: Int32.self)
                trees[tree] = offset
                if tree &+ 1 < literalTreeCount {
                    next = .literalTrees(tree &+ 1)
                } else {
                    // Each literal block type whose contexts all use one tree (recomputed if this part is read again).
                    let map = Self.region(workspace, Layout.literalMap, count: 64 &* 256, as: UInt8.self)
                    var trivial = Self.mutableRegion(workspace, Layout.trivialTrees, count: 256, as: Int32.self)
                    for type in 0..<blocks.typeCounts[0] {
                        trivial[type] = Self.isTrivial(map, type: type) ? trees[Int(map[type &<< 6])] : -1
                    }
                    next = .commandTrees(0)
                }
            case let .commandTrees(tree):
                // Unsafe: the command table's address. Safe: in the workspace, which outlives the call; `init` wrote it.
                let offset = try unsafe codes.read(&bits, alphabetSize: 704, followers: .commands(fastTables.commandTable))
                var trees = Self.mutableRegion(workspace, Layout.commandTrees, count: 256, as: Int32.self)
                trees[tree] = offset
                next = tree &+ 1 < blocks.typeCounts[1] ? .commandTrees(tree &+ 1) : .distanceTrees(0)
            case let .distanceTrees(tree):
                let offset = try codes.read(
                    &bits, alphabetSize: distanceAlphabetSize, followers: .distances(directCodes: directCodes, postfixBits: postfixBits)
                )
                var trees = Self.mutableRegion(workspace, Layout.distanceTrees, count: 256, as: Int32.self)
                trees[tree] = offset
                next = tree &+ 1 < distanceTreeCount ? .distanceTrees(tree &+ 1) : nil
            }
            guard !bits.isOverrun else {
                codes.removeAll(after: mark)
                return false
            }
            bitPosition = bits.bitPosition
            guard let next else {
                addContextTrees()
                return true
            }
            headerPart = next
        }
    }

    /// The fast loop's way from a context to its tree in one load, not two that wait for each other (the context maps', then
    /// the trees'): each literal waits for the one before it through this. A tree's offset for each context of each block
    /// type, in the arena after the meta-block's codes. Literal block types of one tree have no use for theirs, which aren't
    /// written.
    private mutating func addContextTrees() {
        let types = blocks.typeCounts[0], distanceTypes = blocks.typeCounts[2]
        let literalMap = Self.region(workspace, Layout.literalMap, count: 64 &* 256, as: UInt8.self)
        let literalTrees = Self.region(workspace, Layout.literalTrees, count: 256, as: Int32.self)
        let trivialTrees = Self.region(workspace, Layout.trivialTrees, count: 256, as: Int32.self)
        literalContextTrees = codes.append(count: 64 &* types) { entries in
            for type in 0..<types where trivialTrees[type] < 0 {
                for context in (type &<< 6)..<((type &+ 1) &<< 6) {
                    entries[context] = UInt32(bitPattern: literalTrees[Int(literalMap[context])])
                }
            }
        }
        let distanceMap = Self.region(workspace, Layout.distanceMap, count: 4 &* 256, as: UInt8.self)
        let distanceTrees = Self.region(workspace, Layout.distanceTrees, count: 256, as: Int32.self)
        distanceContextTrees = codes.append(count: 4 &* distanceTypes) { entries in
            for context in 0..<(4 &* distanceTypes) {
                entries[context] = UInt32(bitPattern: distanceTrees[Int(distanceMap[context])])
            }
        }
    }

    /// RFC 7932's VarLenUint8: 0, or 1 through 255 in a prefix of 3 bits and up to 7 more. 11 bits buffered.
    private static func readVariableLengthUInt8(_ bits: inout BitBuffer) -> Int {
        guard bits.read(bitCount: 1) == 1 else { return 0 }
        let n = Int(bits.read(bitCount: 3))
        return n == 0 ? 1 : (1 &<< n) &+ Int(bits.read(bitCount: n))
    }

    /// Zeros a context map's first `count` entries: the map of a single tree, which isn't sent.
    private static func clear(_ map: inout MutableSpan<UInt8>, count: Int) {
        // Unsafe: a fill through the span's memory. Safe: `count` is at most its size, checked.
        precondition(count <= map.count)
        map.withUnsafeMutableBufferPointer { buffer in
            unsafe buffer.baseAddress?.initialize(repeating: 0, count: count)
        }
    }

    /// Whether literal block type `type`'s 64 contexts all map to one tree: 16 bytes at a time, compared with the
    /// first entry splatted.
    @inline(__always)
    private static func isTrivial(_ map: Span<UInt8>, type: Int) -> Bool {
        let bytes = map.bytes.extracting((type &<< 6)..<((type &<< 6) &+ 64))
        let first = SIMD16<UInt8>(repeating: bytes.byte(at: 0))
        var differences = SIMD16<UInt8>()
        var offset = 0
        while offset < 64 {
            // SE-0525's checked load: the same instructions as the `unsafeLoadUnaligned` it replaced (an `ldp q` pair per
            // 32 bytes, the range checked once before the loop).
            differences |= bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ first
            offset &+= 16
        }
        return differences.max() == 0
    }

    /// Starts a context map (RFC 7932, 7.3) of `treeCount` trees: reads its longest zero-run code and its prefix
    /// code, kept for its entries (``mapMaximumRun``, ``mapTree``). With one tree, the map is all zeros and isn't sent.
    ///
    /// - Returns: Whether the map has entries to read.
    private mutating func startContextMap(_ bits: inout BitBuffer, treeCount: Int) throws(BytesError) -> Bool {
        guard treeCount >= 2 else { return false }
        bits.refill()
        mapMaximumRun = bits.read(bitCount: 1) == 1 ? Int(bits.read(bitCount: 4)) &+ 1 : 0
        mapTree = try Int(codes.read(&bits, alphabetSize: treeCount &+ mapMaximumRun))
        mapIndex = 0
        return true
    }

    /// Reads a context map's entries from `index` to `size`, each a part of its own: run-length coded zeros and tree
    /// indices in the code at `tree` (in `table`).
    ///
    /// - Returns: Whether all of them were read. Either way `index` and `position` are after the last whole entry: an
    ///   entry that runs past the input's end is read again on the next call.
    private static func readContextMapEntries(
        _ bits: inout BitBuffer, index: inout Int, size: Int, tree: Int, maximumRun: Int, table: Span<UInt32>,
        into map: inout MutableSpan<UInt8>, position: inout Int
    ) throws(BytesError) -> Bool {
        var current = index
        var committed = position
        while current < size {
            bits.refill()
            let symbol = BrotliPrefixCodes.decode(&bits, table: table, tree: tree)
            var end = current &+ 1
            if symbol == 0 {
                map[current] = 0
            } else if symbol <= maximumRun {
                let run = (1 &<< symbol) &+ Int(bits.read(bitCount: symbol))
                guard current &+ run <= size else {
                    if bits.isOverrun { break } // Truncated: read again with more input.
                    throw .invalidValue
                }
                for offset in current..<(current &+ run) {
                    map[offset] = 0
                }
                end = current &+ run
            } else {
                map[current] = UInt8(truncatingIfNeeded: symbol &- maximumRun)
            }
            if bits.isOverrun { break }
            current = end
            committed = bits.bitPosition
        }
        index = current
        position = committed
        return current == size
    }

    /// Reads a context map's move-to-front bit, and undoes the transform if it's set.
    ///
    /// - Returns: Whether the bit was in the input (the map is unchanged if not).
    private static func finishContextMap(_ bits: inout BitBuffer, size: Int, into map: inout MutableSpan<UInt8>) -> Bool {
        bits.refill()
        let isTransformed = bits.read(bitCount: 1) == 1
        guard !bits.isOverrun else { return false }
        if isTransformed {
            MoveToFront.inverse(&map, count: size)
        }
        return true
    }

    // MARK: - Commands

    /// Decodes the meta-block's commands into `output` from `outputStart`.
    ///
    /// Works in units, each finished or not started: a block switch, a command's insert-and-copy code and
    /// lengths, a literal, a distance, a piece of a copy. While 16 bytes of input remain no unit can run past
    /// the end; within them, each unit is checked afterwards and abandoned (its state untouched) if it did.
    ///
    /// With `tailFast` (a final input), it goes back to the fast loop at each command start after its first unit,
    /// with room for it: ``decodeTailFast(_:from:into:at:)`` decodes the input's last commands.
    ///
    /// - Returns: The bit position, output end, whether the meta-block is complete, and otherwise why it
    ///   stopped.
    private mutating func decodeCommands(
        _ input: RawSpan, from start: Int, into output: inout MutableRawSpan, at outputStart: Int, tailFast: Bool
    ) throws(BytesError) -> (position: Int, end: Int, metablockDone: Bool, stop: Stop) {
        var bits = try BitBuffer(input, atBitPosition: start, bitOrder: .leastSignificantFirst)
        var writer = try AlignedBytesWriter(&output, atByteOffset: outputStart)
        let inputBits = input.byteCount &<< 3
        let safeBits = Self.safeInput &<< 3
        /// The stream position of `output[0]`.
        let origin = position &- outputStart
        let lookupTable = brotliContextLookup // A local to borrow from: a global's span can't outlive the access.
        let lookup = lookupTable.span
        // Unsafe (the six): spans over the workspace's tables, as in `decodeCommandsFast`. Safe: the same.
        let tables = unsafe fastTables
        let literalMap = unsafe Span(_unsafeStart: tables.literalMap, count: 64 &* 256)
        let distanceMap = unsafe Span(_unsafeStart: tables.distanceMap, count: 4 &* 256)
        let modes = unsafe Span(_unsafeStart: tables.contextModes, count: 256)
        let literalTrees = unsafe Span(_unsafeStart: tables.literalTrees, count: 256)
        let commandTrees = unsafe Span(_unsafeStart: tables.commandTrees, count: 256)
        let distanceTrees = unsafe Span(_unsafeStart: tables.distanceTrees, count: 256)
        var stop = Stop.needsInput
        var done = false

        // The literal context's previous two bytes.
        var p1: UInt8 = 0
        var p2: UInt8 = 0
        let written = writer.byteCount
        if written >= 1 { p1 = writer.writtenBytes.byte(at: written &- 1) }
        if written >= 2 { p2 = writer.writtenBytes.byte(at: written &- 2) }

        units: while true {
            let unitStart = bits.bitPosition
            let checked = inputBits &- unitStart < safeBits
            switch phase {
            case .start:
                if metablockRemaining == 0 {
                    done = true
                    break units
                }
                // Room again (well past the fast loop's thresholds, so the two don't alternate): back to it.
                if inputBits &- unitStart >= 2 &* Self.fastInput &* 8 && writer.remainingByteCount >= 4096
                    || tailFast && unitStart != start && writer.remainingByteCount >= Self.fastRoom {
                    stop = .fastAgain
                    break units
                }
                bits.refill()
                if blocks.lengths[1] == 0 {
                    // A block switch is a unit of its own.
                    let saved = blocks
                    let used = try blocks.switchBlock(bits.bits, category: 1, table: codes.table)
                    bits.consume(bitCount: used)
                    if checked && bits.bitPosition > inputBits {
                        blocks = saved
                        bits = try BitBuffer(input, atBitPosition: unitStart, bitOrder: .leastSignificantFirst)
                        break units
                    }
                    continue
                }
                // (Without the distance context its entry has over it.)
                let symbol = codes.decode(&bits, tree: Int(commandTrees[blocks.types[1]])) & 0x3FF
                let cell = symbol &>> 6
                let insertCode = Int(Brotli.cellInsertCodes[cell]) &+ (symbol &>> 3 & 7)
                let copyCode = Int(Brotli.cellCopyCodes[cell]) &+ (symbol & 7)
                bits.refill()
                let insert = Int(Brotli.insertBases[insertCode]) &+ Int(bits.read(bitCount: Int(Brotli.insertExtraBits[insertCode])))
                bits.refill()
                let copy = Int(Brotli.copyBases[copyCode]) &+ Int(bits.read(bitCount: Int(Brotli.copyExtraBits[copyCode])))
                if checked && bits.bitPosition > inputBits {
                    bits = try BitBuffer(input, atBitPosition: unitStart, bitOrder: .leastSignificantFirst)
                    break units
                }
                blocks.lengths[1] &-= 1
                insertRemaining = insert
                copyLength = copy
                implicitDistance = cell < 2
                phase = .literals
            case .literals:
                if insertRemaining == 0 {
                    if metablockRemaining == 0 {
                        // The meta-block ended with the literals: the copy is ignored.
                        phase = .start
                        done = true
                        break units
                    }
                    phase = .distance
                    continue
                }
                guard metablockRemaining > 0 else { throw .invalidValue } // Literals past the meta-block's end.
                guard writer.remainingByteCount >= 1 else {
                    stop = .outputFull
                    break units
                }
                bits.refill()
                if blocks.lengths[0] == 0 {
                    let saved = blocks
                    let used = try blocks.switchBlock(bits.bits, category: 0, table: codes.table)
                    bits.consume(bitCount: used)
                    if checked && bits.bitPosition > inputBits {
                        blocks = saved
                        bits = try BitBuffer(input, atBitPosition: unitStart, bitOrder: .leastSignificantFirst)
                        break units
                    }
                    continue
                }
                // Literals: as many as the run, the meta-block, the block, the output, and (when checked) one at a
                // time allow, without leaving the loop.
                let type = blocks.types[0]
                let mode = Int(modes[type])
                let mapBase = type &<< 6
                // Pairwise `min`: with three or more arguments it's variadic, and allocated an array per call.
                let count = checked ? 1 : min(min(insertRemaining, metablockRemaining), min(blocks.lengths[0], writer.remainingByteCount))
                var decoded = 0
                while decoded < count {
                    if !checked && inputBits &- bits.bitPosition < safeBits { break }
                    let literalStart = bits.bitPosition
                    bits.refill()
                    let context = Int(lookup[mode | Int(p1)] | lookup[mode | 256 | Int(p2)])
                    let tree = Int(literalTrees[Int(literalMap[mapBase | context])])
                    let literal = UInt8(truncatingIfNeeded: codes.decode(&bits, tree: tree))
                    if checked && bits.bitPosition > inputBits {
                        bits = try BitBuffer(input, atBitPosition: literalStart, bitOrder: .leastSignificantFirst)
                        break
                    }
                    try writer.write(Byte(truncatingIfNeeded: literal))
                    p2 = p1
                    p1 = literal
                    decoded &+= 1
                }
                insertRemaining &-= decoded
                metablockRemaining &-= decoded
                blocks.lengths[0] &-= decoded
                if checked && decoded == 0 { break units }
            case .distance:
                if implicitDistance {
                    copyDistance = distances[(distanceIndex &- 1) & 3]
                } else {
                    bits.refill()
                    if blocks.lengths[2] == 0 {
                        let saved = blocks
                        let used = try blocks.switchBlock(bits.bits, category: 2, table: codes.table)
                        bits.consume(bitCount: used)
                        if checked && bits.bitPosition > inputBits {
                            blocks = saved
                            bits = try BitBuffer(input, atBitPosition: unitStart, bitOrder: .leastSignificantFirst)
                            break units
                        }
                        continue
                    }
                    let context = min(copyLength, 5) &- 2
                    let tree = Int(distanceTrees[Int(distanceMap[blocks.types[2] &<< 2 | context])])
                    let code = codes.decode(&bits, tree: tree)
                    bits.refill()
                    var distance: Int
                    if code < 16 {
                        distance = specialDistance(code)
                    } else if code < 16 &+ directCodes {
                        distance = code &- 15
                    } else {
                        let value = code &- directCodes &- 16
                        let extraBits = 1 &+ (value &>> (postfixBits &+ 1))
                        let high = value &>> postfixBits
                        let low = value & ((1 &<< postfixBits) &- 1)
                        let offset = ((2 &+ (high & 1)) &<< extraBits) &- 4
                        distance = ((offset &+ Int(bits.read(bitCount: extraBits))) &<< postfixBits) &+ low &+ directCodes &+ 1
                    }
                    if checked && bits.bitPosition > inputBits {
                        bits = try BitBuffer(input, atBitPosition: unitStart, bitOrder: .leastSignificantFirst)
                        break units
                    }
                    guard distance > 0 else { throw .invalidValue }
                    blocks.lengths[2] &-= 1
                    // Distance code 0 and dictionary references leave the last distances as they are.
                    if code != 0 && distance <= min(windowSize, origin &+ writer.byteCount) {
                        distances[distanceIndex & 3] = distance
                        distanceIndex &+= 1
                    }
                    copyDistance = distance
                }
                copyRemaining = copyLength
                phase = .copy
            case .copy:
                let maximum = min(windowSize, origin &+ writer.byteCount)
                if copyDistance > maximum {
                    // A static dictionary word, transformed: all at once.
                    guard let count = try Self.writeDictionaryWord(
                        length: copyLength, id: copyDistance &- maximum &- 1, limit: metablockRemaining,
                        to: &writer, p1: &p1, p2: &p2
                    ) else {
                        stop = .outputFull
                        break units
                    }
                    metablockRemaining &-= count
                    phase = .start
                    continue
                }
                guard copyRemaining <= metablockRemaining else { throw .invalidValue }
                let room = writer.remainingByteCount
                guard room > 0 else {
                    stop = .outputFull
                    break units
                }
                let count = min(copyRemaining, room)
                if room >= count &+ AlignedBytesWriter.copyOverrun {
                    try writer.copy(fromDistance: copyDistance, count: count, allowingOverrun: true)
                } else {
                    try writer.copy(fromDistance: copyDistance, count: count)
                }
                copyRemaining &-= count
                metablockRemaining &-= count
                let output = writer.writtenBytes
                p1 = output.byte(at: output.byteCount &- 1)
                p2 = output.byte(at: output.byteCount &- 2)
                if copyRemaining == 0 { phase = .start }
            }
        }
        position = origin &+ writer.byteCount
        return (bits.bitPosition, writer.byteCount, done, stop)
    }

    /// The fast loop over the last of a final input (fewer than ``fastInput`` bytes from `start`'s byte), copied into
    /// the workspace's tail with zeros after it: small streams were mostly decoded by the careful loop, 15% of a
    /// 1.6 KB stream's time (RESULTS.md, 2026-12-20).
    ///
    /// Zeros past the input's end decode as some symbols, so the fast loop's result counts only if it stopped
    /// within the input. Past it, the stream is truncated (the input is final). If it throws, nothing it read is
    /// kept (the fast loop writes its state back only when it returns), and the careful loop decodes the same
    /// commands from the real input, finding the error there (or the truncation): `nil`.
    ///
    /// - Returns: As ``decodeCommandsFast(_:from:into:at:)``, or `nil` for the careful loop to decode.
    /// - Throws: ``BytesError/insufficientData`` if the commands run past the input's end.
    private mutating func decodeTailFast(
        _ input: RawSpan, from start: Int, into output: inout MutableRawSpan, at outputStart: Int
    ) throws(BytesError) -> (position: Int, end: Int, metablockDone: Bool)? {
        let first = start &>> 3
        let count = input.byteCount &- first
        precondition(count >= 0 && count < Self.fastInput && Self.tailBytes >= Self.fastInput &+ 16 &+ 8)
        do {
            var tail = Self.mutableRegion(workspace, Layout.tail, count: Self.tailBytes, as: UInt8.self)
            var index = 0
            while index < count {
                tail[index] = input.byte(at: first &+ index)
                index &+= 1
            }
            while index < Self.tailBytes {
                tail[index] = 0
                index &+= 1
            }
        }
        // Unsafe: a span over the workspace's tail, not borrowing `self` (the fast loop is a mutating call). Safe: the
        // workspace lives as long as `self`, and nothing writes the tail until this call returns.
        let padded = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(workspace.pointer(Layout.tail)), byteCount: Self.tailBytes)
        let fast: (position: Int, end: Int, metablockDone: Bool)
        do throws(BytesError) {
            fast = try decodeCommandsFast(padded, from: start &- (first &<< 3), into: &output, at: outputStart)
        } catch {
            return nil
        }
        let position = fast.position &+ (first &<< 3)
        guard position <= input.byteCount &<< 3 else { throw .insufficientData }
        return (position, fast.end, fast.metablockDone)
    }

    /// Decodes whole commands while the input and output have room, with no checks for their ends: Google's
    /// fast path. At least ``fastInput`` bytes of input at each command's start cover its lengths; its
    /// literals are decoded only as far as the input certainly reaches (15 bits each, keeping ``literalMargin`` for the
    /// distance); copies only with room for them and the copy's overrun. Otherwise it saves the command's
    /// state and returns, for the careful loop to finish.
    ///
    /// Written for the register allocator: the bit buffer, output position, block state, and last distances
    /// are locals, written back once at the end, and neither the bit buffer nor the output is passed to a
    /// call (a call taking either `inout` keeps it in memory for the whole loop). Table indices are masked
    /// to their tables' sizes, which the preconditions state, so their bounds checks fold away. The literal
    /// context's last two bytes are loaded from the output at each literal run's start rather than tracked
    /// through copies and dictionary words.
    ///
    /// - Returns: The bit position, the output end, and whether the meta-block is complete.
    private mutating func decodeCommandsFast(
        _ input: RawSpan, from start: Int, into output: inout MutableRawSpan, at outputStart: Int
    ) throws(BytesError) -> (position: Int, end: Int, metablockDone: Bool) {
        precondition(start >= 0 && input.byteCount &- start &>> 3 >= Self.fastInput)
        // Unsafe (every refill below): unchecked loads. Safe: ``literalMargin``'s proof, whose first step is this
        // precondition and the guard at each command's start.
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: start &>> 3)
        unsafe Self.refill(&bits, input)
        bits.consume(bitCount: start & 7)
        let inputBits = input.byteCount &<< 3
        let origin = position &- outputStart
        let lookupTable = brotliContextLookup // A local to borrow from: a global's span can't outlive the access.
        let lookup = lookupTable.span
        // Unsafe (the four): spans over the workspace's tables from their stored addresses (``fastTables``). Safe: each
        // address holds the count given, in the workspace, which outlives this call; nothing writes the tables during it.
        let tables = unsafe fastTables
        let modes = unsafe Span(_unsafeStart: tables.contextModes, count: 256)
        let trivialTrees = unsafe Span(_unsafeStart: tables.trivialTrees, count: 256)
        let commandTrees = unsafe Span(_unsafeStart: tables.commandTrees, count: 256)
        let commands = unsafe Span(_unsafeStart: tables.commandTable, count: 704)
        let table = codes.table
        // The arena's address, once per call, for unchecked symbol decodes: `BrotliPrefixCodes.decode(_:arena:limit:tree:)`
        // states the invariant every tree below satisfies, asserted at each in debug builds.
        let arena = unsafe codes.arenaBase
        let limit = codes.mark
        // Unsafe (the two): the trees by context, in the arena, ``addContextTrees()``'s: 64 for each literal block type, 4 for each
        // distance block type.
        let literalContextTrees = unsafe arena + literalContextTrees
        let distanceContextTrees = unsafe arena + distanceContextTrees
        precondition(commands.count == 704 && lookup.count == 2048 && modes.count == 256 && trivialTrees.count == 256
            && commandTrees.count == 256)
        var blocks = blocks
        var left = metablockRemaining
        var distances = distances
        var distanceIndex = distanceIndex
        let windowSize = windowSize
        let directCodes = directCodes
        let postfixBits = postfixBits
        var end = outputStart
        var suspended = false

        commands: while left > 0 {
            guard inputBits &- bits.bitPosition >= Self.fastInput &* 8, output.byteCount &- end >= Self.fastRoom else { break }
            unsafe Self.refill(&bits, input)
            if blocks.lengths[1] == 0 {
                let used = try blocks.switchBlock(bits.bits, category: 1, table: table)
                bits.consume(bitCount: used)
                unsafe Self.refill(&bits, input)
            }
            assert(blocks.types[1] < blocks.typeCounts[1])
            // Unsafe: an unchecked decode. Safe: a command block type's tree (the invariant).
            let command = unsafe BrotliPrefixCodes.entry(
                bits.bits, arena: arena, limit: limit, tree: Int(UInt32(bitPattern: commandTrees[blocks.types[1] & 0xFF]))
            )
            // The code, the insert's extra bits, and the copy's: at most 15 + 24 + 24, all in the register, whose 64 bits are the
            // stream's after a refill, though it counts only 56 to 63 of them.
            let extra = bits.bits &>> UInt64(truncatingIfNeeded: command)
            let used = Int(command &>> 24)
            if likely(used <= 56) {
                bits.consume(bitCount: used)
            } else {
                // Past what it counts, perhaps: read again from where they end (a load no farther than a refill's there).
                let position = bits.bitPosition &+ used
                bits = BitRegister(byteOffset: position &>> 3)
                unsafe Self.refill(&bits, input)
                bits.consume(bitCount: position & 7)
            }
            let entry = commands[Int(command &>> 8 & 0x3FF)]
            let insertBits = entry &>> 32 & 0xFF
            let insert = Int(truncatingIfNeeded: entry & 0xFFFF) &+ Int(truncatingIfNeeded: extra & ((1 &<< insertBits) &- 1))
            let copyBits = entry &>> 40 & 0xFF
            let copy = Int(truncatingIfNeeded: entry &>> 16 & 0xFFFF) &+ Int(truncatingIfNeeded: extra &>> insertBits & ((1 &<< copyBits) &- 1))
            blocks.lengths[1] &-= 1
            let implicit = entry &>> 48 != 0
            guard insert <= left else { throw .invalidValue } // Literals past the meta-block's end.

            // Literals, a block's run at a time.
            var remaining = insert
            while remaining > 0 {
                unsafe Self.refill(&bits, input)
                if blocks.lengths[0] == 0 {
                    let used = try blocks.switchBlock(bits.bits, category: 0, table: table)
                    bits.consume(bitCount: used)
                    unsafe Self.refill(&bits, input)
                }
                // As many literals of 15 bits as end by the margin: 17/256 is just under a 15th, without a division.
                let safe = ((inputBits &- bits.bitPosition &- Self.literalMargin) &* 17) &>> 8
                let count = min(min(remaining, blocks.lengths[0]), min(output.byteCount &- end, safe))
                guard count > 0 else {
                    // Near an end: the careful loop finishes the command.
                    insertRemaining = remaining
                    copyLength = copy
                    implicitDistance = implicit
                    phase = .literals
                    suspended = true
                    break commands
                }
                let type = blocks.types[0] & 0xFF
                let trivial = trivialTrees[type]
                var index = end
                let runEnd = end &+ count
                // Three literals a refill, 15 bits each of the 56 or more buffered, and a way out after each: a run's length
                // is mispredicted once. (Groups of three and then the rest one at a time were two loops' ends to mispredict.)
                if trivial >= 0 {
                    // The block type uses one tree whatever the context (Google's "trivial literal context"):
                    // no context to compute, so successive literals don't wait on each other.
                    let tree = Int(trivial)
                    assert(type < blocks.typeCounts[0])
                    while true {
                        // Unsafe (the refill, and each literal's decode and store): unchecked. Safe: a literal block type's single
                        // tree, computed from its map entries, which are below the tree count (the invariant); `count` is at
                        // least 1 and at most the room after `end`, checked above, and `index` stays below `runEnd`.
                        unsafe Self.refill(&bits, input)
                        unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                        unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                        unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                    }
                } else {
                    let mode = Int(modes[type]) & 0x600
                    let first = lookup.extracting(mode..<(mode &+ 256)), second = lookup.extracting((mode | 256)..<((mode | 256) &+ 256))
                    assert(type < blocks.typeCounts[0])
                    // Unsafe: the block type's 64 contexts' trees. Safe: it's below the type count, and has more than one tree, so
                    // they were written.
                    let trees = unsafe literalContextTrees + type &<< 6
                    var p1: UInt8 = 0
                    var p2: UInt8 = 0
                    do {
                        let history = output.bytes
                        if end >= 1 { p1 = history.byte(at: end &- 1) }
                        if end >= 2 { p2 = history.byte(at: end &- 2) }
                    }
                    while true {
                        // Unsafe (the refill, and each literal's tree, decode, and store): unchecked. Safe: a context is below 64,
                        // as the lookup table's values are (`& 0x3F` says it again), its tree a literal tree a map entry below the
                        // tree count names (the invariant); the stores as above.
                        unsafe Self.refill(&bits, input)
                        var tree = unsafe Int(trees[Int(first[Int(p1)] | second[Int(p2)]) & 0x3F])
                        p2 = unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                        tree = unsafe Int(trees[Int(first[Int(p2)] | second[Int(p1)]) & 0x3F])
                        p1 = unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                        tree = unsafe Int(trees[Int(first[Int(p1)] | second[Int(p2)]) & 0x3F])
                        let third = unsafe Self.literal(&bits, arena: arena, limit: limit, tree: tree, into: &output, at: index)
                        index &+= 1
                        if index == runEnd { break }
                        p2 = p1
                        p1 = third
                    }
                }
                end &+= count
                remaining &-= count
                left &-= count
                blocks.lengths[0] &-= count
            }
            if left == 0 { break } // The copy is ignored at the meta-block's end.

            // How far back the output goes, up to the window.
            let maximum = min(windowSize, origin &+ end)

            // The distance.
            let distance: Int
            if implicit {
                distance = distances[(distanceIndex &- 1) & 3]
            } else {
                unsafe Self.refill(&bits, input)
                if blocks.lengths[2] == 0 {
                    let used = try blocks.switchBlock(bits.bits, category: 2, table: table)
                    bits.consume(bitCount: used)
                    unsafe Self.refill(&bits, input)
                }
                // The context is the copy's length, 2, 3, 4, or more, which the command's entry has.
                let context = Int(command &>> 18 & 3)
                assert(blocks.types[2] < blocks.typeCounts[2] && context == min(copy, 5) &- 2)
                // Unsafe: an unchecked load. Safe: one of the block type's 4 (its type is below the type count).
                let tree = unsafe Int(distanceContextTrees[blocks.types[2] &<< 2 | context])
                // Unsafe: an unchecked decode. Safe: a distance tree a map entry below the tree count names, of a block
                // type below the type count (the invariant).
                let entry = unsafe BrotliPrefixCodes.entry(bits.bits, arena: arena, limit: limit, tree: tree)
                let code = BrotliPrefixCodes.symbol(entry)
                // Its extra bits come from the same refill (39 bits at most): ``literalMargin`` allows no other here.
                let extra = bits.bits &>> UInt64(truncatingIfNeeded: entry)
                bits.consume(bitCount: Int(entry &>> 24))
                if code < 16 {
                    distance = Self.specialDistance(code, distances, distanceIndex)
                } else if unlikely(code < 16 &+ directCodes) {
                    distance = code &- 15
                } else {
                    let value = code &- directCodes &- 16
                    let extraBits = 1 &+ (value &>> (postfixBits &+ 1))
                    let high = value &>> postfixBits
                    let low = value & ((1 &<< postfixBits) &- 1)
                    let offset = ((2 &+ (high & 1)) &<< extraBits) &- 4
                    distance = ((offset &+ Int(truncatingIfNeeded: extra & ((1 &<< UInt64(extraBits)) &- 1))) &<< postfixBits) &+ low &+ directCodes &+ 1
                }
                guard distance > 0 else { throw .invalidValue }
                blocks.lengths[2] &-= 1
                if code != 0 && distance <= maximum {
                    distances[distanceIndex & 3] = distance
                    distanceIndex &+= 1
                }
            }

            // The copy.
            if unlikely(distance > maximum) {
                var word = InlineArray<48, UInt8>(repeating: 0)
                let count = try Self.dictionaryWord(length: copy, id: distance &- maximum &- 1, into: &word)
                guard count <= left else { throw .invalidValue }
                guard output.byteCount &- end >= count else {
                    copyLength = copy
                    copyDistance = distance
                    copyRemaining = copy
                    phase = .copy
                    suspended = true
                    break commands
                }
                var index = 0
                while index < count {
                    output.storeBytes(of: word[index], toByteOffset: end &+ index, as: UInt8.self)
                    index &+= 1
                }
                end &+= count
                left &-= count
                continue
            }
            guard copy <= left else { throw .invalidValue }
            guard output.byteCount &- end >= copy &+ AlignedBytesWriter.copyOverrun else {
                copyLength = copy
                copyDistance = distance
                copyRemaining = copy
                phase = .copy
                suspended = true
                break commands
            }
            // `AlignedBytesWriter.copy(fromDistance:count:allowingOverrun:)`, without its checks of what's checked above: the
            // room for the copy and its overrun, a positive distance.
            guard distance <= end else { throw .invalidValue } // Before the buffer (the history a caller kept).
            if likely(distance >= 16) {
                // Unsafe: 16-byte moves within `output`. Safe: from `distance` before `end` on, each loading what's before the
                // place it stores to; the last ends less than 32 bytes, the overrun, past the copy, whose room was checked.
                output.withUnsafeMutableBytes { buffer in
                    let target = unsafe buffer.baseAddress.unsafelyUnwrapped + end
                    let source = unsafe target - distance
                    var index = 0
                    repeat {
                        unsafe LZCopy.copy16(target + index, source + index)
                        unsafe LZCopy.copy16(target + (index &+ 16), source + (index &+ 16))
                        index &+= 32
                    } while index < copy
                }
            } else if likely(end >= 16) {
                // Unsafe: unchecked. Safe: a distance of 1 to 15, 16 bytes before `end`, and the room for the copy's overrun.
                unsafe AlignedBytesWriter.copyShortMatch(distance: distance, count: copy, in: &output, at: end)
            } else {
                var writer = try AlignedBytesWriter(&output, atByteOffset: end)
                try writer.copy(fromDistance: distance, count: copy, allowingOverrun: false)
            }
            end &+= copy
            left &-= copy
        }
        if !suspended { phase = .start }
        self.blocks = blocks
        metablockRemaining = left
        self.distances = distances
        self.distanceIndex = distanceIndex
        position = origin &+ end
        return (bits.bitPosition, end, !suspended && left == 0)
    }

    /// Decodes a literal with the tree at `tree` and stores it at `offset`: unchecked, the fast loop's.
    @unsafe @inline(__always) @discardableResult
    private static func literal(
        _ bits: inout BitRegister<LeastSignificantFirst>, arena: UnsafePointer<UInt32>, limit: Int, tree: Int, into output: inout MutableRawSpan, at offset: Int
    ) -> UInt8 {
        // Unsafe: an unchecked decode and store. Safe: the caller's: a literal tree, 15 bits buffered, and `offset` within `output`.
        let literal = UInt8(truncatingIfNeeded: unsafe BrotliPrefixCodes.decode(&bits, arena: arena, limit: limit, tree: tree))
        unsafe output.storeBytes(of: literal, toUncheckedByteOffset: offset, as: UInt8.self)
        return literal
    }

    /// Static dictionary word `id` of `length` bytes, transformed, into `word`. Out of line: rare on most
    /// data, and large.
    ///
    /// - Returns: The transformed word's length.
    /// - Throws: ``BytesError/invalidValue`` for a length without words or a transform past the last.
    @inline(never)
    private static func dictionaryWord(length: Int, id: Int, into word: inout InlineArray<48, UInt8>) throws(BytesError) -> Int {
        guard length >= 4 && length <= 24 else { throw .invalidValue }
        let sizeBits = Int(Brotli.dictionarySizeBits[length])
        let index = id & ((1 &<< sizeBits) &- 1)
        let transform = id &>> sizeBits
        guard transform < Brotli.transformCount else { throw .invalidValue }
        let words = brotliDictionaryWords // A local to borrow from: a global's span can't outlive the access.
        return Brotli.transform(
            words.span.bytes, word: Int(Brotli.dictionaryOffsets[length]) &+ index &* length, length: length,
            transform: transform, into: &word
        )
    }

    /// Writes static dictionary word `id` of `length` bytes, transformed, updating the literal context's last
    /// two bytes: the careful loop's form of ``dictionaryWord(length:id:into:)``.
    ///
    /// - Returns: The transformed word's length, or `nil` if the output doesn't have room for it.
    /// - Throws: ``BytesError/invalidValue`` for a length without words, a transform past the last, or a word
    ///   longer than the meta-block's remaining length `limit`.
    private static func writeDictionaryWord(
        length: Int, id: Int, limit: Int, to writer: inout AlignedBytesWriter, p1: inout UInt8, p2: inout UInt8
    ) throws(BytesError) -> Int? {
        var word = InlineArray<48, UInt8>(repeating: 0)
        let count = try dictionaryWord(length: length, id: id, into: &word)
        guard count <= limit else { throw .invalidValue }
        guard writer.remainingByteCount >= count else { return nil }
        for offset in 0..<count {
            try writer.write(Byte(truncatingIfNeeded: word[offset]))
        }
        if count >= 2 {
            p1 = word[count &- 1]
            p2 = word[count &- 2]
        } else if count == 1 {
            p2 = p1
            p1 = word[0]
        }
        return count
    }

    /// Distance codes 0–15: the last distances, and the last two plus or minus 1 to 3.
    @inline(__always)
    private func specialDistance(_ code: Int) -> Int {
        Self.specialDistance(code, distances, distanceIndex)
    }

    /// Branchless, as Google's decoder does it with two tables: which of the last four distances (1 the
    /// latest, through 4), and what to add (-3 through 3). Both are nibble tables in constants, indexed by the
    /// code: codes 0–3 are the last four as they are, 4–9 the latest -1, +1, -2, +2, -3, +3, and 10–15 the
    /// second latest the same way. (A 16-way `switch` was a jump table, mispredicted on copy-heavy data.)
    @inline(__always)
    private static func specialDistance(_ code: Int, _ distances: InlineArray<4, Int>, _ distanceIndex: Int) -> Int {
        let shift = UInt64(truncatingIfNeeded: code &<< 2) & 63
        let back = Int(truncatingIfNeeded: (0x2222_2211_1111_4321 as UInt64) &>> shift & 0xF)
        let delta = Int(truncatingIfNeeded: (0x6051_4260_5142_3333 as UInt64) &>> shift & 0xF) &- 3
        return distances[(distanceIndex &- back) & 3] &+ delta
    }
}
