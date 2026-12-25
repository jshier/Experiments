internal import Bytes

/// Finds where a text's tokens start, 64 bytes at a time and without a branch on what they are (Langdale and Lemire, "Parsing Gigabytes of JSON per Second",
/// 2019: simdjson's first stage).
///
/// Each block's bytes become masks of 64 bits: quotes, backslashes, brackets with commas and colons, blanks, control characters. Arithmetic on them tells the
/// quotes that are escaped, what's inside strings, and where words and numbers start. The tokens are:
///
/// - `{`, `}`, `[`, `]`, `,`, and `:` outside strings;
/// - both quotes of a string, and between them the backslash of each escape: a string without one is two tokens next to each other;
/// - the first byte of anything else outside strings: a number, a word, or what isn't JSON.
///
/// They're found a chunk at a time, so that the index takes 1 KB of the stack, whatever the text's size.
struct JSONIndexer: ~Copyable, ~Escapable {
    /// The blocks indexed at once, and the room their tokens need: one a byte, and up to seven more places written past the last.
    static var blockCount: Int { 7 }
    static var capacity: Int { 512 }

    private let text: RawSpan
    /// Where the next chunk starts.
    private(set) var offset = 0
    /// 1 if the next block's first byte is escaped by the last one's last.
    private var isEscaped: UInt64 = 0
    /// All ones if the next block starts inside a string.
    private var isInString: UInt64 = 0
    /// 1 if the byte before the next block belongs to a number or a word.
    private var isInScalar: UInt64 = 0

    @_lifetime(copy text)
    init(_ text: RawSpan) { self.text = text }

    var isAtEnd: Bool { offset >= text.byteCount }

    /// Indexes the next chunk of the text.
    ///
    /// - Parameter entries: Room for ``capacity`` tokens, each its offset from the chunk's start.
    /// - Returns: How many there are; `nil` for a control character in a string, a backslash outside one, or a string without its end.
    /// - Precondition: The text isn't at its end. Unsafe: `entries` has to have that room.
    @unsafe @inline(never)
    mutating func next(into entries: UnsafeMutablePointer<UInt16>) -> Int? {
        let start = offset, end = Swift.min(start &+ Self.blockCount &* 64, text.byteCount)
        // (In locals for the loop.)
        var offset = start, count = 0, isEscaped = isEscaped, isInString = isInString, isInScalar = isInScalar, invalid: UInt64 = 0
        while offset < end {
            // (Blanks after the text's end. Whole blocks are loaded here: the other form is a call.)
            let block = Classes(of: end &- offset >= 64 ? text.byteBlock(at: offset) : text.byteBlock(at: offset, padding: 0x20))
            // Escapes: a backslash that isn't escaped escapes the next byte. In a run of them, every other one does: told apart by a subtraction that carries
            // through the run, against the odd bits (simdjson's `json_escape_scanner`).
            let escaped: UInt64, escapes: UInt64
            if block.backslashes == 0 {
                (escaped, escapes, isEscaped) = (isEscaped, 0, 0)
            } else {
                let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA
                let candidates = block.backslashes & ~isEscaped
                let codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
                escaped = codes ^ (block.backslashes | isEscaped)
                escapes = codes & block.backslashes
                isEscaped = escapes &>> 63
            }
            let quotes = block.quotes & ~escaped
            // From each opening quote up to its closing one.
            let strings = quotes.prefixXOR ^ isInString
            isInString = UInt64(bitPattern: Int64(bitPattern: strings) &>> 63)
            invalid |= block.controls & strings | block.backslashes & ~strings
            let scalars = ~(block.structure | block.blanks | strings | quotes)
            let scalarStarts = scalars & ~(scalars &<< 1 | isInScalar)
            isInScalar = scalars &>> 63
            var tokens = block.structure & ~strings | quotes | escapes | scalarStarts

            // The mask as offsets: eight at a time, whether there are as many or not (what's past the last is written over, or never read).
            let tokenCount = tokens.nonzeroBitCount, base = UInt16(truncatingIfNeeded: offset &- start)
            // Unsafe: stores through a pointer. Safe: before a block there are at most as many tokens as bytes before it in the chunk (a mask has a bit a
            // byte), so the last store ends at most seven places past 448.
            var place = unsafe entries + count
            var remaining = tokenCount
            while remaining > 0 {
                for index in 0..<8 {
                    unsafe place[index] = base &+ UInt16(truncatingIfNeeded: tokens.trailingZeroBitCount)
                    tokens &= tokens &- 1
                }
                unsafe place += 8
                remaining &-= 8
            }
            count &+= tokenCount
            offset &+= 64
        }
        self.offset = offset
        self.isEscaped = isEscaped
        self.isInString = isInString
        self.isInScalar = isInScalar
        guard invalid == 0, isInString == 0 || !isAtEnd else { return nil }
        return count
    }
}

extension JSONIndexer {
    /// What 64 bytes are, a bit each.
    struct Classes {
        let quotes, backslashes, structure, blanks, controls: UInt64

        @inline(__always)
        init(of block: ByteBlock) {
            quotes = block.mask { $0.matching(UInt8(ascii: "\"")) }
            backslashes = block.mask { $0.matching(UInt8(ascii: "\\")) }
            controls = block.mask { ByteMatches($0.vector .< SIMD16(repeating: 0x20)) }
            if ByteLanes.isLookupVectorized {
                let classes = ByteBlock(Self.lookup(block.lanes0), Self.lookup(block.lanes1), Self.lookup(block.lanes2), Self.lookup(block.lanes3))
                structure = classes.mask { ByteMatches(($0.vector & SIMD16(repeating: 0x07)) .!= .zero) }
                blanks = classes.mask { ByteMatches(($0.vector & SIMD16(repeating: 0x18)) .!= .zero) }
            } else {
                // Without lookups, comparisons: `[` and `{`, and `]` and `}`, differ in one bit.
                structure = block.mask { lanes in
                    let folded = ByteLanes(lanes.vector | SIMD16(repeating: 0x20))
                    return folded.matching(UInt8(ascii: "{")) | folded.matching(UInt8(ascii: "}"))
                        | lanes.matching(UInt8(ascii: ",")) | lanes.matching(UInt8(ascii: ":"))
                }
                blanks = block.mask { $0.matching(0x20) | $0.matching(0x0A) | $0.matching(0x0D) | $0.matching(0x09) }
            }
        }

        /// Each byte's class, what its two halves' entries have in common: 1 for brackets, 2 for the comma, 4 for the colon, 8 for tab, line feed, and carriage
        /// return, 16 for the space (simdjson's tables), 0 for the rest.
        @inline(__always)
        private static func lookup(_ lanes: ByteLanes) -> SIMD16<UInt8> {
            // `Byte16` literals, in memory order: integer constants always fold (`LESSONS.md`).
            let low: Byte16 = 0x10_00_00_00_00_00_00_00_00_08_0C_01_02_09_00_00
            let high: Byte16 = 0x08_00_12_04_00_01_00_01_00_00_00_00_00_00_00_00
            return ByteLanes(lanes.vector & SIMD16(repeating: 0x0F)).lookup(in: low.vector)
                & ByteLanes(lanes.vector &>> SIMD16(repeating: 4)).lookup(in: high.vector)
        }
    }
}
