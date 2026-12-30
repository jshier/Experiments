internal import Bytes

// Dynamic blocks' headers and tables, for every DEFLATE decoder here. Tables are built from the list of used symbols rather
// than from every symbol's length: a 125-byte message's block has some 40 of 316, and building its tables was half of
// decoding it. For blocks that are worth it, entries stand for two symbols (libdeflate's design): most mispredicted branches
// of a decoder are on whether a literal or a length comes next, and such an entry has none between its two.

/// Where a dynamic block's three tables go in a decoder's: the literals' and lengths', the distances'
/// (`InflateStream.distanceTableSize` entries), and the header's code-length code's (128).
struct InflateTableLayout {
    var literals: Int
    var literalCount: Int
    /// The literals' root width without entries for two symbols, at most.
    var literalRootBits: Int
    var distances: Int
    var codeLengths: Int

    var literalRange: Range<Int> { literals..<(literals &+ literalCount) }
    var distanceRange: Range<Int> { distances..<(distances &+ InflateStream.distanceTableSize) }
    var codeLengthRange: Range<Int> { codeLengths..<(codeLengths &+ MessageTables.codeLengthCount) }
    var count: Int { codeLengths &+ MessageTables.codeLengthCount }

    /// The tables of a decoder that makes entries for two symbols.
    static func large(literalRootBits: Int) -> Self {
        let literalCount = MessageTables.pairTableCount
        return Self(
            literals: 0, literalCount: literalCount, literalRootBits: literalRootBits, distances: literalCount,
            codeLengths: literalCount &+ InflateStream.distanceTableSize
        )
    }
}

/// Reads a dynamic block's header and builds its tables.
enum MessageTables {
    static var codeLengthRootBits: Int { 7 }
    static var codeLengthCount: Int { 1 &<< codeLengthRootBits }

    // MARK: Entries for two symbols

    /// The root's width with entries for two symbols, at most.
    static var pairRootBits: Int { 12 }
    /// A literal table with entries for two symbols: any code's entries (4,382: zlib's `enough 286 12 15`), and from
    /// ``pairLiteralLengths`` on every literal's code length, a byte each, by which the careful loops take such an entry's
    /// literal alone. While it's built, the room for subtables (they come last) holds the symbols to pair.
    static var pairTableCount: Int { 4480 }
    static var pairLiteralLengths: Int { 4416 }
    /// Where the literals to pair are: the literal from bit 16, and its code. At most 256.
    private static var shortLiterals: Int { 4096 }
    /// Where the lengths to pair are, their entries and then their codes: symbols 257 to 280, at most 24.
    private static var shortLengths: Int { 4352 }
    private static var shortLengthCodes: Int { 4376 }

    /// Whether the next block is worth a table with entries for two symbols, which takes up to 4,096 entries and as many
    /// pairs. Nobody knows how large it will be, so: there's room for a large one, and the stream's last block was large
    /// (streams that are flushed often have small ones, with any amount of input behind them), or if it's the first, there's
    /// input for a large one. Such a table is even with a plain one at about 2 KB of input and 8 KB of output (RESULTS.md, 2026-12-28).
    ///
    /// Little room says that the block is small only where the stream ends with it. A caller that decodes in steps has little
    /// at the end of each, where a block begins as often as not (zlib's of 32,767 literals just before every 32 KB), and
    /// would get the plain table for all of the next: so with input for a large one behind a large one, room doesn't count.
    ///
    /// - Parameters:
    ///   - input: The bytes of input left.
    ///   - room: The bytes of output room left.
    ///   - last: The bytes the stream's last block had, `Int.max` for the first.
    @inline(__always)
    static func isWorthPairs(input: Int, room: Int, last: Int) -> Bool {
        last >= 8192 && (room >= 8192 ? input >= (last == .max ? 2048 : 256) : last != .max && input >= 2048)
    }

    /// The code length of `literal`, from a table with entries for two symbols.
    @inline(__always)
    static func literalLength(_ literal: UInt8, _ literals: Span<UInt32>) -> Int {
        let word = literals[pairLiteralLengths &+ Int(literal &>> 2)]
        return Int(word &>> (UInt32(literal & 3) &* 8) & 0xFF)
    }

    // MARK: Prototypes

    /// The entries of ``InflateStream``'s tables but for their codes' lengths, which are added as ``lengthStep`` each: the
    /// literals' and lengths' 286, the distances' 32, and from 318 on the 19 code lengths' (just the symbol from bit 8).
    static let prototypes = makePrototypes(deflate64: false)
    /// Deflate64's.
    static let prototypes64 = makePrototypes(deflate64: true)

    private static func makePrototypes(deflate64: Bool) -> [UInt32] {
        (0..<286).map { DeflateAlphabet.literalLength.entry($0, codeLength: 0, deflate64: deflate64).raw }
            + (0..<32).map { DeflateAlphabet.distance.entry($0, codeLength: 0, deflate64: deflate64).raw }
            + (0..<19).map { UInt32($0) << 8 }
    }

    private static var literalPrototypes: Range<Int> { 0..<286 }
    private static var distancePrototypes: Range<Int> { 286..<318 }
    private static var codeLengthPrototypes: Range<Int> { 318..<337 }

    /// A length in an entry: the bits to consume, and the length itself from bit 8.
    static var lengthStep: UInt32 { 0x101 }

    // MARK: Headers

    /// Reads the header (RFC 1951, 3.2.7) and builds the tables of `layout` in `tables`.
    ///
    /// - Parameters:
    ///   - prototypes: ``prototypes``, or ``prototypes64`` for Deflate64.
    ///   - variant: Whose headers these are: Deflate64 may have 32 distance codes, StuffIt X's variant has their count in 6 bits.
    ///   - distanceCodes: How many distance codes may be used: twice a smaller window's bits, since each power of two takes
    ///     two codes.
    ///   - makesPairs: Whether to make entries for two symbols, where any fit. `layout` has ``pairTableCount`` entries for
    ///     literals then.
    /// - Returns: The width of the literal table's root, or `nil` if the header ran past the end of the input.
    /// - Throws: ``BytesError/invalidValue`` for too many codes, an invalid or over-subscribed code, a bad repeat, or a
    ///   missing end-of-block code; ``BytesError/insufficientData`` for a bad repeat read from past the end of the input.
    @inline(never)
    static func read(
        _ bits: inout BitBuffer, into tables: inout MutableSpan<UInt32>, _ layout: InflateTableLayout, _ prototypes: Span<UInt32>,
        variant: DeflateVariant, distanceCodes: Int, makesPairs: Bool
    ) throws(BytesError) -> Int? {
        let literalCount = bits.read(Int.self, as: Bits<5>.self) &+ 257
        let distanceCount = (variant == .stuffItX ? bits.read(Int.self, as: Bits<6>.self) : bits.read(Int.self, as: Bits<5>.self)) &+ 1
        let codeLengthCount = bits.read(Int.self, as: Nibble.self) &+ 4
        guard !bits.isOverrun else { return nil }
        guard literalCount <= 286, distanceCount <= (variant == .deflate64 ? 32 : 30) else { throw .invalidValue }

        // Used symbols in order: the symbol, and its code's length from bit 12.
        var used = InlineArray<318, UInt16>(repeating: 0)
        var usedCount = 0
        do {
            var lengths = InlineArray<19, UInt8>(repeating: 0)
            for index in 0..<codeLengthCount {
                lengths[Int(Deflate.codeLengthOrder[index])] = bits.read(UInt8.self, as: Bits<3>.self)
            }
            guard !bits.isOverrun else { return nil }
            for symbol in 0..<19 {
                used[usedCount] = UInt16(truncatingIfNeeded: symbol) | UInt16(lengths[symbol]) &<< 12
                usedCount &+= lengths[symbol] != 0 ? 1 : 0
            }
        }
        do {
            var table = tables._mutatingExtracting(layout.codeLengthRange)
            // zlib rejects incomplete code-length codes, unlike the others.
            _ = try build(
                used.span.extracting(0..<usedCount), prototypes.extracting(codeLengthPrototypes), step: 1, usable: 19, allowsIncomplete: false,
                rootBits: codeLengthRootBits...codeLengthRootBits, into: &table
            )
        }

        // Both alphabets' lengths as one sequence, with run-length codes 16 to 18.
        let total = literalCount &+ distanceCount
        var index = 0
        var previous: UInt16 = 0
        usedCount = 0
        while index < total {
            bits.refill()
            // Past the end, zeros decode as some code: harmless, since the overrun is checked before anything is used.
            let entry = tables[layout.codeLengths &+ Int(truncatingIfNeeded: bits.bits & UInt64(Self.codeLengthCount &- 1))]
            bits.consume(bitCount: Int(entry & 0x1F))
            let symbol = Int(entry &>> 8)
            if symbol < 16 {
                previous = UInt16(truncatingIfNeeded: symbol)
                used[usedCount] = UInt16(truncatingIfNeeded: index) | previous &<< 12
                usedCount &+= symbol != 0 ? 1 : 0
                index &+= 1
                continue
            }
            var count: Int
            switch symbol {
            case 16: // The previous length, 3 to 6 times.
                // Zeros past the end of a truncated header can decode as code 16 here: that's more input needed
                // (`valueError`'s `insufficientData`), not an invalid stream (a socket stream's reads ended 8 bytes
                // into a header).
                guard index > 0 else { throw bits.valueError }
                count = 3 &+ bits.read(Int.self, as: Crumb.self)
            case 17: // Zero, 3 to 10 times.
                previous = 0
                count = 3 &+ bits.read(Int.self, as: Bits<3>.self)
            default: // Zero, 11 to 138 times.
                previous = 0
                count = 11 &+ bits.read(Int.self, as: Bits<7>.self)
            }
            guard index &+ count <= total else { throw bits.valueError }
            guard previous != 0 else {
                index &+= count
                continue
            }
            while count > 0 {
                used[usedCount] = UInt16(truncatingIfNeeded: index) | previous &<< 12
                usedCount &+= 1
                index &+= 1
                count &-= 1
            }
        }
        guard !bits.isOverrun else { return nil }

        // Where the distances' begin, at most 32 from the end. The end of the block must be among the literals.
        var literalUsed = usedCount
        while literalUsed > 0 && Int(used[literalUsed &- 1] & 0xFFF) >= literalCount {
            literalUsed &-= 1
        }
        for index in literalUsed..<usedCount {
            used[index] &-= UInt16(truncatingIfNeeded: literalCount)
        }
        var end = literalUsed
        while end > 0 && used[end &- 1] & 0xFFF > 256 {
            end &-= 1
        }
        guard end > 0 && used[end &- 1] & 0xFFF == 256 else { throw .invalidValue }
        let span = used.span
        let rootBits: Int
        do {
            var table = tables._mutatingExtracting(layout.literalRange)
            let used = span.extracting(0..<literalUsed)
            let prototypes = prototypes.extracting(literalPrototypes)
            rootBits = makesPairs
                ? try buildWithPairs(used, prototypes, into: &table)
                : try build(
                    used, prototypes, step: lengthStep, usable: 286, allowsIncomplete: true, rootBits: 1...layout.literalRootBits, into: &table
                )
        }
        var table = tables._mutatingExtracting(layout.distanceRange)
        _ = try build(
            span.extracting(literalUsed..<usedCount), prototypes.extracting(distancePrototypes), step: lengthStep, usable: distanceCodes,
            allowsIncomplete: true, rootBits: InflateStream.distanceRootBits...InflateStream.distanceRootBits, into: &table
        )
        return rootBits
    }

    // MARK: The fixed codes

    /// The fixed code's root: its longest code, so it has no subtables. (Its literals' are too long for two in an entry.)
    static var fixedLiteralRootBits: Int { 9 }
    /// Where the fixed codes' tables are in what ``makeFixed(_:distanceCodes:)`` returns.
    static var fixedLiterals: Range<Int> { 0..<(1 &<< fixedLiteralRootBits) }
    static var fixedDistances: Range<Int> { fixedLiterals.upperBound..<(fixedLiterals.upperBound &+ InflateStream.distanceTableSize) }

    /// The fixed codes' tables with the largest window, one copy for all decoders, for DEFLATE and for Deflate64 (whose
    /// length code 285 and distance codes 30 and 31 differ).
    static let fixed = makeFixed(prototypes, distanceCodes: 30)
    static let fixed64 = makeFixed(prototypes64, distanceCodes: 32)

    /// Builds the fixed codes' tables (RFC 1951, 3.2.6): 288 and 32 codes, of which the last two are reserved.
    static func makeFixed(_ prototypes: [UInt32], distanceCodes: Int) -> [UInt32] {
        var tables = [UInt32](repeating: 0, count: fixedDistances.upperBound)
        var span = tables.mutableSpan
        let lengths = Deflate.fixedLiteralLengths
        var used = InlineArray<288, UInt16>(repeating: 0)
        for symbol in 0..<288 {
            used[symbol] = UInt16(symbol) | UInt16(lengths[symbol]) &<< 12
        }
        // Both codes are complete, so building them can't throw.
        do {
            var table = span._mutatingExtracting(fixedLiterals)
            _ = try! build(
                used.span, prototypes.span.extracting(literalPrototypes), step: lengthStep, usable: 286, allowsIncomplete: false,
                rootBits: fixedLiteralRootBits...fixedLiteralRootBits, into: &table
            )
        }
        for symbol in 0..<32 {
            used[symbol] = UInt16(symbol) | 5 &<< 12
        }
        var table = span._mutatingExtracting(fixedDistances)
        _ = try! build(
            used.span.extracting(0..<32), prototypes.span.extracting(distancePrototypes), step: lengthStep, usable: distanceCodes,
            allowsIncomplete: false, rootBits: InflateStream.distanceRootBits...InflateStream.distanceRootBits, into: &table
        )
        return tables
    }

    // MARK: Tables

    /// Builds a table for a canonical code, indexed by its first bits, with subtables after the root for longer codes.
    ///
    /// libdeflate's algorithm (`build_decode_table`): codewords in order of length, each written once, and the table so far
    /// doubled whenever the length grows; so the entries are written by copies, not one by one.
    ///
    /// Of the incomplete codes only those zlib takes: none at all, and one code of 1 bit.
    ///
    /// - Parameters:
    ///   - used: The used symbols in order, their lengths from bit 12.
    ///   - prototypes: Each symbol's entry without its length, which is added as `step` times itself.
    ///   - usable: The first symbol that may have a code but not be used.
    ///   - rootBits: How wide the root may be: as wide as the longest code, within these.
    ///   - table: At least the entries any code needs with the widest root (zlib's `enough`).
    /// - Returns: The root's width.
    @inline(never)
    private static func build(
        _ used: Span<UInt16>, _ prototypes: Span<UInt32>, step: UInt32, usable: Int, allowsIncomplete: Bool, rootBits: ClosedRange<Int>,
        into table: inout MutableSpan<UInt32>
    ) throws(BytesError) -> Int {
        try build(
            used, prototypes, step: step, usable: usable, allowsIncomplete: allowsIncomplete, rootBits: rootBits, makesPairs: false, into: &table
        )
    }

    /// Builds the literals' and lengths' table with entries for two symbols, and a root of up to ``pairRootBits``.
    ///
    /// - Parameter table: ``pairTableCount`` entries.
    @inline(never)
    private static func buildWithPairs(
        _ used: Span<UInt16>, _ prototypes: Span<UInt32>, into table: inout MutableSpan<UInt32>
    ) throws(BytesError) -> Int {
        try build(
            used, prototypes, step: lengthStep, usable: 286, allowsIncomplete: true, rootBits: 1...pairRootBits, makesPairs: true, into: &table
        )
    }

    /// The two above, each with a copy of its own: tables for small messages don't pay for pairs.
    @inline(__always)
    private static func build(
        _ used: Span<UInt16>, _ prototypes: Span<UInt32>, step: UInt32, usable: Int, allowsIncomplete: Bool, rootBits: ClosedRange<Int>,
        makesPairs: Bool, into table: inout MutableSpan<UInt32>
    ) throws(BytesError) -> Int {
        var counts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        for index in used.indices {
            counts[Int(used[index] &>> 12)] &+= 1
        }
        // The share of all codes of 15 bits that's taken, and where each length's symbols start in order of length.
        var starts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var taken = 0
        var start = 0
        var longest = 0
        for length in 1..<16 {
            starts[length] = start
            start &+= counts[length]
            taken &+= counts[length] &<< (15 &- length)
            if counts[length] != 0 { longest = length }
        }
        var root = max(rootBits.lowerBound, min(rootBits.upperBound, longest))
        let invalid = HuffmanEntry.invalid.raw
        guard taken == 1 &<< 15 else {
            guard allowsIncomplete && (used.count == 0 || used.count == 1 && counts[1] == 1) else { throw .invalidValue }
            let symbol = used.count == 1 ? Int(used[0] & 0xFFF) : usable
            let entry = symbol < usable ? prototypes[symbol] &+ step : invalid
            var index = 0
            while index < 1 &<< root {
                table[index] = entry
                table[index &+ 1] = invalid
                index &+= 2
            }
            return root
        }
        var sorted = InlineArray<288, UInt32>(repeating: 0)
        for index in used.indices {
            let symbol = Int(used[index] & 0xFFF)
            let length = Int(used[index] &>> 12)
            sorted[starts[length]] = symbol < usable ? prototypes[symbol] &+ UInt32(truncatingIfNeeded: length) &* step : invalid
            starts[length] &+= 1
        }
        var pairs = PairSymbols()
        if makesPairs {
            root = pairs.plan(used, longest: longest, narrowRoot: min(InflateStream.literalRootBits, longest))
            if pairs.shortestPair <= pairRootBits { storeLiteralLengths(used, in: &table) }
        }
        let rootSize = 1 &<< root

        // Codes up to the root's length. `codeword` is reversed, as the table is indexed.
        var length = 1
        while counts[length] == 0 {
            length &+= 1
        }
        var end = 1 &<< min(length, root)
        var codeword = 0
        var next = 0
        var count = counts[length]
        while length <= root {
            while count > 0 {
                count &-= 1
                table[codeword] = sorted[next]
                if makesPairs && length <= pairs.longestSymbol { pairs.add(sorted[next], codeword, to: &table) }
                next &+= 1
                if codeword == end &- 1 {
                    // The last code, all ones: the rest is copies, and pairs.
                    while true {
                        if makesPairs && length >= pairs.shortestPair { addPairs(pairs, ofLength: length, to: &table) }
                        guard end < rootSize else { return root }
                        double(&table, end)
                        end &<<= 1
                        length &+= 1
                        if makesPairs { pairs.start(length) }
                    }
                }
                codeword = following(codeword, end &- 1)
            }
            while true {
                // (Also for a length that no code has: shorter ones can add up to it.)
                if makesPairs && length <= root && length >= pairs.shortestPair { addPairs(pairs, ofLength: length, to: &table) }
                length &+= 1
                if length <= root {
                    double(&table, end)
                    end &<<= 1
                    if makesPairs { pairs.start(length) }
                }
                count = counts[length]
                if count != 0 { break }
            }
        }

        // Longer ones, in a subtable for each of their first `root` bits.
        var prefix = -1
        var subtable = 0
        end = rootSize
        while true {
            if codeword & (rootSize &- 1) != prefix {
                prefix = codeword & (rootSize &- 1)
                subtable = end
                // As many bits as the codes with this prefix take: a complete code fills whole subtables.
                var subtableBits = length &- root
                var space = count
                while space < 1 &<< subtableBits {
                    subtableBits &+= 1
                    space = space &<< 1 &+ counts[root &+ subtableBits]
                }
                end = subtable &+ 1 &<< subtableBits
                table[prefix] = HuffmanEntry(codeLength: subtableBits, kind: .subtable, value: subtable).raw
            }
            var index = subtable &+ codeword &>> root
            let stride = 1 &<< (length &- root)
            while index < end {
                table[index] = sorted[next]
                index &+= stride
            }
            next &+= 1
            guard codeword != 1 &<< length &- 1 else { return root }
            codeword = following(codeword, 1 &<< length &- 1)
            count &-= 1
            while count == 0 {
                length &+= 1
                count = counts[length]
            }
        }
    }

    /// The next codeword of the same length (`mask` has as many ones), reversed: 1 added at the highest bit, carrying down.
    @inline(__always)
    private static func following(_ codeword: Int, _ mask: Int) -> Int {
        let bit = 1 &<< (63 &- (codeword ^ mask).leadingZeroBitCount)
        return codeword & (bit &- 1) | bit
    }

    /// Copies the table's first `count` entries after themselves.
    @inline(__always)
    private static func double(_ table: inout MutableSpan<UInt32>, _ count: Int) {
        if count < 4 {
            for index in 0..<count {
                table[count &+ index] = table[index]
            }
            return
        }
        var raw = table.mutableBytes
        precondition(raw.byteCount >= count &* 8)
        let byteCount = count &* 4
        var offset = 0
        // Unsafe: unchecked moves. Safe: `count` is a power of two, so whole groups of 4 entries, and of 16 from 16 on, and
        // the table has room for twice as many entries.
        if count < 16 {
            while offset < byteCount {
                let group = unsafe raw.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                unsafe raw.storeBytes(of: group, toUncheckedByteOffset: byteCount &+ offset, as: SIMD16<UInt8>.self)
                offset &+= 16
            }
        } else {
            while offset < byteCount {
                let group = unsafe raw.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD64<UInt8>.self)
                unsafe raw.storeBytes(of: group, toUncheckedByteOffset: byteCount &+ offset, as: SIMD64<UInt8>.self)
                offset &+= 64
            }
        }
    }

    // MARK: Pairs

    /// The symbols whose codes are short enough to share an entry with another: which there are, and where each code
    /// length's begin among those noted so far in the table's room for subtables.
    private struct PairSymbols {
        /// The bits the two shortest codes that go together have; past any root's width if none do.
        var shortestPair = 64
        /// The longest code that goes with another; 0 if none does.
        var longestSymbol = 0
        var shortestLiteral = 0
        var shortestSecond = 0
        /// Where the literals and the lengths with codes of so many bits begin.
        var literalStarts: InlineArray<14, Int32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var lengthStarts: InlineArray<14, Int32> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var literalCount: Int32 = 0
        var lengthCount: Int32 = 0

        /// Finds which codes can share an entry.
        ///
        /// - Returns: The root's width: for all pairs of up to ``MessageTables/pairRootBits`` bits and all codes, or without
        ///   any pair, `narrowRoot`.
        mutating func plan(_ used: Span<UInt16>, longest: Int, narrowRoot: Int) -> Int {
            // Bit n: there's a literal, or a length up to symbol 280, with a code of n bits.
            var literals: UInt32 = 0
            var lengths: UInt32 = 0
            for index in used.indices {
                let bit = 1 &<< UInt32(used[index] &>> 12)
                let symbol = used[index] & 0xFFF
                if symbol < 256 {
                    literals |= bit
                } else if symbol > 256 && symbol <= 280 {
                    lengths |= bit
                }
            }
            shortestLiteral = literals.trailingZeroBitCount
            shortestSecond = min(shortestLiteral, lengths.trailingZeroBitCount)
            guard shortestLiteral &+ shortestSecond <= pairRootBits else { return narrowRoot }
            shortestPair = shortestLiteral &+ shortestSecond
            var root = min(longest, pairRootBits)
            for first in shortestLiteral...(pairRootBits &- shortestSecond) where literals &>> UInt32(first) & 1 != 0 {
                let seconds = (literals | lengths) & (2 &<< UInt32(pairRootBits &- first) &- 1)
                root = max(root, first &+ 31 &- seconds.leadingZeroBitCount)
            }
            longestSymbol = root &- shortestSecond
            return root
        }

        /// Notes that codes of `length` bits come now.
        @inline(__always)
        mutating func start(_ length: Int) {
            literalStarts[length] = literalCount
            lengthStarts[length] = lengthCount
        }

        /// Notes the symbol of `entry` if it's a literal or a length up to symbol 280.
        @inline(__always)
        mutating func add(_ entry: UInt32, _ codeword: Int, to table: inout MutableSpan<UInt32>) {
            if entry & HuffmanEntry.literalFlag != 0 {
                table[shortLiterals &+ Int(literalCount)] = entry & 0xFF_0000 | UInt32(truncatingIfNeeded: codeword)
                literalCount &+= 1
            } else if entry & (HuffmanEntry.exceptionalFlag | 0x80_0000) == 0 {
                // (Symbols from 281 on have bases of 131 and more, which less 3 have the value's bit 7.)
                table[shortLengths &+ Int(lengthCount)] = entry
                table[shortLengthCodes &+ Int(lengthCount)] = UInt32(truncatingIfNeeded: codeword)
                lengthCount &+= 1
            }
        }
    }

    /// Writes every literal's code length after the table: see ``pairLiteralLengths``.
    private static func storeLiteralLengths(_ used: Span<UInt16>, in table: inout MutableSpan<UInt32>) {
        for index in pairLiteralLengths..<pairTableCount {
            table[index] = 0
        }
        for index in used.indices {
            let symbol = Int(used[index] & 0xFFF)
            guard symbol < 256 else { return }
            table[pairLiteralLengths &+ symbol &>> 2] |= UInt32(used[index] &>> 12) &<< UInt32(truncatingIfNeeded: (symbol & 3) &* 8)
        }
    }

    /// Writes the entries of the pairs whose codes have `total` bits together, into a table that has 2^`total` entries by
    /// now: over copies of the first literal's own, which stay where what follows it isn't in the entry.
    @inline(never)
    private static func addPairs(_ pairs: PairSymbols, ofLength total: Int, to table: inout MutableSpan<UInt32>) {
        // The masks below keep every index in the table: with its size known, there are no checks. (A symbol to pair has its
        // code below bit 11, so its sum with another's place ends in both codes.)
        precondition(table.count == pairTableCount && total <= pairRootBits)
        var first = pairs.shortestLiteral
        while first <= total &- pairs.shortestSecond {
            defer { first &+= 1 }
            let firsts = Int(pairs.literalStarts[first])..<Int(pairs.literalStarts[first &+ 1])
            guard !firsts.isEmpty else { continue }
            let second = total &- first
            // Two literals: the first's length, to take it alone, and both's to consume.
            var index = Int(pairs.literalStarts[second])
            while index < Int(pairs.literalStarts[second &+ 1]) {
                let literal = table[shortLiterals &+ index & 0xFF]
                let place = (literal & 0x7FF) &<< UInt32(truncatingIfNeeded: first)
                let entry = HuffmanEntry.literalFlag | 2 &* HuffmanEntry.literalStep | (literal & 0xFF_0000) &<< 8
                    | UInt32(truncatingIfNeeded: first &<< 8 | total)
                var other = firsts.lowerBound
                while other < firsts.upperBound {
                    let literal = table[shortLiterals &+ other & 0xFF]
                    table[Int((place &+ literal) & 0xFFF)] = entry | literal & 0xFF_0000
                    other &+= 1
                }
                index &+= 1
            }
            // A literal and a length: the length's entry, with the literal's bits before its own.
            index = Int(pairs.lengthStarts[second])
            while index < Int(pairs.lengthStarts[second &+ 1]) {
                let place = table[shortLengthCodes &+ index & 0x1F] &<< UInt32(truncatingIfNeeded: first)
                let entry = table[shortLengths &+ index & 0x1F] &+ UInt32(truncatingIfNeeded: first) &* lengthStep | HuffmanEntry.literalStep
                var other = firsts.lowerBound
                while other < firsts.upperBound {
                    let literal = table[shortLiterals &+ other & 0xFF]
                    table[Int((place &+ literal) & 0xFFF)] = entry | (literal & 0xFF_0000) &<< 8
                    other &+= 1
                }
                index &+= 1
            }
        }
    }
}
