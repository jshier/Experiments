// Lenient canonical Huffman codes, most significant bit first: any code lengths, decoded as the references of RAR
// (unrar's `MakeDecodeTables` and `DecodeNumber`) and bzip2 (libbzip2's `hbCreateDecodeTables` and `GET_MTF_VAL`)
// decode them. ``HuffmanTable/build(codeLengths:bitOrder:allowingIncomplete:)`` is the strict builder for the formats
// whose specifications reject over-subscribed codes.

public extension HuffmanTable {
    /// What ``CanonicalCode/decode(_:from:outOfRange:)`` gives for a code past the used symbols' places: possible only
    /// for an incomplete code, or past every code of an over-subscribed one.
    @frozen
    enum OutOfRangeCodes: Sendable {
        /// unrar's: a place past the used symbols but within the alphabet gives symbol 0's entry, a place past the
        /// alphabet the first place's (`DecodeNumber` reading its zero-filled `DecodeNum`).
        case firstPlace
        /// bzip2's: no symbol, `valid` false.
        case invalid
    }

    /// A canonical Huffman code read most significant bit first, for any code lengths: over-subscribed and incomplete
    /// codes decode as unrar and libbzip2 decode them. Codes up to a primary lookup's width are found there; the rest
    /// by the code's limits, with ``decode(_:from:outOfRange:)``.
    ///
    /// The value names memory its owner keeps, ``byteCount(symbolCount:)`` bytes at ``base`` (8-byte aligned): 32
    /// limits (`UInt64`, by length: the first 32-bit left-aligned code past every code of that length or less), 32
    /// offsets (`Int`, by length: a code's place less the code; the first holds the number of used symbols), then
    /// ``symbolCount`` entries in code order (each used symbol's `entry(symbol)`, then symbol 0's for the places past
    /// them, as unrar's zeros do).
    ///
    /// Codes are assigned as RAR and bzip2 assign them: by length, then by symbol.
    @frozen @safe
    struct CanonicalCode<Entry: BitwiseCopyable> {
        /// The memory the code is built in.
        public let base: UnsafeMutableRawPointer
        /// The alphabet's size: the lengths a build reads, and the entries it writes.
        public let symbolCount: Int
        /// The longest code, 1 through 24; a code past every shorter limit is this long (unrar's clamp to 15 bits).
        public let maximumLength: Int

        /// The bytes a code of `symbolCount` symbols takes at ``base``, a multiple of 64.
        ///
        /// - Parameter symbolCount: The alphabet's size.
        /// - Returns: 512 bytes of limits and offsets plus the entries, rounded up to 64.
        @export(implementation) @inline(__always)
        public static func byteCount(symbolCount: Int) -> Int {
            (512 &+ MemoryLayout<Entry>.stride &* symbolCount &+ 63) & ~63
        }

        /// A code in memory at `base`.
        ///
        /// - Parameters:
        ///   - base: Memory for ``byteCount(symbolCount:)`` bytes, 8-byte aligned, kept for as long as the value is
        ///     used.
        ///   - symbolCount: The alphabet's size, 1 through 65,536.
        ///   - maximumLength: The longest code, 1 through 24.
        @unsafe @export(implementation) @inline(__always)
        public init(_ base: UnsafeMutableRawPointer, symbolCount: Int, maximumLength: Int) {
            precondition(symbolCount >= 1 && symbolCount <= 1 << 16, "A code of 1 through 65,536 symbols")
            precondition(UInt(bitPattern: maximumLength &- 1) < 24, "Code lengths are at most 24")
            precondition(MemoryLayout<Entry>.alignment <= 8, "Entries aligned to at most 8 bytes")
            unsafe self.base = base
            self.symbolCount = symbolCount
            self.maximumLength = maximumLength
        }

        // Unsafe: typed views of the layout's regions. Safe: the `@unsafe` init's caller keeps
        // `byteCount(symbolCount:)` bytes at `base`, 8-byte aligned, and each region is aligned for its type.
        @export(implementation) @inline(__always)
        var limits: UnsafeMutablePointer<UInt64> { unsafe base.assumingMemoryBound(to: UInt64.self) }

        @export(implementation) @inline(__always)
        var offsets: UnsafeMutablePointer<Int> { unsafe (base + 256).assumingMemoryBound(to: Int.self) }

        @export(implementation) @inline(__always)
        var entries: UnsafeMutablePointer<Entry> { unsafe (base + 512).assumingMemoryBound(to: Entry.self) }

        /// The symbols with a code (a length above 0), from the last build.
        @export(implementation) @inline(__always)
        public var usedSymbolCount: Int { unsafe offsets[0] }

        /// Builds the code from `lengths`, and fills `primary`, the lookup of codes up to `primaryBits` bits: indexed by
        /// the next `primaryBits` bits, each code fills the entries that start with it with `withLength(its entry,
        /// its length)`, and the entries no such code starts with are `long` (longer codes, or none).
        ///
        /// A primary entry's place is always a used symbol's, so ``OutOfRangeCodes`` matters only to
        /// ``decode(_:from:outOfRange:)``.
        ///
        /// - Parameters:
        ///   - lengths: ``symbolCount`` code lengths, each 0 (no code) through ``maximumLength``.
        ///   - primary: `1 << primaryBits` entries.
        ///   - primaryBits: The lookup's width, 1 through ``maximumLength``.
        ///   - long: The entry for bits that start no code of up to `primaryBits` bits.
        ///   - entry: A symbol's entry, without its length.
        ///   - withLength: A primary entry: a symbol's entry and its code's length.
        /// - Precondition: The arguments are in the ranges above (a length past ``maximumLength`` traps).
        @unsafe @export(implementation)
        public func build(
            lengths: UnsafePointer<UInt8>, primary: UnsafeMutablePointer<Entry>, primaryBits: Int, long: Entry,
            entry: (_ symbol: Int) -> Entry, withLength: (_ entry: Entry, _ length: Int) -> Entry
        ) {
            precondition(primaryBits >= 1 && primaryBits <= maximumLength, "A primary lookup past the longest code")
            // Unsafe: the lengths, the layout's regions, and the primary lookup. Safe: `lengths` holds `symbolCount`
            // values, checked to be at most `maximumLength` (so below 32, the regions' slots); places are below
            // `symbolCount`; primary indices below `1 << primaryBits` (each run ends at the clipped limit).
            var counts = InlineArray<32, Int>(repeating: 0)
            var all: UInt8 = 0
            for symbol in 0..<symbolCount {
                let length = unsafe lengths[symbol]
                all |= length
                counts[Int(length & 31)] &+= 1
            }
            // One check for every length: none of 32 or more (`all`), none past the maximum (their counts).
            var excess = Int(all &>> 5)
            for length in (maximumLength &+ 1)..<32 {
                excess |= counts[length]
            }
            precondition(excess == 0, "A code length past the maximum")
            // The limits and offsets, and where each length's places start.
            var code = 0
            var start = 0
            var starts = InlineArray<32, Int>(repeating: 0)
            unsafe limits[0] = 0
            for length in 1...maximumLength {
                starts[length] = start
                unsafe offsets[length] = start &- code
                code &+= counts[length]
                start &+= counts[length]
                // Over-subscribed codes run past 2^length: 64-bit limits hold them (below 2^31 · symbolCount, so 2^47).
                unsafe limits[length] = UInt64(truncatingIfNeeded: code) &<< UInt64(truncatingIfNeeded: 32 &- length)
                code &<<= 1
            }
            unsafe offsets[0] = start
            // The entries in code order: places past the used symbols hold symbol 0's, then each symbol's at its
            // length's next place.
            let zero = entry(0)
            for place in start..<symbolCount {
                unsafe entries[place] = zero
            }
            for symbol in 0..<symbolCount {
                let length = Int(unsafe lengths[symbol])
                guard length > 0 else { continue }
                unsafe entries[starts[length]] = entry(symbol)
                starts[length] &+= 1
            }
            // The primary lookup by code runs: each code of `length` bits fills `1 << (primaryBits - length)` entries.
            // A length's codes are `counts[length]` from its first, so its places stay below `start`; an
            // over-subscribed length's run stops at the lookup's end.
            let size = 1 &<< primaryBits
            let shift = UInt64(truncatingIfNeeded: 32 &- primaryBits)
            var index = 0
            for length in 1...primaryBits {
                let end = Int(truncatingIfNeeded: min(unsafe limits[length] &>> shift, UInt64(truncatingIfNeeded: size)))
                let run = 1 &<< (primaryBits &- length)
                var place = unsafe offsets[length] &+ index &>> (primaryBits &- length)
                while index < end {
                    let value = withLength(unsafe entries[place], length)
                    unsafe (primary + index).update(repeating: value, count: run)
                    index &+= run
                    place &+= 1
                }
            }
            if index < size {
                unsafe (primary + index).update(repeating: long, count: size &- index)
            }
        }

        /// Decodes the code at the start of `window`, from the limits: for codes the primary lookup leaves out.
        ///
        /// A code's length is the first from `firstLength` whose limit is above the window's first 32 bits, or
        /// ``maximumLength`` if none below it is. Call it after ``build(lengths:primary:primaryBits:long:entry:withLength:)``.
        ///
        /// With ``OutOfRangeCodes/invalid`` it reads only the places below ``usedSymbolCount``, so a view of the same
        /// memory with more symbols (up to what the memory holds) decodes the same: a decoder can make its views with a
        /// constant count, whose checks fold.
        ///
        /// - Parameters:
        ///   - window: The next bits, the first at bit 63; ``maximumLength`` of them valid.
        ///   - firstLength: The shortest length to try, 1 through ``maximumLength``: the primary's width plus 1 when
        ///     only longer codes come here.
        ///   - outOfRange: What a place past the used symbols gives.
        /// - Returns: The symbol's entry (without its length), the code's length, and whether it's a symbol's
        ///   (`false` only for ``OutOfRangeCodes/invalid``).
        @export(implementation) @inline(__always)
        public func decode(
            _ window: UInt64, from firstLength: Int, outOfRange: OutOfRangeCodes
        ) -> (entry: Entry, length: Int, valid: Bool) {
            precondition(UInt(bitPattern: firstLength &- 1) < UInt(bitPattern: maximumLength), "A length outside the code")
            // Unsafe: loads of limits, offsets, and entries. Safe: lengths stay within 1 through `maximumLength`
            // (below 32); the place is checked against the view's count (and the used count), or replaced by 0 (`symbolCount` >= 1).
            let next = window &>> 32
            var length = firstLength
            while length < maximumLength, unsafe next >= limits[length] {
                length &+= 1
            }
            let place = unsafe offsets[length] &+ Int(truncatingIfNeeded: next &>> UInt64(truncatingIfNeeded: 32 &- length))
            switch outOfRange {
            case .firstPlace:
                let inRange = UInt(bitPattern: place) < UInt(bitPattern: symbolCount)
                return (unsafe entries[inRange ? place : 0], length, true)
            case .invalid:
                // Bounded by the view too: memory no build wrote, or a build of more symbols, can't send it past the
                // entries.
                let inRange = UInt(bitPattern: place) < UInt(bitPattern: unsafe offsets[0])
                    && UInt(bitPattern: place) < UInt(bitPattern: symbolCount)
                return (unsafe entries[inRange ? place : 0], length, inRange)
            }
        }
    }
}
