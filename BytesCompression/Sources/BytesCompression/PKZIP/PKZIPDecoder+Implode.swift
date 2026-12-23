internal import Bytes

// Implode (method 6): LZ77 over 4 or 8 KiB, coded with two or three Huffman codes sent once, at the start.
//
// The codes: the literals' (256 symbols, if there is one), the match lengths' (64), and the distances' (64). Each is a byte,
// how many bytes follow less 1, then those bytes, each a run of symbols: its count less 1 in the high four bits, their code
// length less 1 in the low four. Codes are assigned by length, then by symbol, from all ones down: a canonical code with its
// bits inverted, read from the code's most significant bit.
//
// Then the symbols, each after a bit. 1: a literal, by its code or as 8 bits. 0: a match: its distance's low 6 bits (7 for the
// 8 KiB window), the rest by the distances' code, then its length's code; length symbol 63 is followed by 8 bits to add.
// The shortest match is 3 bytes with a literal code and 2 without. Before the stream's start are zeros.

extension PKZIPDecoder {
    static var literalBits: Int { 11 }
    static var matchBits: Int { 9 }
    /// Each table's root, and the most its subtables take: one for each symbol, as wide as what's left of the longest code.
    static var literalEntries: Int { 1 << literalBits + 256 << (16 - literalBits) }
    static var matchEntries: Int { 1 << matchBits + 64 << (16 - matchBits) }

    /// The shortest match, which length symbol 0 is.
    static func minimumLength(has8KWindow: Bool, hasLiteralTree: Bool, isPKZIP101: Bool) -> Int {
        (isPKZIP101 ? has8KWindow : hasLiteralTree) ? 3 : 2
    }

    /// A table's entry, in 32 bits: what its symbol takes (its code, and a literal's flag) in bits 0–4, how many extra bits
    /// follow in 8–11, and its value from bit 16. A link has bit 7 set, its subtable's index width in 0–4, and its place from 16.
    static func entry(_ value: Int, bitCount: Int, extra: Int = 0) -> UInt32 {
        UInt32(truncatingIfNeeded: value &<< 16 | extra &<< 8 | bitCount)
    }

    /// Decodes from `start` until the cursor reaches `limit` or the input ends.
    @unsafe
    mutating func explode(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int
    ) throws(BytesError) -> Run {
        guard case let .implode(has8KWindow, hasLiteralTree, hasPKZIP101Lengths) = coding else { preconditionFailure("Implode's coding") }
        // Unsafe: the input's and the window's memory, and the tables'. Safe: passed on with the bounds given; the tables are
        // regions laid out for them, built before they're used.
        var run = start
        let minimum = Self.minimumLength(has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, isPKZIP101: hasPKZIP101Lengths)
        while headerLeft > 0 {
            guard try unsafe readCode(input, count, at: &run.position, has8KWindow: has8KWindow, minimum: minimum) else { return run }
            headerLeft &-= 1
        }
        let tables = unsafe Tables(
            literals: UnsafePointer(workspace.pointer(Layout.literals, as: UInt32.self)),
            lengths: UnsafePointer(workspace.pointer(Layout.lengths, as: UInt32.self)),
            distances: UnsafePointer(workspace.pointer(Layout.distances, as: UInt32.self)), lowBits: has8KWindow ? 7 : 6
        )
        run = hasLiteralTree
            ? unsafe Self.explodeCoded(input, count, from: run, window, limit: limit, tables)
            : unsafe Self.explodePlain(input, count, from: run, window, limit: limit, tables)
        guard run.cursor < limit else { return run }
        return unsafe Self.explodeCarefully(input, count, from: run, window, limit: limit, tables, hasLiteralTree: hasLiteralTree)
    }

    /// Reads the next code, at a byte boundary, and builds its table.
    ///
    /// - Returns: `false`, the position unmoved, if the input ends in it: it's read again from its start.
    @unsafe
    private mutating func readCode(
        _ input: UnsafeRawPointer, _ count: Int, at position: inout Int, has8KWindow: Bool, minimum: Int
    ) throws(BytesError) -> Bool {
        // Unsafe: loads of the input, stores of the lengths, and the tables as spans. Safe: loads are checked against `count`,
        // stores against the code's symbols (256 at most, which the region holds), and a table's region holds the entries said.
        let first = position &>> 3
        let symbolCount = headerLeft == 3 ? 256 : 64
        guard first < count else { return false }
        let runs = Int(unsafe input.load(fromByteOffset: first, as: UInt8.self)) &+ 1
        guard runs <= symbolCount else { throw .invalidValue }
        let lengths = unsafe workspace.pointer(Layout.codeLengths, as: UInt8.self)
        var filled = 0
        for index in 1...runs {
            guard first &+ index < count else { return false }
            let byte = unsafe input.load(fromByteOffset: first &+ index, as: UInt8.self)
            let repeats = Int(byte &>> 4) &+ 1
            guard filled &+ repeats <= symbolCount else { throw .invalidValue }
            unsafe (lengths + filled).update(repeating: byte & 15 &+ 1, count: repeats)
            filled &+= repeats
        }
        guard filled == symbolCount else { throw .invalidValue }
        let codeLengths = unsafe Span(_unsafeStart: UnsafePointer(lengths), count: symbolCount)
        let link = { (place: Int, bits: Int) in Self.entry(place, bitCount: bits) | 0x80 }
        switch headerLeft {
        case 3:
            var table = unsafe MutableSpan(_unsafeStart: workspace.pointer(Layout.literals, as: UInt32.self), count: Self.literalEntries)
            _ = try HuffmanTable.build(
                codeLengths: codeLengths, bitOrder: .leastSignificantFirst, rootBits: Self.literalBits, allowingIncomplete: false,
                into: &table, invalid: 0, symbol: { Self.entry($0, bitCount: $1 &+ 1) }, subtable: link
            )
        case 2:
            var table = unsafe MutableSpan(_unsafeStart: workspace.pointer(Layout.lengths, as: UInt32.self), count: Self.matchEntries)
            _ = try HuffmanTable.build(
                codeLengths: codeLengths, bitOrder: .leastSignificantFirst, rootBits: Self.matchBits, allowingIncomplete: false,
                into: &table, invalid: 0, symbol: { Self.entry($0 &+ minimum, bitCount: $1, extra: $0 == 63 ? 8 : 0) }, subtable: link
            )
        default:
            let lowBits = has8KWindow ? 7 : 6
            var table = unsafe MutableSpan(_unsafeStart: workspace.pointer(Layout.distances, as: UInt32.self), count: Self.matchEntries)
            _ = try HuffmanTable.build(
                codeLengths: codeLengths, bitOrder: .leastSignificantFirst, rootBits: Self.matchBits, allowingIncomplete: false,
                into: &table, invalid: 0, symbol: { Self.entry($0 &<< lowBits &+ 1, bitCount: $1) }, subtable: link
            )
        }
        position = (first &+ 1 &+ runs) &<< 3
        return true
    }

    // MARK: Symbols

    @unsafe
    struct Tables {
        let literals: UnsafePointer<UInt32>
        let lengths: UnsafePointer<UInt32>
        let distances: UnsafePointer<UInt32>
        /// A distance's bits before its code.
        let lowBits: Int
    }

    /// The entry of the code `inverted` starts with: the stream's next bits, each inverted, the first at bit 0.
    @unsafe @inline(__always)
    private static func lookup(_ table: UnsafePointer<UInt32>, rootBits: Int, _ inverted: UInt64) -> UInt32 {
        // Unsafe: loads of the table. Safe: the root holds every index of its width, and a link's place and width are its
        // subtable's, as the build made it: codes are complete, so every entry is one or the other.
        let entry = unsafe table[Int(truncatingIfNeeded: inverted & (1 &<< UInt64(rootBits) &- 1))]
        if likely(entry & 0x80 == 0) { return entry }
        let index = inverted &>> UInt64(rootBits) & (1 &<< UInt64(truncatingIfNeeded: entry & 31) &- 1)
        return unsafe table[Int(truncatingIfNeeded: entry &>> 16) &+ Int(truncatingIfNeeded: index)]
    }

    /// ``decode(_:_:from:_:limit:_:hasLiteralTree:isCareful:)`` for streams with a literal code, away from the ends.
    @unsafe @inline(never)
    private static func explodeCoded(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int, _ tables: Tables
    ) -> Run {
        unsafe decode(input, count, from: start, window, limit: limit, tables, hasLiteralTree: true, isCareful: false)
    }

    /// The same for streams without one.
    @unsafe @inline(never)
    private static func explodePlain(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int, _ tables: Tables
    ) -> Run {
        unsafe decode(input, count, from: start, window, limit: limit, tables, hasLiteralTree: false, isCareful: false)
    }

    /// The same for both, up to the ends.
    @unsafe @inline(never)
    private static func explodeCarefully(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int, _ tables: Tables,
        hasLiteralTree: Bool
    ) -> Run {
        unsafe decode(input, count, from: start, window, limit: limit, tables, hasLiteralTree: hasLiteralTree, isCareful: true)
    }

    /// The symbol loop. Careful, it goes on until the cursor reaches `limit` or a symbol runs past the input; else it stops
    /// where an iteration could do either. `hasLiteralTree` and `isCareful` are constants, but for the careful loop's first.
    ///
    /// The bits, for a refill's 56: three literals take 17 each at most, 51; a match, after a refill of its own if a literal
    /// came first, 1 + 7 + 16 + 16 + 8, 48.
    @unsafe @inline(__always)
    private static func decode(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int, _ tables: Tables,
        hasLiteralTree: Bool, isCareful: Bool
    ) -> Run {
        // Unsafe: loads of the input, table lookups, window stores and copies. Safe: a fast iteration starts with `fastInput`
        // bytes after the next to load, and the careful loop's refills are bounded; the cursor starts below `limit`, which
        // leaves the longest symbol and a copy's overrun; a match reaches back no more than the history the window keeps.
        let lastInput = count &- fastInput
        let last = isCareful ? limit : limit &- 2
        guard isCareful || start.position &>> 3 <= lastInput, start.cursor < last else { return start }
        let lowBits = unsafe tables.lowBits
        let literals = unsafe tables.literals, lengths = unsafe tables.lengths, distances = unsafe tables.distances
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: start.position &>> 3)
        var cursor = start.cursor
        @inline(__always) func refill(_ bits: inout BitRegister<LeastSignificantFirst>) {
            if isCareful { unsafe bits.refill(from: input, byteCount: count) } else { unsafe bits.refill(from: input) }
        }
        @inline(__always) func literal(_ bits: inout BitRegister<LeastSignificantFirst>, at cursor: Int) {
            if hasLiteralTree {
                let entry = unsafe lookup(literals, rootBits: literalBits, ~bits.bits &>> 1)
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry &>> 16), toByteOffset: cursor, as: UInt8.self)
                bits.consume(bitCount: Int(truncatingIfNeeded: entry & 31))
            } else {
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: bits.bits &>> 1), toByteOffset: cursor, as: UInt8.self)
                bits.consume(bitCount: 9)
            }
        }
        refill(&bits)
        bits.consume(bitCount: start.position & 7)
        while cursor < last, isCareful || bits.nextByte <= lastInput {
            let mark = bits
            refill(&bits)
            if bits.bits & 1 != 0 {
                literal(&bits, at: cursor)
                if isCareful {
                    guard bits.bitPosition <= count &<< 3 else { return Run(position: mark.bitPosition, cursor: cursor) }
                    cursor &+= 1
                    continue
                }
                cursor &+= 1
                if bits.bits & 1 != 0 {
                    literal(&bits, at: cursor)
                    cursor &+= 1
                    if bits.bits & 1 != 0 {
                        literal(&bits, at: cursor)
                        cursor &+= 1
                        continue
                    }
                }
                refill(&bits)
            }
            bits.consume(bitCount: 1)
            let low = Int(truncatingIfNeeded: bits.read(bitCount: lowBits))
            let high = unsafe lookup(distances, rootBits: matchBits, ~bits.bits)
            bits.consume(bitCount: Int(truncatingIfNeeded: high & 31))
            let entry = unsafe lookup(lengths, rootBits: matchBits, ~bits.bits)
            bits.consume(bitCount: Int(truncatingIfNeeded: entry & 31))
            let length = Int(truncatingIfNeeded: entry &>> 16) &+ Int(truncatingIfNeeded: bits.read(bitCount: Int(truncatingIfNeeded: entry &>> 8 & 15)))
            if isCareful {
                guard bits.bitPosition <= count &<< 3 else { return Run(position: mark.bitPosition, cursor: cursor) }
            }
            unsafe LZCopy.match(window + cursor, offset: Int(truncatingIfNeeded: high &>> 16) &+ low, count: length)
            cursor &+= length
        }
        return Run(position: bits.bitPosition, cursor: cursor)
    }
}
