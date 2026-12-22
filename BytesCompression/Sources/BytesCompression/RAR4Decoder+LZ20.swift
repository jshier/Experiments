internal import Bytes

// RAR 2.0 and 2.6 (unpack versions 20 and 26) and RAR 1.5 (15): the stream loop the two share (unrar's `Unpack20` and
// `Unpack15` loops, `UnpWriteBuf20`), and 2.0's LZ blocks (`ReadTables20`, `ReadLastTables`, `CopyString20`).
//
// 2.0's main symbols: 0–255 literals; 256 the last match again; 257–260 a previous distance (a ring of four, the
// newest at the pointer) with a length from the repeat table; 261–268 a length-2 match at a short distance; 269 new
// tables; 270–297 a length slot, then a distance slot. Tables (19 level lengths, then 298 + 48 + 28 lengths, or 257 per
// audio channel) add to the last ones, mod 16. Windows are as RAR 2.9's: the dictionary, at least 256 KiB.
//
// Derived from unrar's `unpack20.cpp`. The unRAR licence: "UnRAR source code may be used in any software to handle RAR
// archives without limitations free of charge, but cannot be used to develop RAR (WinRAR) compatible archiver and to
// re-create RAR compression algorithm, which is proprietary. Distribution of modified UnRAR source code in separate
// form or as a part of other software is permitted, provided that full text of this paragraph, starting from "UnRAR
// source code" words, is included in license, or in documentation if license is not available, and in source code
// comments of resulting package."

/// RAR 1.5 and 2.0's stream state, kept across solid files (unrar's `UnpInitData20`, `UnpInitData15`).
struct RAR4LegacyState {
    /// The unpack version (15, 20, 26), or 0 for RAR 2.9.
    var version = 0
    /// unrar's `DestUnpSize`: bytes still to decode, less one (the loop runs while it isn't negative).
    var left = 0
    /// The previous distances, a ring (`OldDist`, `OldDistPtr`), and the last match (`LastDist`, `LastLength`).
    var oldDistances = InlineArray<4, Int>(repeating: -1)
    var oldPointer = 0
    var lastDistance = -1
    var lastLength = 0
    /// 2.0: tables read (`TablesRead2`), an audio block (`UnpAudioBlock`), its channels, the old lengths.
    var tablesRead = false
    var audioBlock = false
    var channels = 1
    var channel = 0
    var channelDelta = 0
    var oldTable = InlineArray<1028, UInt8>(repeating: 0)
    /// 2.0's audio predictors, 24 per channel (`AudioVariables`: K1–K5, D1–D4, LastDelta, Dif[11], ByteCount, LastChar).
    var audio = InlineArray<96, Int>(repeating: 0)
    /// 1.5's adaptive state (`ChSet`, `ChSetA`, `ChSetB`, `ChSetC`, `NToPl`, `NToPlB`, `NToPlC`, the averages).
    var set = InlineArray<256, UInt16>(repeating: 0)
    var setA = InlineArray<256, UInt16>(repeating: 0)
    var setB = InlineArray<256, UInt16>(repeating: 0)
    var setC = InlineArray<256, UInt16>(repeating: 0)
    var place = InlineArray<256, UInt8>(repeating: 0)
    var placeB = InlineArray<256, UInt8>(repeating: 0)
    var placeC = InlineArray<256, UInt8>(repeating: 0)
    var averagePlace = 0, averagePlaceB = 0, averageLength1 = 0, averageLength2 = 0, averageLength3 = 0
    var huffmanCount = 0, buffer60 = 0, maximumDistance3 = 0, huffmanBias = 0, lzBias = 0
    var flags = 0, flagCount = 0, stMode = false, lengthCount = 0
    /// 1.5: the flags are read before the first symbol.
    var flagsPending = false
}

extension RAR4Decoder {
    static let tables20Input = 4096
    static let main20Symbols = 298, distance20Symbols = 48, repeat20Symbols = 28, level20Symbols = 19
    static let audioSymbols = 257, audioBits = 10
    static var audioTableBytes: Int { RARCodeTable.byteCount(bits: audioBits, symbolCount: audioSymbols) }

    var main20Table: RARCodeTable { table(Layout.main, bits: Self.mainBits, symbols: Self.main20Symbols) }
    var distance20Table: RARCodeTable { table(Layout.distance, bits: Self.distanceBits, symbols: Self.distance20Symbols) }
    var repeat20Table: RARCodeTable { table(Layout.repeatLength, bits: Self.repeatBits, symbols: Self.repeat20Symbols) }
    var level20Table: RARCodeTable { table(Layout.level, bits: Self.levelBits, symbols: Self.level20Symbols) }
    func audioTable(_ channel: Int) -> RARCodeTable {
        // Unsafe: the audio tables' memory, made at the first 2.0 file. Safe: four tables of `audioTableBytes`.
        unsafe RARCodeTable(legacyTables.base! + channel &* Self.audioTableBytes, bits: Self.audioBits, symbolCount: Self.audioSymbols)
    }

    /// Starts a RAR 1.5 or 2.0 file after ``reset(for:solid:decodedSize:maximumPPMdMemory:)``'s common part (unrar's `UnpInitData20` and
    /// `UnpInitData15` after `UnpInitData`).
    mutating func resetLegacy(version: Int, solid: Bool, decodedSize: Int?) {
        if unsafe legacyTables.base == nil {
            legacyTables.reserve(4 &* Self.audioTableBytes, zeroed: true)
        }
        legacy.version = version
        legacy.left = (decodedSize ?? Int.max) &- 1
        // unrar's `UnpWriteBuf20` writes everything decoded, past the file's size too.
        fileSize = nil
        if !solid {
            legacy.oldDistances = InlineArray(repeating: -1)
            legacy.oldPointer = 0
            legacy.lastDistance = -1
            legacy.lastLength = 0
            legacy.tablesRead = false
            legacy.audioBlock = false
            legacy.channelDelta = 0
            legacy.channel = 0
            legacy.channels = 1
            legacy.audio = InlineArray(repeating: 0)
            legacy.oldTable = InlineArray(repeating: 0)
            // unrar zeroes the tables (`BlockTables`, `MD`), and `DecodeNumber` on a zeroed table gives symbol 0 and takes 15
            // bits: a table never built (a solid file after a failed read) decodes that way here too.
            unsafe workspace.pointer(Layout.level).initializeMemory(as: UInt8.self, repeating: 0, count: Layout.oldTable &- Layout.level)
            unsafe legacyTables.base!.initializeMemory(as: UInt8.self, repeating: 0, count: 4 &* Self.audioTableBytes)
            Self.empty(main20Table)
            Self.empty(distance20Table)
            Self.empty(repeat20Table)
            for channel in 0..<4 {
                Self.empty(audioTable(channel))
            }
        }
        if version == 15 {
            resetLegacy15(solid: solid)
            pending = .none
        } else {
            pending = !solid || !legacy.tablesRead ? .startTables : .none
        }
    }

    /// RAR 1.5 and 2.0's loop: unrar's `Unpack20`/`Unpack15`, step by step, resumable at each step.
    mutating func decodeLegacy(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        var consumed = 0
        while !isFinished {
            if let reason = writing {
                guard write(into: &output) else { return (consumed, .needsOutput) }
                writing = nil
                if reason == .end {
                    isFinished = true
                    if ranOut && legacy.left >= 0 { throw .insufficientData }
                    return (consumed, .finished)
                }
                continue
            }
            if fileDone {
                beginWrite(.end)
                continue
            }
            consumed &+= stage(input.extracting(droppingFirst: consumed))
            // The data ends only once all of the input is staged.
            let ended = inputEnded && consumed == input.byteCount
            let byte = bits.bitPosition &>> 3
            if pending != .none {
                // Tables: at the start (unrar's, before `--DestUnpSize`), after symbol 269, or after the file's end
                // (`ReadLastTables`, `.code` here).
                if !ended && stagingData &- byte < Self.tables20Input {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                let reason = pending
                pending = .none
                switch reason {
                case .startTables:
                    if ended && stagingData == 0 || !readTables20() {
                        // No data, or tables that fail: unrar returns without writing.
                        isFinished = true
                        return (consumed, .finished)
                    }
                case .tables:
                    if !readTables20() {
                        ranOut = bits.bitPosition &>> 3 > stagingData
                        // unrar breaks out of its loop, which then reads the last tables (`ReadLastTables`).
                        pending = .code
                    }
                case .code:
                    readLastTables20()
                    fileDone = true
                case .none:
                    break
                }
                continue
            }
            if legacy.left < 0 {
                // The file is decoded: 2.0 reads the next solid file's tables if they follow (`ReadLastTables`).
                if legacy.version == 15 {
                    fileDone = true
                } else {
                    pending = .code
                }
                continue
            }
            if position >= windowSize {
                position &-= windowSize
                firstWindowDone = true
            }
            if byte > stagingData &- Self.symbolInput {
                if !ended {
                    if consumed < input.byteCount { continue }
                    return (consumed, .needsInput)
                }
                if byte > stagingData {
                    // unrar's `UnpReadBuf` fails past the data: the loop ends (and 2.0 reads no last tables).
                    ranOut = true
                    fileDone = true
                    continue
                }
            }
            if (written &- position) & mask < 270 && written != position && !borderWritten {
                borderWritten = true
                beginWrite(.border)
                continue
            }
            // Steps until one of the loop top's checks would act: the read border, the write border, the window's end,
            // the file's end, or tables to read. Checked here after each step, not by the loop above (staging, a
            // write-out's state), which then runs once per border rather than once per symbol.
            let readBorder = stagingData &- Self.symbolInput, fifteen = legacy.version == 15
            repeat {
                if fifteen { try decode15() } else { try decode20() }
            } while pending == .none && legacy.left >= 0 && position < windowSize && bits.bitPosition &>> 3 <= readBorder
                && !((written &- position) & mask < 270 && written != position)
            borderWritten = false
        }
        return (consumed, .finished)
    }

    /// Reads a symbol from `table` (unrar's `DecodeNumber`).
    @inline(__always)
    mutating func symbol20(_ table: RARCodeTable) -> Int {
        // Unsafe: the staging area. Safe: the reader stays before the read border plus the staging slack.
        unsafe Self.symbol(table, &bits, staging)
    }

    /// `count` extra bits (unrar's `getbits() >> (16 - count)`, then `addbits`).
    @inline(__always)
    mutating func extra20(_ count: Int) -> Int {
        // Unsafe: as `symbol20`'s.
        unsafe Self.extra(count, &bits, staging)
    }

    /// One 2.0 step: an audio byte, a literal, a match, or new tables.
    mutating func decode20() throws(BytesError) {
        if legacy.audioBlock {
            let number = symbol20(audioTable(legacy.channel))
            if number == 256 {
                pending = .tables
                return
            }
            // Unsafe: a byte into the window. Safe: `position` is masked.
            unsafe windowBase.storeBytes(of: decodeAudio20(number), toByteOffset: position, as: UInt8.self)
            position &+= 1
            legacy.channel &+= 1
            if legacy.channel == legacy.channels { legacy.channel = 0 }
            legacy.left &-= 1
            return
        }
        decode20Run()
    }

    /// RAR 2.0's LZ symbols with the state in locals (2.9's `decodeFast` shape): at least one symbol (the caller checked
    /// its borders), then more until one of them would act (the read border, the write border less a match, the
    /// window's end, the file's end) or symbol 269 asks for tables. A match that wraps the window ends the run too: the
    /// limit is measured from the run's start.
    mutating func decode20Run() {
        var bits = bits, position = position, left = legacy.left, windowDone = firstWindowDone
        var lastDistance = legacy.lastDistance, lastLength = legacy.lastLength
        var oldDistances = legacy.oldDistances, oldPointer = legacy.oldPointer
        let window = unsafe windowBase, staging = unsafe staging, windowSize = windowSize
        let safeWindow = windowSize &- Self.windowMargin
        let border = stagingData &- Self.symbolInput
        var room = (written &- position) & mask
        if room == 0 { room = windowSize }
        let limit = min(windowSize, position &+ room &- 270)
        let main = main20Table, distances = distance20Table, repeats = repeat20Table
        var tables = false
        // One refill a symbol: a match takes at most 51 bits (codes of 15 and 15, 5 and 16 extra), of the 56 it leaves. The
        // next symbol's entry is looked up after them, 11 more of the 64 that are the stream's, before the next refill (as
        // `decodeFast` does). Unsafe: the staging area; the main lookup, at an index of its width. Safe: as `symbol` says.
        let mainLookup = unsafe main.primary
        @inline(__always) func nextEntry() -> CodeEntry { CodeEntry(raw: unsafe mainLookup[Int(bits.peek(bitCount: Self.mainBits))]) }
        unsafe bits.refill(from: staging)
        var next = nextEntry()
        repeat {
            unsafe bits.refill(from: staging)
            var entry = next
            if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = main.decodeLong(bits.bits) }
            bits.consume(bitCount: entry.bitCount)
            let number = entry.payload
            if number < 256 {
                // Unsafe: a byte into the window. Safe: `position` < `windowSize` (the caller's check, then `limit`).
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: number), toByteOffset: position, as: UInt8.self)
                position &+= 1
                left &-= 1
                next = nextEntry()
                continue
            }
            var length: Int, distance: Int
            if number > 269 {
                let (base, extra) = Self.lengthSlot(number &- 270)
                length = base &+ 3 &+ Int(bits.read(bitCount: extra))
                let slot = unsafe Self.bufferedSymbol(distances, &bits)
                distance = Self.distanceBase20(slot) &+ 1 &+ Int(bits.read(bitCount: Self.distanceBits20(slot)))
                if distance >= 0x2000 {
                    length &+= 1
                    if distance >= 0x40000 { length &+= 1 }
                }
            } else if number == 269 {
                tables = true
                break
            } else if number == 256 {
                (length, distance) = (lastLength, lastDistance)
            } else if number < 261 {
                // unrar's `uint`: -1 (none yet) is 0xFFFFFFFF, which the length adjustments count as far.
                distance = Int(UInt32(truncatingIfNeeded: oldDistances[(oldPointer &- (number &- 256)) & 3]))
                let (base, extra) = Self.lengthSlot(unsafe Self.bufferedSymbol(repeats, &bits))
                length = base &+ 2 &+ Int(bits.read(bitCount: extra))
                if distance >= 0x101 {
                    length &+= 1
                    if distance >= 0x2000 {
                        length &+= 1
                        if distance >= 0x40000 { length &+= 1 }
                    }
                }
            } else {
                let (base, extra) = Self.shortDistance(number &- 261)
                distance = base &+ 1 &+ Int(bits.read(bitCount: extra))
                length = 2
            }
            next = nextEntry()
            // unrar's `CopyString20`: distances kept as `uint` (-1, none yet, is past any window), then the copy.
            distance = Int(UInt32(truncatingIfNeeded: distance))
            lastDistance = distance
            oldDistances[oldPointer] = distance
            oldPointer = (oldPointer &+ 1) & 3
            lastLength = length
            left &-= length
            // Unsafe: the window and its slack. Safe: `position` < `windowSize`; `copy` keeps its moves within them.
            let end = unsafe RAR5Decoder.copy(
                window, at: position, length: length, distance: distance, windowSize: windowSize,
                safeWindow: safeWindow, windowDone: windowDone
            )
            if end < position {
                windowDone = true
                position = end
                break
            }
            position = end
        } while left >= 0 && position < limit && bits.bitPosition &>> 3 <= border
        self.bits = bits
        self.position = position
        firstWindowDone = windowDone
        legacy.left = left
        legacy.lastDistance = lastDistance
        legacy.lastLength = lastLength
        legacy.oldDistances = oldDistances
        legacy.oldPointer = oldPointer
        if tables { pending = .tables }
    }

    /// A symbol from `table` (unrar's `DecodeNumber`) on the run's register.
    @unsafe @inline(__always)
    static func symbol(_ table: RARCodeTable, _ bits: inout BitRegister<MostSignificantFirst>, _ staging: UnsafeRawPointer) -> Int {
        // Unsafe: the staging area; the table's lookup. Safe: the run stays before the read border plus the slack.
        unsafe bits.refill(from: staging)
        return unsafe bufferedSymbol(table, &bits)
    }

    /// A symbol from `table` whose 15 bits at most are in the register already.
    @unsafe @inline(__always)
    static func bufferedSymbol(_ table: RARCodeTable, _ bits: inout BitRegister<MostSignificantFirst>) -> Int {
        // Unsafe: the table's lookup. Safe: an index of its width.
        var entry = unsafe CodeEntry(raw: table.primary[Int(bits.peek(bitCount: table.bits))])
        if entry.kindBits == CodeEntry.Kind.long.rawValue {
            entry = table.decodeLong(bits.bits)
        }
        bits.consume(bitCount: entry.bitCount)
        return entry.payload
    }

    /// `count` extra bits on the run's register.
    @unsafe @inline(__always)
    static func extra(_ count: Int, _ bits: inout BitRegister<MostSignificantFirst>, _ staging: UnsafeRawPointer) -> Int {
        guard count > 0 else { return 0 }
        // Unsafe: as `symbol`'s.
        unsafe bits.refill(from: staging)
        return Int(bits.read(bitCount: count))
    }

    /// Symbols 261–268's distance bases and extra bits (unrar's `SDDecode`, `SDBits`).
    @inline(__always)
    static func shortDistance(_ slot: Int) -> (base: Int, extra: Int) {
        switch slot {
        case 0: (0, 2)
        case 1: (4, 2)
        case 2: (8, 3)
        case 3: (16, 4)
        case 4: (32, 5)
        case 5: (64, 6)
        case 6: (128, 6)
        default: (192, 6)
        }
    }

    /// unrar's 2.0 `DDecode` and `DBits`: 48 distance slots.
    @inline(__always)
    static func distanceBits20(_ slot: Int) -> Int {
        slot < 4 ? 0 : min(slot / 2 &- 1, 16)
    }

    @inline(__always)
    static func distanceBase20(_ slot: Int) -> Int {
        if slot < 4 { return slot }
        if slot < 36 { return (2 | (slot & 1)) &<< (slot / 2 &- 1) }
        // Slots 36–47: 0x40000 and on, 0x10000 apart.
        return 0x40000 &+ (slot &- 36) &* 0x10000
    }

    /// unrar's `CopyString`: a distance before the stream's start (the window not yet wrapped) or past the window gives
    /// zeros. RAR 5's copy: 16-byte moves away from the window's end (1.5's matches, at most 267 bytes, fit the
    /// margin), a byte at a time near it. Only 1.5 calls it: 2.0's matches copy in `decode20Run`.
    @inline(__always)
    mutating func copyString(length: Int, distance: Int) {
        // Unsafe: the window and its slack. Safe: `position` < `windowSize`; `copy` keeps its moves within them.
        let end = unsafe RAR5Decoder.copy(
            windowBase, at: position, length: length, distance: distance, windowSize: windowSize,
            safeWindow: windowSize &- Self.windowMargin, windowDone: firstWindowDone
        )
        if end < position { firstWindowDone = true }
        position = end
    }

    /// unrar's `ReadTables20`.
    ///
    /// - Returns: Whether they were read; `false` where unrar's fails.
    mutating func readTables20() -> Bool {
        // unrar's opening `UnpReadBuf`, which fails past the data: before the block's flags change anything.
        if bits.bitPosition &>> 3 > stagingData { return false }
        unsafe bits.refill(from: staging)
        let field = Int(bits.peek(bitCount: 16))
        legacy.audioBlock = field & 0x8000 != 0
        if field & 0x4000 == 0 { legacy.oldTable = InlineArray(repeating: 0) }
        bits.consume(bitCount: 2)
        let size: Int
        if legacy.audioBlock {
            legacy.channels = (field >> 12) & 3 &+ 1
            if legacy.channel >= legacy.channels { legacy.channel = 0 }
            bits.consume(bitCount: 2)
            size = Self.audioSymbols &* legacy.channels
        } else {
            size = Self.main20Symbols &+ Self.distance20Symbols &+ Self.repeat20Symbols
        }
        var levels = InlineArray<20, UInt8>(repeating: 0)
        for index in 0..<Self.level20Symbols {
            levels[index] = UInt8(extra20(4))
        }
        let level = level20Table
        levels.span.withUnsafeBufferPointer { lengths in
            unsafe level.build(lengths: lengths.baseAddress!, entry: Self.plainEntry)
        }
        var lengths = InlineArray<1028, UInt8>(repeating: 0)
        var index = 0
        while index < size {
            if bits.bitPosition &>> 3 > stagingData { return false }
            let number = symbol20(level)
            if number < 16 {
                lengths[index] = UInt8((number &+ Int(legacy.oldTable[index])) & 15)
                index &+= 1
            } else if number == 16 {
                let run = extra20(2) &+ 3
                guard index > 0 else { return false }
                let previous = lengths[index &- 1]
                for _ in 0..<run where index < size {
                    lengths[index] = previous
                    index &+= 1
                }
            } else {
                let run = number == 17 ? extra20(3) &+ 3 : extra20(7) &+ 11
                for _ in 0..<run where index < size {
                    lengths[index] = 0
                    index &+= 1
                }
            }
        }
        legacy.tablesRead = true
        if bits.bitPosition &>> 3 > stagingData { return true }
        let channels = legacy.channels, audio = legacy.audioBlock
        let main = main20Table, distance = distance20Table, repeats = repeat20Table
        var tables = InlineArray<4, RARCodeTable?>(repeating: nil)
        if audio {
            for channel in 0..<channels {
                tables[channel] = audioTable(channel)
            }
        }
        lengths.span.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            // Unsafe: the tables' lengths, consecutive in `buffer`. Safe: `size` of them are there.
            if audio {
                for channel in 0..<channels {
                    unsafe tables[channel]!.build(lengths: base + channel &* Self.audioSymbols, entry: Self.plainEntry)
                }
            } else {
                // No literal pairs: tried in the literal run, 3–10% more instructions on the zenodo-rar20 archives.
                unsafe main.build(lengths: base, entry: Self.plainEntry)
                unsafe distance.build(lengths: base + Self.main20Symbols, entry: Self.plainEntry)
                unsafe repeats.build(lengths: base + Self.main20Symbols + Self.distance20Symbols, entry: Self.plainEntry)
            }
        }
        for index in 0..<size {
            legacy.oldTable[index] = lengths[index]
        }
        return true
    }

    /// unrar's `ReadLastTables`: after the file's end, the next solid file's tables if they follow.
    mutating func readLastTables20() {
        guard stagingData >= bits.bitPosition &>> 3 &+ 5 else { return }
        if legacy.audioBlock {
            if symbol20(audioTable(legacy.channel)) == 256 { _ = readTables20() }
        } else if symbol20(main20Table) == 269 {
            _ = readTables20()
        }
    }
}

extension RAR4Decoder {
    /// Makes `table` decode as unrar's zeroed one: symbol 0, 15 bits, whatever the bits.
    static func empty(_ table: RARCodeTable) {
        let entry = CodeEntry(kind: .symbol, length: 15, payload: 0).raw
        // Unsafe: the table's primary lookup. Safe: it has `1 << bits` entries.
        unsafe table.primary.initialize(repeating: entry, count: 1 &<< table.bits)
    }
}
