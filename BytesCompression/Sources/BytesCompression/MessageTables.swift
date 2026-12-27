internal import Bytes

// The message decoder's dynamic blocks: `InflateStream.readDynamicTables`' rules, with tables built from the list of used
// symbols rather than from every symbol's length. A 125-byte message's block has some 40 of 316, and building its tables
// was half of decoding it.

/// Where a dynamic block's three tables go in a decoder's: the literals' and lengths', the distances'
/// (`InflateStream.distanceTableSize` entries), and the header's code-length code's (128).
struct InflateTableLayout {
    var literals: Int
    var literalCount: Int
    var literalRootBits: Int
    var distances: Int
    var codeLengths: Int
}

/// Reads a dynamic block's header and builds its tables.
enum MessageTables {
    static var codeLengthRootBits: Int { 7 }

    /// The entries of ``InflateStream``'s tables but for their codes' lengths, which are added as ``lengthStep`` each: the
    /// literals' and lengths' 286, the distances' 30, and from 316 on the 19 code lengths' (just the symbol from bit 8).
    static let prototypes: [UInt32] =
        (0..<286).map { DeflateAlphabet.literalLength.entry($0, codeLength: 0, deflate64: false).raw }
            + (0..<30).map { DeflateAlphabet.distance.entry($0, codeLength: 0, deflate64: false).raw }
            + (0..<19).map { UInt32($0) << 8 }

    /// A length in an entry: the bits to consume, and the length itself from bit 8.
    static var lengthStep: UInt32 { 0x101 }

    /// Reads the header (RFC 1951, 3.2.7) and builds the tables of `layout` in `tables`.
    ///
    /// - Parameters:
    ///   - prototypes: ``prototypes``.
    ///   - distanceCodes: How many distance codes may be used: twice a smaller window's bits, since each power of two takes
    ///     two codes.
    /// - Returns: `false` if the header ran past the end of the input.
    /// - Throws: ``BytesError/invalidValue`` for too many codes, an invalid or over-subscribed code, a bad repeat, or a
    ///   missing end-of-block code; ``BytesError/insufficientData`` for a bad repeat read from past the end of the input.
    @inline(never)
    static func read(
        _ bits: inout BitBuffer, into tables: inout MutableSpan<UInt32>, _ layout: InflateTableLayout, _ prototypes: Span<UInt32>,
        distanceCodes: Int
    ) throws(BytesError) -> Bool {
        let literalCount = bits.read(Int.self, as: Bits<5>.self) &+ 257
        let distanceCount = bits.read(Int.self, as: Bits<5>.self) &+ 1
        let codeLengthCount = bits.read(Int.self, as: Nibble.self) &+ 4
        guard !bits.isOverrun else { return false }
        guard literalCount <= 286, distanceCount <= 30 else { throw .invalidValue }

        // Used symbols in order: the symbol, and its code's length from bit 12.
        var used = InlineArray<318, UInt16>(repeating: 0)
        var usedCount = 0
        do {
            var lengths = InlineArray<19, UInt8>(repeating: 0)
            for index in 0..<codeLengthCount {
                lengths[Int(Deflate.codeLengthOrder[index])] = bits.read(UInt8.self, as: Bits<3>.self)
            }
            guard !bits.isOverrun else { return false }
            for symbol in 0..<19 {
                used[usedCount] = UInt16(truncatingIfNeeded: symbol) | UInt16(lengths[symbol]) &<< 12
                usedCount &+= lengths[symbol] != 0 ? 1 : 0
            }
        }
        let codeLengthSize = 1 &<< codeLengthRootBits
        do {
            var table = tables._mutatingExtracting(layout.codeLengths..<(layout.codeLengths &+ codeLengthSize))
            try build(
                used.span.extracting(0..<usedCount), prototypes.extracting(316..<335), step: 1, usable: 19, allowsIncomplete: false,
                rootBits: codeLengthRootBits, into: &table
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
            let entry = tables[layout.codeLengths &+ Int(truncatingIfNeeded: bits.bits & UInt64(codeLengthSize &- 1))]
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
        guard !bits.isOverrun else { return false }

        // Where the distances' begin, at most 30 from the end. The end of the block must be among the literals.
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
        do {
            var table = tables._mutatingExtracting(layout.literals..<(layout.literals &+ layout.literalCount))
            try build(
                span.extracting(0..<literalUsed), prototypes.extracting(0..<286), step: lengthStep, usable: 286, allowsIncomplete: true,
                rootBits: layout.literalRootBits, into: &table
            )
        }
        var table = tables._mutatingExtracting(layout.distances..<(layout.distances &+ InflateStream.distanceTableSize))
        try build(
            span.extracting(literalUsed..<usedCount), prototypes.extracting(286..<316), step: lengthStep, usable: distanceCodes,
            allowsIncomplete: true, rootBits: InflateStream.distanceRootBits, into: &table
        )
        return true
    }

    /// Builds the fixed codes' tables (RFC 1951, 3.2.6): 288 and 32 codes, of which the last two are reserved.
    static func buildFixed(into tables: inout MutableSpan<UInt32>, _ layout: InflateTableLayout, distanceCodes: Int) {
        let prototypes = prototypes
        let lengths = Deflate.fixedLiteralLengths
        var used = InlineArray<288, UInt16>(repeating: 0)
        for symbol in 0..<288 {
            used[symbol] = UInt16(symbol) | UInt16(lengths[symbol]) &<< 12
        }
        // Both codes are complete, so building them can't throw.
        do {
            var table = tables._mutatingExtracting(layout.literals..<(layout.literals &+ layout.literalCount))
            try! build(
                used.span, prototypes.span.extracting(0..<286), step: lengthStep, usable: 286, allowsIncomplete: false,
                rootBits: layout.literalRootBits, into: &table
            )
        }
        for symbol in 0..<32 {
            used[symbol] = UInt16(symbol) | 5 &<< 12
        }
        var table = tables._mutatingExtracting(layout.distances..<(layout.distances &+ InflateStream.distanceTableSize))
        try! build(
            used.span.extracting(0..<32), prototypes.span.extracting(286..<316), step: lengthStep, usable: distanceCodes,
            allowsIncomplete: false, rootBits: InflateStream.distanceRootBits, into: &table
        )
    }

    /// Builds a table for a canonical code, indexed by its first `rootBits` bits, with subtables after it for longer codes.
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
    ///   - table: At least the entries any code needs with this root (zlib's `enough`).
    @inline(never)
    private static func build(
        _ used: Span<UInt16>, _ prototypes: Span<UInt32>, step: UInt32, usable: Int, allowsIncomplete: Bool, rootBits: Int,
        into table: inout MutableSpan<UInt32>
    ) throws(BytesError) {
        var counts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        for index in used.indices {
            counts[Int(used[index] &>> 12)] &+= 1
        }
        // The share of all codes of 15 bits that's taken, and where each length's symbols start in order of length.
        var starts: InlineArray<16, Int> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        var taken = 0
        var start = 0
        for length in 1..<16 {
            starts[length] = start
            start &+= counts[length]
            taken &+= counts[length] &<< (15 &- length)
        }
        let rootSize = 1 &<< rootBits
        let invalid = HuffmanEntry.invalid.raw
        guard taken == 1 &<< 15 else {
            guard allowsIncomplete && (used.count == 0 || used.count == 1 && counts[1] == 1) else { throw .invalidValue }
            let symbol = used.count == 1 ? Int(used[0] & 0xFFF) : usable
            let entry = symbol < usable ? prototypes[symbol] &+ step : invalid
            var index = 0
            while index < rootSize {
                table[index] = entry
                table[index &+ 1] = invalid
                index &+= 2
            }
            return
        }
        var sorted = InlineArray<288, UInt32>(repeating: 0)
        for index in used.indices {
            let symbol = Int(used[index] & 0xFFF)
            let length = Int(used[index] &>> 12)
            sorted[starts[length]] = symbol < usable ? prototypes[symbol] &+ UInt32(truncatingIfNeeded: length) &* step : invalid
            starts[length] &+= 1
        }

        // Codes up to the root's length. `codeword` is reversed, as the table is indexed.
        var length = 1
        while counts[length] == 0 {
            length &+= 1
        }
        var end = 1 &<< min(length, rootBits)
        var codeword = 0
        var next = 0
        var count = counts[length]
        while length <= rootBits {
            while count > 0 {
                count &-= 1
                table[codeword] = sorted[next]
                next &+= 1
                if codeword == end &- 1 {
                    // The last code, all ones: the rest is copies.
                    while end < rootSize {
                        double(&table, end)
                        end &<<= 1
                    }
                    return
                }
                codeword = following(codeword, end &- 1)
            }
            repeat {
                length &+= 1
                if length <= rootBits {
                    double(&table, end)
                    end &<<= 1
                }
                count = counts[length]
            } while count == 0
        }

        // Longer ones, in a subtable for each of their first `rootBits` bits.
        var prefix = -1
        var subtable = 0
        end = rootSize
        while true {
            if codeword & (rootSize &- 1) != prefix {
                prefix = codeword & (rootSize &- 1)
                subtable = end
                // As many bits as the codes with this prefix take: a complete code fills whole subtables.
                var subtableBits = length &- rootBits
                var space = count
                while space < 1 &<< subtableBits {
                    subtableBits &+= 1
                    space = space &<< 1 &+ counts[rootBits &+ subtableBits]
                }
                end = subtable &+ 1 &<< subtableBits
                table[prefix] = HuffmanEntry(codeLength: subtableBits, kind: .subtable, value: subtable).raw
            }
            var index = subtable &+ codeword &>> rootBits
            let stride = 1 &<< (length &- rootBits)
            while index < end {
                table[index] = sorted[next]
                index &+= stride
            }
            next &+= 1
            guard codeword != 1 &<< length &- 1 else { return }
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
        } else {
            var raw = table.mutableBytes
            precondition(raw.byteCount >= count &* 8)
            var offset = 0
            while offset < count &* 4 {
                // Unsafe: unchecked moves. Safe: `count` is a multiple of 4 entries, and the table has twice as many.
                let group = unsafe raw.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                unsafe raw.storeBytes(of: group, toUncheckedByteOffset: count &* 4 &+ offset, as: SIMD16<UInt8>.self)
                offset &+= 16
            }
        }
    }
}
