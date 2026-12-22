internal import Bytes

// RAR 2.9's LZ blocks: tables (unrar's `ReadTables30`) and the symbol loop (`Unpack29`'s LZ half).
//
// Main symbols: 0–255 literals; 256 the end of a block (then `1`: new tables follow; `00`: the file ends; `01`: it
// ends and the next solid file starts with new tables); 257 a filter's code; 258 the last match again; 259–262 a
// previous distance with a length from the repeat table; 263–270 a length-2 match at a short distance; 271–298 a length
// slot, then a distance slot whose low 4 bits come from the low-distance table (symbol 16: the last low bits, 16 times).
//
// Derived from unrar's `unpack30.cpp`. The unRAR licence: "UnRAR source code may be used in any software to handle RAR
// archives without limitations free of charge, but cannot be used to develop RAR (WinRAR) compatible archiver and to
// re-create RAR compression algorithm, which is proprietary. Distribution of modified UnRAR source code in separate
// form or as a part of other software is permitted, provided that full text of this paragraph, starting from "UnRAR
// source code" words, is included in license, or in documentation if license is not available, and in source code
// comments of resulting package."

extension RAR4Decoder {
    /// unrar's `LDecode` and `LBits`: lengths' bases (from 0) and extra bits, by slot.
    /// The bytes a block (or a file's first, what's left of the file) needs for its main table to get literal pairs.
    static var pairsMinimum: Int { 64 << 10 }

    static func lengthSlot(_ slot: Int) -> (base: Int, extra: Int) {
        guard slot >= 8 else { return (slot, 0) }
        let extra = slot / 4 &- 1
        return ((4 | (slot & 3)) &<< extra, extra)
    }

    /// A main symbol's entry.
    static func mainEntry(_ symbol: Int) -> CodeEntry {
        switch symbol {
        case ..<256: return CodeEntry(kind: .symbol, length: 0, payload: symbol)
        case 256, 257: return CodeEntry(kind: .filter, length: 0, payload: symbol &- 256)
        case 258: return CodeEntry(kind: .repeatLast, length: 0, payload: 0)
        case ..<263: return CodeEntry(kind: .repeatDistance, length: 0, payload: symbol &- 259)
        case ..<271:
            // A short distance (unrar's `SDDecode`, `SDBits`): 4 past the payload's base, so payloads 0–3 stay the
            // previous distances'.
            let slot = symbol &- 263
            let (base, extra) = switch slot {
            case 0: (0, 2)
            case 1: (4, 2)
            case 2: (8, 3)
            case 3: (16, 4)
            case 4: (32, 5)
            case 5: (64, 6)
            case 6: (128, 6)
            default: (192, 6)
            }
            return CodeEntry(kind: .repeatDistance, length: 0, extra: extra, payload: 4 &+ base &+ 1)
        default:
            let (base, extra) = lengthSlot(symbol &- 271)
            return CodeEntry(kind: .length, length: 0, extra: extra, payload: base &+ 3)
        }
    }

    /// A distance slot's entry: the slot, its extra bits (unrar's `DBits`).
    static func distanceEntry(_ slot: Int) -> CodeEntry {
        let extra = switch slot {
        case ..<4: 0
        case ..<34: slot / 2 &- 1
        case ..<48: 16
        default: 18
        }
        return CodeEntry(kind: .symbol, length: 0, extra: extra, payload: slot)
    }

    /// A repeat-length slot's entry.
    static func repeatEntry(_ slot: Int) -> CodeEntry {
        let (base, extra) = lengthSlot(slot)
        return CodeEntry(kind: .length, length: 0, extra: extra, payload: base &+ 2)
    }

    static func plainEntry(_ symbol: Int) -> CodeEntry { CodeEntry(kind: .symbol, length: 0, payload: symbol) }

    // MARK: Tables

    /// Reads tables (unrar's `ReadTables30`), byte-aligned at the reader.
    ///
    /// - Returns: Whether they were read; `false` where unrar's fails and ends the file (a repeat at the first length,
    ///   or the reader past the data).
    /// - Throws: ``BytesError/limitExceeded`` for a PPMd model larger than `ppmdLimit`.
    mutating func readTables() throws(BytesError) -> Bool {
        // Unsafe: the staging area. Safe: `continuePending` staged the tables' input, or the input's end, and the
        // reader is checked against the data before each length (the slack past it is zeros).
        let staging = unsafe staging, oldTable = unsafe oldTable
        // unrar checks the reader before aligning it: aligned one byte past the data, it still resets the low distance
        // and the old table (reading zeros) before it fails.
        guard bits.bitPosition &>> 3 <= stagingData else { return false }
        let start = (bits.bitPosition &+ 7) & ~7
        unsafe bits.seek(toBitPosition: start, from: staging)
        unsafe bits.refill(from: staging)
        let flags = bits.peek(bitCount: 2)
        if flags & 2 != 0 {
            // A PPMd block (`RAR4Decoder+PPMd.swift`).
            return try startPPMdBlock()
        }
        ppm.active = false
        previousLowDistance = 0
        lowDistanceRepeats = 0
        if flags & 1 == 0 {
            // Unsafe: the old table. Safe: `tableSymbols` bytes.
            unsafe oldTable.initialize(repeating: 0, count: Self.tableSymbols)
        }
        bits.consume(bitCount: 2)
        var levels = InlineArray<20, UInt8>(repeating: 0)
        var index = 0
        while index < Self.levelSymbols {
            if bits.bitCount < 16 { unsafe bits.refill(from: staging) }
            let length = UInt8(bits.read(bitCount: 4))
            if length == 15 {
                let zeros = Int(bits.read(bitCount: 4))
                if zeros == 0 {
                    levels[index] = 15
                    index &+= 1
                } else {
                    var run = zeros &+ 2
                    while run > 0 && index < Self.levelSymbols {
                        levels[index] = 0
                        index &+= 1
                        run &-= 1
                    }
                }
            } else {
                levels[index] = length
                index &+= 1
            }
        }
        let level = levelTable
        levels.span.withUnsafeBufferPointer { lengths in
            unsafe level.build(lengths: lengths.baseAddress!, entry: Self.plainEntry)
        }
        let total = Self.tableSymbols
        var lengths = InlineArray<404, UInt8>(repeating: 0)
        index = 0
        while index < total {
            if bits.bitCount < 32 { unsafe bits.refill(from: staging) }
            guard bits.bitPosition &>> 3 <= stagingData else { return false }
            var entry = unsafe CodeEntry(raw: level.primary[Int(bits.peek(bitCount: level.bits))])
            if entry.kindBits == CodeEntry.Kind.long.rawValue {
                entry = level.decodeLong(bits.bits)
            }
            bits.consume(bitCount: entry.bitCount)
            let number = entry.payload
            if number < 16 {
                // Unsafe: the old table. Safe: `index` < `tableSymbols`.
                lengths[index] = UInt8((number &+ Int(unsafe oldTable[index])) & 15)
                index &+= 1
            } else if number < 18 {
                let run = number == 16 ? Int(bits.read(bitCount: 3)) &+ 3 : Int(bits.read(bitCount: 7)) &+ 11
                guard index > 0 else { return false }
                let previous = lengths[index &- 1]
                var left = run
                while left > 0 && index < total {
                    lengths[index] = previous
                    index &+= 1
                    left &-= 1
                }
            } else {
                let run = number == 18 ? Int(bits.read(bitCount: 3)) &+ 3 : Int(bits.read(bitCount: 7)) &+ 11
                var left = run
                while left > 0 && index < total {
                    lengths[index] = 0
                    index &+= 1
                    left &-= 1
                }
            }
        }
        tablesRead = true
        guard bits.bitPosition &>> 3 <= stagingData else { return false }
        // Literal pairs cost a pass over the main lookup (2,048 entries): worth it for long blocks only. Judged by the
        // last block (blocks of a file tend alike), or for a file's first by what's left of it (unknown sizes get them).
        let pairs = tablePosition < 0
            ? fileSize.map { $0 &- fileWritten >= Self.pairsMinimum } ?? true
            : (position &- tablePosition) & mask >= Self.pairsMinimum
        tablePosition = position
        let main = mainTable, distance = distanceTable, low = lowDistanceTable, repeats = repeatTable
        lengths.span.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            // Unsafe: the four tables' lengths, consecutive in `buffer`, and the old table. Safe: all `total` of them
            // are there.
            unsafe main.build(lengths: base, pairs: pairs, entry: Self.mainEntry)
            unsafe distance.build(lengths: base + Self.mainSymbols, entry: Self.distanceEntry)
            unsafe low.build(lengths: base + Self.mainSymbols + Self.distanceSymbols, entry: Self.plainEntry)
            unsafe repeats.build(
                lengths: base + Self.mainSymbols + Self.distanceSymbols + Self.lowDistanceSymbols, entry: Self.repeatEntry
            )
            unsafe oldTable.update(from: base, count: total)
        }
        return true
    }

    // MARK: The symbol loop

    /// Symbols until the read border, the write border, the last `windowMargin` bytes of the window, or a symbol that
    /// needs `decode`'s attention (an end of block, a filter's code). As 7-Zip's loop: the state the common symbols use
    /// in registers, the rest in `self`.
    @inline(never)
    mutating func decodeFast() throws(BytesError) {
        // Unsafe: the staging area, the window, and the tables' lookups as raw pointers for the loop. Safe: reads stay
        // within the staged data plus its slack (the read border), lookups within their tables (indices of their
        // widths), writes below `windowSize` less the margin plus the slack past it.
        let staging = unsafe staging, window = unsafe windowBase, bases = unsafe distanceBases
        let main = mainTable, distance = distanceTable, low = lowDistanceTable, repeats = repeatTable
        let mainLookup = unsafe main.primary, distanceLookup = unsafe distance.primary
        let lowLookup = unsafe low.primary, repeatLookup = unsafe repeats.primary
        let windowSize = windowSize, safeWindow = windowSize &- Self.windowMargin
        var bits = bits
        var position = position
        var (d0, d1, d2, d3) = distances
        var lastLength = lastLength
        var windowDone = firstWindowDone
        var lowRepeats = lowDistanceRepeats, previousLow = previousLowDistance
        defer {
            self.bits = bits
            self.position = position
            distances = (d0, d1, d2, d3)
            self.lastLength = lastLength
            firstWindowDone = windowDone
            lowDistanceRepeats = lowRepeats
            previousLowDistance = previousLow
        }
        let border = stagingData &- Self.symbolInput
        var room = (written &- position) & mask
        if room == 0 { room = windowSize }
        // Stops where the write border is a match away (unrar's check before each symbol), or the window's end is.
        let limit = min(position &+ room &- Self.maximumMatch, safeWindow)
        // Each symbol ends with the next symbol's entry looked up, then one refill (at least 45 bits valid after a
        // literal or a pair; after other symbols, the bits past `bitCount` that an unchecked refill leaves the
        // stream's, below): the refill's load, `rev`, and shift leave the dependent chain from one lookup to the next.
        // Unsafe: 8 bytes of staged input, before the loop's check. Safe: `decode` calls this only with `nextByte`
        // before the read border (`stagingData - symbolInput`), so the 8 bytes are staged data.
        unsafe bits.refill(from: staging)
        // Unsafe: a lookup entry. Safe: an 11-bit index into the main lookup's 2,048 entries.
        var entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
        symbols: while position < limit && bits.nextByte < border {
            if entry.raw & 0xE0 == 0 {
                bits.consume(bitCount: entry.bitCount)
                // Unsafe: a byte into the window. Safe: `position` < `limit`.
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                position &+= 1
                // Unsafe: a lookup entry. Safe: an index of the lookup's width.
                entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
                // Unsafe: 8 bytes of staged input. Safe: the reader is at most 8 bytes past where the loop's check found
                // it before the read border.
                unsafe bits.refill(from: staging)
                continue
            }
            pair: if entry.kindBits == CodeEntry.Kind.pair.rawValue {
                guard position &+ 1 != limit else {
                    // A pair whose second literal is where the loop stops: the first alone (unrar's border check falls
                    // between them).
                    entry = CodeEntry(kind: .symbol, length: entry.extra, payload: entry.payload & 0xFF)
                    break pair
                }
                bits.consume(bitCount: entry.bitCount)
                // Unsafe: two bytes into the window. Safe: `position` + 1 < `limit`.
                unsafe window.storeBytes(
                    of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self
                )
                position &+= 2
                // Unsafe: a lookup entry. Safe: an index of the lookup's width.
                entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
                // Unsafe: 8 bytes of staged input. Safe: the reader is at most 8 bytes past where the loop's check found
                // it before the read border.
                unsafe bits.refill(from: staging)
                continue
            }
            // Every other symbol ends at the bottom: refilled, then the next entry (a filter leaves the loop first).
            symbol: do {
                if entry.kindBits == CodeEntry.Kind.long.rawValue {
                    entry = main.decodeLong(bits.bits)
                }
                bits.consume(bitCount: entry.bitCount)
                let matchLength: Int
                let matchDistance: Int
                switch entry.kindBits {
                case CodeEntry.Kind.symbol.rawValue:
                    // A literal with a long code. Unsafe: a byte into the window. Safe: `position` < `limit`.
                    unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                    position &+= 1
                    break symbol
                case CodeEntry.Kind.pair.rawValue:
                    // Unsafe: two bytes into the window. Safe: `position` < `limit`, a match's length from its end.
                    unsafe window.storeBytes(
                        of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self
                    )
                    position &+= 2
                    break symbol
                case CodeEntry.Kind.length.rawValue:
                    let (length, value) = unsafe Self.lengthAndDistance(
                        entry, &bits, staging: staging, bases: bases, distance: distance, distanceLookup: distanceLookup,
                        low: low, lowLookup: lowLookup, lowRepeats: &lowRepeats, previousLow: &previousLow
                    )
                    (d3, d2, d1, d0) = (d2, d1, d0, value)
                    matchLength = length
                    matchDistance = value
                case CodeEntry.Kind.repeatDistance.rawValue:
                    if entry.payload >= 4 {
                        // A short distance, length 2.
                        matchDistance = entry.payload &- 4 &+ Int(bits.read(bitCount: entry.extra))
                        (d3, d2, d1, d0) = (d2, d1, d0, matchDistance)
                        matchLength = 2
                    } else {
                        switch entry.payload {
                        case 0: matchDistance = d0
                        case 1: matchDistance = d1; d1 = d0
                        case 2: matchDistance = d2; d2 = d1; d1 = d0
                        default: matchDistance = d3; d3 = d2; d2 = d1; d1 = d0
                        }
                        d0 = matchDistance
                        var lengthEntry = unsafe CodeEntry(raw: repeatLookup[Int(bits.peek(bitCount: Self.repeatBits))])
                        if lengthEntry.kindBits == CodeEntry.Kind.long.rawValue {
                            lengthEntry = repeats.decodeLong(bits.bits)
                        }
                        bits.consume(bitCount: lengthEntry.bitCount)
                        matchLength = lengthEntry.payload &+ Int(bits.read(bitCount: lengthEntry.extra))
                    }
                case CodeEntry.Kind.repeatLast.rawValue:
                    guard lastLength != 0 else { break symbol }
                    matchLength = lastLength
                    matchDistance = d0
                    // (The length stays the last.)
                    let start = position
                    position = unsafe RAR5Decoder.copy(
                        window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
                        safeWindow: safeWindow, windowDone: windowDone
                    )
                    if position < start { windowDone = true }
                    break symbol
                case CodeEntry.Kind.filter.rawValue:
                    bits = special(entry.payload, bits)
                    break symbols
                default:
                    throw .invalidValue
                }
                lastLength = matchLength
                if matchDistance <= position {
                    // Unsafe: 16-byte moves within the window. Safe: the match ends before the window's margin (`limit`),
                    // and the overrun and the history after the match are within the slack.
                    let saved = unsafe RAR5Decoder.history(window, after: position &+ matchLength, windowDone)
                    unsafe LZCopy.match(window + position, offset: matchDistance, count: matchLength)
                    unsafe RAR5Decoder.restore(saved, window, after: position &+ matchLength, windowDone)
                    position &+= matchLength
                } else {
                    let start = position
                    position = unsafe Self.copyFar(
                        window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
                        windowDone: windowDone
                    )
                    if position < start { windowDone = true }
                }
            }
            // The next entry before the refill here too: an unchecked refill leaves all 64 bits the stream's, and a
            // symbol consumes at most 38 after the last (the main code, the length's extra bits, the distance's code and
            // its extra bits below 4), so at least 26 are the stream's even where `bitCount` says fewer. Unsafe: a lookup
            // entry and 8 bytes of staged input. Safe: an index of the lookup's width; the reader is at most a symbol's
            // input past the read border (`symbolInput` before the data's end).
            entry = unsafe CodeEntry(raw: mainLookup[Int(bits.bits &>> UInt64(64 &- Self.mainBits))])
            // Unsafe: a fresh read of staged bytes, debug only. Safe: as `RAR5Decoder.streamBits` says.
            assert(
                unsafe RAR5Decoder.streamBits(staging, at: bits.bitPosition, count: Self.mainBits)
                    == bits.bits &>> UInt64(64 &- Self.mainBits),
                "the lookahead past bitCount isn't the stream's"
            )
            unsafe bits.refill(from: staging)
        }
    }

    /// A match from before `position`'s place in the window: from the window's end (once it has wrapped), else zeros.
    @unsafe @inline(never)
    static func copyFar(
        _ window: UnsafeMutableRawPointer, at position: Int, length: Int, distance: Int, windowSize: Int, windowDone: Bool
    ) -> Int {
        unsafe RAR5Decoder.copy(
            window, at: position, length: length, distance: distance, windowSize: windowSize,
            safeWindow: windowSize &- windowMargin, windowDone: windowDone
        )
    }

    /// A length slot's match: its length (with the bonus far distances earn) and distance, after the main code (at
    /// least 36 bits left in `bits`).
    @unsafe @inline(__always)
    static func lengthAndDistance(
        _ entry: CodeEntry, _ bits: inout BitRegister<MostSignificantFirst>, staging: UnsafeMutableRawPointer,
        bases: UnsafeMutablePointer<UInt32>, distance: RARCodeTable, distanceLookup: UnsafeMutablePointer<UInt32>,
        low: RARCodeTable, lowLookup: UnsafeMutablePointer<UInt32>, lowRepeats: inout Int, previousLow: inout Int
    ) -> (Int, Int) {
        var length = entry.payload &+ Int(bits.read(bitCount: entry.extra))
        // Unsafe: lookups in the distance tables and the bases. Safe: indices of the tables' widths; slots < 60.
        var slotEntry = unsafe CodeEntry(raw: distanceLookup[Int(bits.peek(bitCount: distanceBits))])
        if slotEntry.kindBits == CodeEntry.Kind.long.rawValue {
            slotEntry = distance.decodeLong(bits.bits)
        }
        bits.consume(bitCount: slotEntry.bitCount)
        let slot = slotEntry.payload, extra = slotEntry.extra
        var value = Int(unsafe bases[slot]) &+ 1
        if slot > 9 {
            unsafe bits.refill(from: staging)
            if extra > 4 {
                value &+= Int(bits.read(bitCount: extra &- 4)) &<< 4
            }
            if lowRepeats > 0 {
                lowRepeats &-= 1
                value &+= previousLow
            } else {
                var lowEntry = unsafe CodeEntry(raw: lowLookup[Int(bits.peek(bitCount: lowDistanceBits))])
                if lowEntry.kindBits == CodeEntry.Kind.long.rawValue {
                    lowEntry = low.decodeLong(bits.bits)
                }
                bits.consume(bitCount: lowEntry.bitCount)
                let lowValue = lowEntry.payload
                if lowValue == 16 {
                    lowRepeats = 15
                    value &+= previousLow
                } else {
                    value &+= lowValue
                    previousLow = lowValue
                }
            }
        } else {
            value &+= Int(bits.read(bitCount: extra))
        }
        length &+= (value >= 0x2000 ? 1 : 0) &+ (value >= 0x40000 ? 1 : 0)
        return (length, value)
    }

    /// Symbol 256 or 257 (`which` 0 or 1): the end of a block (unrar's `ReadEndOfBlock`), or a filter's code's first
    /// byte and length (`ReadVMCode`), the code itself left to `decode`.
    ///
    /// - Returns: The bit reader past what it read. (Taken and returned by value: an `inout` reader would live in
    ///   memory for the whole symbol loop.)
    @inline(never)
    mutating func special(_ which: Int, _ bits: BitRegister<MostSignificantFirst>) -> BitRegister<MostSignificantFirst> {
        var bits = bits
        // Unsafe: a refill from the staging area. Safe: the read border leaves 30 bytes staged.
        unsafe bits.refill(from: staging)
        if which == 0 {
            // "1": new tables here. "00": the file ends. "01": it ends, new tables at the next file's start.
            if bits.read(bitCount: 1) == 1 {
                tablesRead = false
                pending = .tables
            } else {
                tablesRead = bits.read(bitCount: 1) == 0
                fileDone = true
            }
            return bits
        }
        let first = Int(bits.read(bitCount: 8))
        var length = (first & 7) &+ 1
        if length == 7 {
            length = Int(bits.read(bitCount: 8)) &+ 7
        } else if length == 8 {
            length = Int(bits.read(bitCount: 16))
        }
        if length == 0 {
            fileDone = true
            return bits
        }
        codeFirstByte = first
        codeLength = length
        codeRead = 0
        pending = .code
        return bits
    }

    /// One symbol, every case handled: at the write border (unrar decodes the symbol after its write-out whatever the
    /// room), near the input's end, and at the window's end (matches wrap).
    @inline(never)
    mutating func decodeOne() throws(BytesError) {
        // Unsafe: as `decodeFast`'s, writes within the window plus its slack (or wrapping).
        let staging = unsafe staging, window = unsafe windowBase, bases = unsafe distanceBases
        let main = mainTable, distance = distanceTable, low = lowDistanceTable, repeats = repeatTable
        let mainLookup = unsafe main.primary, distanceLookup = unsafe distance.primary
        let lowLookup = unsafe low.primary, repeatLookup = unsafe repeats.primary
        let windowSize = windowSize, safeWindow = windowSize &- Self.windowMargin
        unsafe bits.refill(from: staging)
        var entry = unsafe CodeEntry(raw: mainLookup[Int(bits.peek(bitCount: Self.mainBits))])
        if entry.kindBits == CodeEntry.Kind.long.rawValue {
            entry = main.decodeLong(bits.bits)
        } else if entry.kindBits == CodeEntry.Kind.pair.rawValue {
            entry = CodeEntry(kind: .symbol, length: entry.extra, payload: entry.payload & 0xFF)
        }
        bits.consume(bitCount: entry.bitCount)
        var matchLength = 0
        var matchDistance = 0
        switch entry.kindBits {
        case CodeEntry.Kind.symbol.rawValue:
            // Unsafe: a byte into the window. Safe: `position` < `windowSize` (`decode` wrapped it).
            unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
            position &+= 1
            return
        case CodeEntry.Kind.length.rawValue:
            let (length, value) = unsafe Self.lengthAndDistance(
                entry, &bits, staging: staging, bases: bases, distance: distance, distanceLookup: distanceLookup,
                low: low, lowLookup: lowLookup, lowRepeats: &lowDistanceRepeats, previousLow: &previousLowDistance
            )
            distances = (value, distances.0, distances.1, distances.2)
            matchLength = length
            matchDistance = value
            lastLength = length
        case CodeEntry.Kind.repeatDistance.rawValue:
            if entry.payload >= 4 {
                matchDistance = entry.payload &- 4 &+ Int(bits.read(bitCount: entry.extra))
                distances = (matchDistance, distances.0, distances.1, distances.2)
                matchLength = 2
            } else {
                var (d0, d1, d2, d3) = distances
                switch entry.payload {
                case 0: matchDistance = d0
                case 1: matchDistance = d1; d1 = d0
                case 2: matchDistance = d2; d2 = d1; d1 = d0
                default: matchDistance = d3; d3 = d2; d2 = d1; d1 = d0
                }
                d0 = matchDistance
                distances = (d0, d1, d2, d3)
                var lengthEntry = unsafe CodeEntry(raw: repeatLookup[Int(bits.peek(bitCount: Self.repeatBits))])
                if lengthEntry.kindBits == CodeEntry.Kind.long.rawValue {
                    lengthEntry = repeats.decodeLong(bits.bits)
                }
                bits.consume(bitCount: lengthEntry.bitCount)
                matchLength = lengthEntry.payload &+ Int(bits.read(bitCount: lengthEntry.extra))
            }
            lastLength = matchLength
        case CodeEntry.Kind.repeatLast.rawValue:
            guard lastLength != 0 else { return }
            matchLength = lastLength
            matchDistance = distances.0
        case CodeEntry.Kind.filter.rawValue:
            bits = special(entry.payload, bits)
            return
        default:
            throw .invalidValue
        }
        let start = position
        position = unsafe RAR5Decoder.copy(
            window, at: position, length: matchLength, distance: matchDistance, windowSize: windowSize,
            safeWindow: safeWindow, windowDone: firstWindowDone
        )
        if position < start { firstWindowDone = true }
    }
}
