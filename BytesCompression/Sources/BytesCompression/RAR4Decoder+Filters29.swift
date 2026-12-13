internal import Bytes

// RAR 2.9's filters: the RarVM's programs as unrar 7 runs them. A program is recognized by its bytecode's length and
// CRC-32 (unrar's `RarVM::Prepare`); the six standard ones run natively with `ExecuteStandardFilter`'s limits and
// fallbacks, and a block of any other program writes nothing. Filters queue on a stack (`PrgStack`) and run as the
// write-out (`UnpWriteBuf30`) reaches their blocks, chained when several cover the same block.
//
// Machine code (`Tools/loops`, M3 Ultra, 2026-12-12): E8/E8E9 `vector128+lane-moves` (a 16-byte scan for the opcode
// bytes, the rare hits scalar); delta's rows `vector128`; the RGB green pass (`greenRows`) `vector128`, with masked
// neighbours rather than `ld3`/`st3` (Swift has no structured loads; `ByteLanes`' `tbl` deinterleave and interleave
// cost 18 table micro-ops a run against 8 loads and 6 adds), 4,145 K to 3,754 K instructions on the 128 KiB row; the
// audio filter's predictor errors as two 4-lane `sub`/`abs`/`add` sums, `vector128+lane-moves`, 5,669 K to 4,166 K
// instructions on its 128 KiB row (times within the busy machine's noise, about 10% either way). Scalar, and why: RGB's
// predictor (each byte's prediction needs the byte before it, decoded in the same pass); audio's predictor (each byte
// needs the previous byte's output and weights); Itanium (41-bit fields at bit offsets that vary by template, one
// 16-byte bundle at a time); delta's remainder (under a row of bytes).
//
// Derived from unrar's `unpack30.cpp` and `rarvm.cpp`. The unRAR licence: "UnRAR source code may be used in any
// software to handle RAR archives without limitations free of charge, but cannot be used to develop RAR (WinRAR)
// compatible archiver and to re-create RAR compression algorithm, which is proprietary. Distribution of modified UnRAR
// source code in separate form or as a part of other software is permitted, provided that full text of this
// paragraph, starting from "UnRAR source code" words, is included in license, or in documentation if license is not
// available, and in source code comments of resulting package."

extension RAR4Decoder {
    // MARK: Filter code

    /// unrar's `fgetbits` on the filter code: the 16 bits from `bit`.
    @inline(__always)
    func codeBits(_ bit: Int) -> Int {
        // Unsafe: three bytes of the code buffer. Safe: `bit` stays below its capacity plus 64 bytes' slack (the
        // callers' checks, as unrar's `Overflow`).
        let code = unsafe code, at = bit &>> 3
        let value = unsafe Int(code[at]) &<< 16 | Int(code[at &+ 1]) &<< 8 | Int(code[at &+ 2])
        return (value &>> (8 &- (bit & 7))) & 0xFFFF
    }

    /// A number in the filter code (unrar's `RarVM::ReadData`).
    func readData(_ bit: inout Int) -> UInt32 {
        let data = codeBits(bit)
        switch data & 0xC000 {
        case 0:
            bit &+= 6
            return UInt32((data &>> 10) & 0xF)
        case 0x4000:
            if data & 0x3C00 == 0 {
                bit &+= 14
                return 0xFFFF_FF00 | UInt32((data &>> 2) & 0xFF)
            }
            bit &+= 10
            return UInt32((data &>> 6) & 0xFF)
        case 0x8000:
            bit &+= 2
            let value = UInt32(codeBits(bit))
            bit &+= 16
            return value
        default:
            bit &+= 2
            var value = UInt32(codeBits(bit)) &<< 16
            bit &+= 16
            value |= UInt32(codeBits(bit))
            bit &+= 16
            return value
        }
    }

    /// Adds a filter from its code (unrar's `AddVMCode`, for symbol 257's code read into `code`).
    ///
    /// - Returns: `false` where unrar's fails, ending the file.
    mutating func addFilter(firstByte: Int, codeSize: Int) -> Bool {
        // Unsafe: the filter table, its lengths, and the stack. Safe: indices below `maximumFilters`, checked.
        let programs = unsafe programs, oldLengths = unsafe oldLengths
        var bit = 0
        var index: Int
        if firstByte & 0x80 != 0 {
            let value = Int(readData(&bit))
            if value == 0 {
                // unrar's `InitFilters30(false)`: the table and the stack emptied.
                programCount = 0
                lastFilter = 0
                filterCount = 0
                index = 0
            } else {
                index = value &- 1
            }
        } else {
            index = lastFilter
        }
        guard index <= programCount else { return false }
        lastFilter = index
        let newFilter = index == programCount
        if newFilter {
            guard index < Self.maximumFilters else { return false }
            unsafe programs[index] = .none
            unsafe oldLengths[index] = 0
            programCount &+= 1
        }
        // The stack is full at 8,193 (unrar's `PrgStack` past `MAX3_UNPACK_FILTERS` with no empty entry).
        guard filterCount < Self.maximumFilters else { return false }
        var blockStart = Int(readData(&bit))
        if firstByte & 0x40 != 0 { blockStart = (blockStart &+ 258) & 0xFFFF_FFFF }
        let start = (blockStart &+ position) & mask
        let length: Int
        if firstByte & 0x20 != 0 {
            length = Int(readData(&bit))
            unsafe oldLengths[index] = length
        } else {
            length = unsafe oldLengths[index]
        }
        let nextWindow = written != position && (written &- position) & mask <= blockStart
        var r0: UInt32 = 0, r1: UInt32 = 0, r4 = UInt32(truncatingIfNeeded: length)
        if firstByte & 0x10 != 0 {
            let initMask = codeBits(bit) &>> 9
            bit &+= 7
            for register in 0..<7 where initMask & (1 &<< register) != 0 {
                let value = readData(&bit)
                switch register {
                case 0: r0 = value
                case 1: r1 = value
                case 4: r4 = value
                default: break
                }
            }
        }
        if newFilter {
            let size = Int(readData(&bit))
            guard size < 0x10000, size > 0, bit &>> 3 &+ size <= codeSize else { return false }
            // Unsafe: the program bytes, written and then read by `recognize`. Safe: the area holds `codeCapacity` bytes
            // (`Layout.program` to `Layout.programs`), and each write is at an `offset` below it: `size` may be up to 64
            // KiB, but the loop stops (unrar's `Overflow(3)`) before `bit / 8 + 3` reaches `codeCapacity`, and `bit / 8`
            // is at least `offset`; `recognize` reads only the `size` bytes the finished loop wrote.
            let program = unsafe program
            for offset in 0..<size {
                guard bit &>> 3 &+ 3 < Self.codeCapacity else { return false }
                unsafe program[offset] = UInt8(truncatingIfNeeded: codeBits(bit) &>> 8)
                bit &+= 8
            }
            unsafe programs[index] = Self.recognize(program, count: size)
        }
        // Unsafe: a slot on the stack. Safe: `filterCount` < `maximumFilters`.
        unsafe filters[filterCount] = RAR4Filter(
            start: start, length: length, r0: r0, r1: r1, r4: r4, parent: Int32(truncatingIfNeeded: index),
            kind: programs[index], nextWindow: nextWindow, applied: false
        )
        filterCount &+= 1
        return true
    }

    /// Which standard filter a program is (unrar's `Prepare`): its XOR check, then its length and CRC-32.
    @unsafe
    static func recognize(_ program: UnsafeMutablePointer<UInt8>, count: Int) -> RAR4FilterKind {
        var sum: UInt8 = 0
        for index in 1..<count {
            // Unsafe: the program's bytes. Safe: `index` < `count`.
            sum ^= unsafe program[index]
        }
        // Unsafe: as above.
        guard unsafe sum == program[0] else { return .none }
        let candidate: (UInt32, RAR4FilterKind) = switch count {
        case 53: (0xAD57_6887, .e8)
        case 57: (0x3CD7_E57E, .e8e9)
        case 120: (0x3769_893F, .itanium)
        case 29: (0x0E06_077D, .delta)
        case 149: (0x1C2C_5DC8, .rgb)
        case 216: (0xBC85_E701, .audio)
        default: (0, .none)
        }
        guard candidate.1 != .none else { return .none }
        // Unsafe: a view of the program. Safe: `count` bytes.
        let crc = CRC32.checksum(unsafe RawSpan(_unsafeStart: UnsafeRawPointer(program), byteCount: count))
        return crc == candidate.0 ? candidate.1 : .none
    }

    // MARK: Write-out

    /// Starts a write-out (unrar's `UnpWriteBuf30`) of what's decoded, from `written` to `position`.
    mutating func beginWrite(_ reason: WriteReason) {
        writing = reason
        writeIndex = 0
        writeStopped = false
        writeTail = false
    }

    /// Continues the write-out: unrar's `UnpWriteBuf30` step by step, each step's output copied to `output` before
    /// the next.
    ///
    /// - Returns: Whether it's done; if not, `output` is full.
    mutating func write(into output: inout OutputRawSpan) -> Bool {
        while true {
            guard drain(into: &output) else { return false }
            guard !writeStopped, writeIndex < filterCount else { break }
            // Unsafe: the stack's filters. Safe: `writeIndex` < `filterCount`.
            let filter = unsafe filters[writeIndex]
            if filter.applied {
                writeIndex &+= 1
                continue
            }
            if filter.nextWindow {
                unsafe filters[writeIndex].nextWindow = false
                writeIndex &+= 1
                continue
            }
            let writeSize = (position &- written) & mask
            guard (filter.start &- written) & mask < writeSize else {
                writeIndex &+= 1
                continue
            }
            if written != filter.start {
                // The data before the block, then this filter again.
                writeArea(to: filter.start)
                continue
            }
            guard filter.length <= writeSize else {
                // The block isn't all decoded: nothing past its start is written until it is.
                for later in writeIndex..<filterCount {
                    unsafe filters[later].nextWindow = false
                }
                writeStopped = true
                break
            }
            runFilters(from: filter)
        }
        if !writeStopped && !writeTail {
            // The data after the last filter.
            writeArea(to: position)
            writeTail = true
        }
        guard drain(into: &output) else { return false }
        compactFilters()
        return true
    }

    /// Runs the filter at `writeIndex` on its block, and those after it on the same block (chained), leaving the
    /// output to `drain`.
    private mutating func runFilters(from first: RAR4Filter) {
        filterMemory.reserve(Self.filterMemorySize &+ 64, zeroed: true)
        filterMemoryUsed = true
        // Unsafe: the window and the filters' memory. Safe: copies cut to the memory's size; window ranges within
        // `windowSize`.
        let memory = unsafe filterMemory.base!, window = unsafe windowBase
        let start = first.start, length = first.length
        let blockEnd = (start &+ length) & mask
        if start < blockEnd || blockEnd == 0 {
            unsafe memory.copyMemory(from: window + start, byteCount: min(length, Self.filterMemorySize))
        } else {
            let firstPart = windowSize &- start
            unsafe memory.copyMemory(from: window + start, byteCount: min(firstPart, Self.filterMemorySize))
            if firstPart < Self.filterMemorySize {
                unsafe (memory + firstPart).copyMemory(from: window, byteCount: min(blockEnd, Self.filterMemorySize &- firstPart))
            }
        }
        var (offset, size) = execute(first)
        unsafe filters[writeIndex].applied = true
        while writeIndex &+ 1 < filterCount {
            let next = unsafe filters[writeIndex &+ 1]
            guard !next.applied, next.start == start, next.length == size, !next.nextWindow else { break }
            if offset != 0 {
                unsafe memory.copyMemory(from: memory + offset, byteCount: min(size, Self.filterMemorySize))
            }
            (offset, size) = execute(next)
            writeIndex &+= 1
            unsafe filters[writeIndex].applied = true
        }
        pendingStart = offset
        pendingCount = size
        fileWritten &+= size
        written = blockEnd
        writeIndex &+= 1
    }

    /// Runs a filter on the memory (unrar's `RarVM::Execute`, R6 the file's bytes written so far).
    ///
    /// - Returns: Where its output is in the memory, and its size.
    private mutating func execute(_ filter: RAR4Filter) -> (Int, Int) {
        filterRuns[Int(filter.kind.rawValue)] &+= 1
        guard filter.kind != .none else {
            droppedFilterBlocks &+= 1
            return (0, 0)
        }
        // Unsafe: the filters' memory as a span. Safe: `filterMemory` holds `byteCount` bytes (`filterMemorySize` + 64),
        // and nothing else uses it during the call.
        var memory = unsafe MutableRawSpan(_unsafeStart: filterMemory.base!, byteCount: filterMemory.byteCount)
        return Self.runFilter(
            filter.kind, memory: &memory, r0: filter.r0, r1: filter.r1, r4: filter.r4,
            r6: UInt32(truncatingIfNeeded: fileWritten)
        )
    }

    /// Runs a standard filter on the RarVM's memory (unrar's `Execute` and `ExecuteStandardFilter`) with its registers:
    /// the block's size in R4, the file offset in R6, channels or width in R0, the red position in R1.
    ///
    /// - Precondition: `memory` holds `filterMemorySize` + 4 bytes or more.
    /// - Returns: Where its output is in the memory, and its size (`R4 & 0x3FFFF`, whether it succeeded or not).
    package static func runFilter(
        _ kind: RAR4FilterKind, memory: inout MutableRawSpan, r0: UInt32, r1: UInt32, r4: UInt32, r6: UInt32
    ) -> (offset: Int, size: Int) {
        // Every filter stays inside `filterMemorySize` bytes: E8 and Itanium in their block (at most 0x40000 bytes,
        // checked below), delta, RGB, and audio in their block and the output after it (at most 0x20000 each).
        precondition(memory.byteCount >= filterMemorySize + 4, "A RarVM memory smaller than the filters use")
        let dataSize = r4, fileOffset = r6
        let succeeded = memory.withUnsafeMutableBytes { buffer -> Bool in
            // Unsafe (the filters' calls): the memory's pointer. Safe: each filter runs only when its size passes the
            // check beside it, which keeps what it touches inside `filterMemorySize` bytes (checked above).
            let memory = buffer.baseAddress!
            switch kind {
            case .e8, .e8e9:
                guard dataSize <= 0x40000 && dataSize >= 4 else { return false }
                unsafe RARFilters.e8Unchecked(
                    memory, count: Int(dataSize), fileOffset: fileOffset, e9: kind == .e8e9, offsetMask: 0xFFFF_FFFF
                )
            case .itanium:
                guard dataSize <= 0x40000 && dataSize >= 21 else { return false }
                unsafe RARFilters.itanium(memory, count: Int(dataSize), fileOffset: fileOffset)
            case .delta:
                guard dataSize <= 0x20000 && r0 <= 1024 && r0 != 0 else { return false }
                unsafe RARFilters.deltaUnchecked(memory, into: memory + Int(dataSize), count: Int(dataSize), channels: Int(r0))
            case .rgb:
                let width = r0 &- 3
                guard dataSize <= 0x20000 && dataSize >= 3 && width <= dataSize && r1 <= 2 else { return false }
                unsafe RARFilters.rgb(memory, count: Int(dataSize), width: Int(width), red: Int(r1))
            case .audio:
                guard dataSize <= 0x20000 && r0 <= 128 && r0 != 0 else { return false }
                unsafe RARFilters.audio(memory, count: Int(dataSize), channels: Int(r0))
            case .none:
                return false
            }
            return true
        }
        let size = Int(dataSize & 0x3FFFF)
        switch kind {
        case .delta, .rgb, .audio:
            return (2 &* size > Self.filterMemorySize || !succeeded ? 0 : size, size)
        default:
            return (0, size)
        }
    }

    /// Drops written filters from the stack, keeping the order.
    private mutating func compactFilters() {
        var kept = 0
        for index in 0..<filterCount where unsafe !filters[index].applied {
            // Unsafe: moves within the stack. Safe: `kept` <= `index` < `filterCount`.
            unsafe filters[kept] = filters[index]
            kept &+= 1
        }
        filterCount = kept
    }

    /// Writes the window's bytes from `written` to `end` (unrar's `UnpWriteArea`): each contiguous part through
    /// `UnpWriteData`, which writes up to the file's size and counts the whole part, but neither once the size is
    /// reached. The bytes are copied to the caller by `drain`.
    private mutating func writeArea(to end: Int) {
        let size = (end &- written) & mask
        let first = end < written ? windowSize &- written : size
        let limit = fileSize ?? Int.max
        var copied = 0
        if first > 0 && fileWritten < limit {
            copied &+= min(first, limit &- fileWritten)
            fileWritten &+= first
        }
        let second = size &- first
        if second > 0 && fileWritten < limit {
            copied &+= min(second, limit &- fileWritten)
            fileWritten &+= second
        }
        copyFrom = written
        copyCount = copied
        written = end
    }

    /// Copies what the write-out wrote to `output`: window bytes, then a filter's output.
    ///
    /// - Returns: Whether everything is copied.
    private mutating func drain(into output: inout OutputRawSpan) -> Bool {
        while copyCount > 0 {
            let count = min(copyCount, windowSize &- copyFrom, output.freeCapacity)
            guard count > 0 else { return false }
            // Unsafe: a view of window bytes. Safe: `copyFrom + count` <= `windowSize`; nothing is decoded until it's
            // copied.
            output.append(copying: unsafe RawSpan(_unsafeStart: windowBase + copyFrom, byteCount: count))
            copyFrom = (copyFrom &+ count) & mask
            copyCount &-= count
        }
        let count = min(pendingCount, output.freeCapacity)
        if count > 0 {
            // Unsafe: a view of the filter's output. Safe: within the filters' memory (`execute`'s offsets and sizes).
            output.append(copying: unsafe RawSpan(_unsafeStart: filterMemory.base! + pendingStart, byteCount: count))
            pendingStart &+= count
            pendingCount &-= count
        }
        return pendingCount == 0
    }
}

extension RARFilters {
    /// RAR 2.9's Itanium filter (unrar's `VMSF_ITANIUM`): in each 16-byte bundle whose template has branch slots,
    /// each slot's 20-bit target (op type 5) is made relative again.
    @unsafe
    static func itanium(_ data: UnsafeMutableRawPointer, count: Int, fileOffset: UInt32) {
        // Which of the three slots a template's instructions may branch from.
        let masks: (UInt64, UInt64) = (0x0707_0000_0606_0404, 0x0000_0404_0000_0404)
        var offset = fileOffset &>> 4
        var position = 0
        while position < count &- 21 {
            // Unsafe: the bundle's bytes. Safe: `position + 21` < `count`, within the memory.
            let template = Int(unsafe data.load(fromByteOffset: position, as: UInt8.self) & 0x1F) &- 0x10
            if template >= 0 {
                let commandMask = Int(truncatingIfNeeded: (template < 8 ? masks.0 : masks.1) &>> UInt64((template & 7) &* 8)) & 0xFF
                if commandMask != 0 {
                    for slot in 0...2 where commandMask & (1 &<< slot) != 0 {
                        let startBit = position &* 8 &+ slot &* 41 &+ 5
                        if unsafe bitField(data, at: startBit &+ 37, count: 4) == 5 {
                            let target = unsafe bitField(data, at: startBit &+ 13, count: 20)
                            unsafe setBitField(data, (target &- offset) & 0xFFFFF, at: startBit &+ 13, count: 20)
                        }
                    }
                }
            }
            position &+= 16
            offset &+= 1
        }
    }

    /// `count` bits from bit `at` (unrar's `FilterItanium_GetBits`: a little-endian 32-bit read).
    @unsafe @inline(__always)
    private static func bitField(_ data: UnsafeMutableRawPointer, at bit: Int, count: Int) -> UInt32 {
        // Unsafe: 4 bytes. Safe: within the bundle and the 5 bytes after it.
        let word = UInt32(littleEndian: unsafe data.loadUnaligned(fromByteOffset: bit &>> 3, as: UInt32.self))
        return (word &>> UInt32(bit & 7)) & (0xFFFF_FFFF &>> UInt32(32 &- count))
    }

    /// Stores `count` bits at bit `at` (unrar's `FilterItanium_SetBits`).
    @unsafe @inline(__always)
    private static func setBitField(_ data: UnsafeMutableRawPointer, _ value: UInt32, at bit: Int, count: Int) {
        let shift = UInt32(bit & 7)
        let fieldMask = (0xFFFF_FFFF &>> UInt32(32 &- count)) &<< shift
        // Unsafe: 4 bytes. Safe: as `bitField`'s.
        let word = UInt32(littleEndian: unsafe data.loadUnaligned(fromByteOffset: bit &>> 3, as: UInt32.self))
        let result = (word & ~fieldMask) | ((value &<< shift) & fieldMask)
        unsafe data.storeBytes(of: result.littleEndian, toByteOffset: bit &>> 3, as: UInt32.self)
    }

    /// RAR 2.9's RGB filter (unrar's `VMSF_RGB`): three channels' differences from a predictor over the row above
    /// (`width` bytes back), into the memory after the block, then green added back to red and blue.
    @unsafe
    static func rgb(_ data: UnsafeMutableRawPointer, count: Int, width: Int, red: Int) {
        let source = unsafe data, destination = unsafe data + count
        var sourcePosition = 0
        for channel in 0..<3 {
            var previous = 0
            var index = channel
            while index < count {
                var predicted: Int
                if index >= width &+ 3 {
                    // Unsafe: bytes already written, `width` and `width + 3` back. Safe: `index >= width + 3`.
                    let upper = Int(unsafe destination.load(fromByteOffset: index &- width, as: UInt8.self))
                    let upperLeft = Int(unsafe destination.load(fromByteOffset: index &- width &- 3, as: UInt8.self))
                    predicted = previous &+ upper &- upperLeft
                    let pa = abs(predicted &- previous), pb = abs(predicted &- upper), pc = abs(predicted &- upperLeft)
                    if pa <= pb && pa <= pc {
                        predicted = previous
                    } else if pb <= pc {
                        predicted = upper
                    } else {
                        predicted = upperLeft
                    }
                } else {
                    predicted = previous
                }
                // Unsafe: one byte in, one out. Safe: `sourcePosition` < `count` (one per output byte), `index` < `count`.
                let byte = UInt8(truncatingIfNeeded: predicted &- Int(unsafe source.load(fromByteOffset: sourcePosition, as: UInt8.self)))
                unsafe destination.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
                previous = Int(byte)
                sourcePosition &+= 1
                index &+= 3
            }
        }
        // Green added to red and blue, 16 pixels (48 bytes) at a time: each byte plus its next one where it's a pixel's
        // first, plus its previous one where it's a pixel's last. In place: those neighbours are green, which this pass
        // doesn't change. The rest a pixel at a time.
        var index = red
        if index &+ 49 <= count {
            // Unsafe: 16-byte loads and stores from `index - 1` to `index + 48`. Safe: `index - 1` >= -1 is the source's
            // last byte at worst (read, masked out), and `index + 48` < `count`.
            unsafe greenRows(destination, from: &index, count: count)
        }
        while index < count &- 2 {
            // Unsafe: three output bytes. Safe: `index + 2` < `count`.
            let green = unsafe destination.load(fromByteOffset: index &+ 1, as: UInt8.self)
            unsafe destination.storeBytes(of: destination.load(fromByteOffset: index, as: UInt8.self) &+ green, toByteOffset: index, as: UInt8.self)
            unsafe destination.storeBytes(
                of: destination.load(fromByteOffset: index &+ 2, as: UInt8.self) &+ green, toByteOffset: index &+ 2, as: UInt8.self
            )
            index &+= 3
        }
    }

    /// RAR 2.9's audio filter (unrar's `VMSF_AUDIO`): each channel's bytes from an adaptive linear predictor, into the
    /// memory after the block. unrar's arithmetic exactly (unsigned sums, the previous byte unmasked).
    @unsafe
    static func audio(_ data: UnsafeMutableRawPointer, count: Int, channels: Int) {
        let source = unsafe data, destination = unsafe data + count
        var sourcePosition = 0
        for channel in 0..<channels {
            var previousByte: UInt32 = 0, previousDelta: UInt32 = 0
            // unrar's `Dif`, the errors of seven predictors, as two vectors over P = (D1, D2, D3, 0): |d - P| sums Dif[1],
            // Dif[3], Dif[5], Dif[0]; |d + P| sums Dif[2], Dif[4], Dif[6], and Dif[0] again (unused). `sabd`s and adds.
            var minus = SIMD4<UInt32>(), plus = SIMD4<UInt32>()
            var d1: Int32 = 0, d2: Int32 = 0, d3: Int32 = 0
            var k1: Int32 = 0, k2: Int32 = 0, k3: Int32 = 0
            var index = channel, byteCount = 0
            while index < count {
                d3 = d2
                d2 = Int32(bitPattern: previousDelta &- UInt32(bitPattern: d1))
                d1 = Int32(bitPattern: previousDelta)
                var predicted = 8 &* previousByte &+ UInt32(bitPattern: k1 &* d1 &+ k2 &* d2 &+ k3 &* d3)
                predicted = (predicted &>> 3) & 0xFF
                // Unsafe: one byte in, one out. Safe: `sourcePosition` < `count` (one per output byte), `index` < `count`.
                let current = UInt32(unsafe source.load(fromByteOffset: sourcePosition, as: UInt8.self))
                sourcePosition &+= 1
                predicted &-= current
                unsafe destination.storeBytes(of: UInt8(truncatingIfNeeded: predicted), toByteOffset: index, as: UInt8.self)
                previousDelta = UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: predicted &- previousByte)))
                previousByte = predicted
                let d = Int32(bitPattern: UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: current))) &<< 3)
                let predictors = SIMD4<Int32>(d1, d2, d3, 0), splat = SIMD4<Int32>(repeating: d)
                minus &+= Self.magnitude(splat &- predictors)
                plus &+= Self.magnitude(splat &+ predictors)
                if byteCount & 0x1F == 0 {
                    // The first smallest of Dif[0] … Dif[6], in that order.
                    let differences = (minus[3], minus[0], plus[0], minus[1], plus[1], minus[2], plus[2])
                    var minimum = differences.0, which = 0
                    if differences.1 < minimum { minimum = differences.1; which = 1 }
                    if differences.2 < minimum { minimum = differences.2; which = 2 }
                    if differences.3 < minimum { minimum = differences.3; which = 3 }
                    if differences.4 < minimum { minimum = differences.4; which = 4 }
                    if differences.5 < minimum { minimum = differences.5; which = 5 }
                    if differences.6 < minimum { which = 6 }
                    minus = SIMD4()
                    plus = SIMD4()
                    switch which {
                    case 1: if k1 >= -16 { k1 &-= 1 }
                    case 2: if k1 < 16 { k1 &+= 1 }
                    case 3: if k2 >= -16 { k2 &-= 1 }
                    case 4: if k2 < 16 { k2 &+= 1 }
                    case 5: if k3 >= -16 { k3 &-= 1 }
                    case 6: if k3 < 16 { k3 &+= 1 }
                    default: break
                    }
                }
                index &+= channels
                byteCount &+= 1
            }
        }
    }
}

extension RARFilters {
    /// Each lane's absolute value, as unsigned (`abs`; with the subtraction before it, `sabd`).
    @inline(__always)
    static func magnitude(_ value: SIMD4<Int32>) -> SIMD4<UInt32> {
        SIMD4<UInt32>(truncatingIfNeeded: value.replacing(with: 0 &- value, where: value .< SIMD4<Int32>()))
    }
}

extension RARFilters {
    /// The RGB filter's green pass over whole 48-byte runs from `index`, advancing it past them.
    @unsafe @inline(never)
    static func greenRows(_ destination: UnsafeMutableRawPointer, from index: inout Int, count: Int) {
        // A pixel's first byte (phase 0) and last (phase 2), by lane, in each of the three 16-byte vectors of a run:
        // 16 isn't a multiple of 3, so each vector starts at the next phase.
        let a: Byte16 = 0xFF_00_00_FF_00_00_FF_00_00_FF_00_00_FF_00_00_FF
        let b: Byte16 = 0x00_00_FF_00_00_FF_00_00_FF_00_00_FF_00_00_FF_00
        let c: Byte16 = 0x00_FF_00_00_FF_00_00_FF_00_00_FF_00_00_FF_00_00
        var position = index
        while position &+ 49 <= count {
            // Unsafe: as the caller's.
            unsafe green(destination, at: position, first: a.vector, last: b.vector)
            unsafe green(destination, at: position &+ 16, first: b.vector, last: c.vector)
            unsafe green(destination, at: position &+ 32, first: c.vector, last: a.vector)
            position &+= 48
        }
        index = position
    }
}

extension RARFilters {
    /// 16 bytes of the green pass at `at`: plus the next byte in `first`'s lanes, the previous in `last`'s.
    @unsafe @inline(__always)
    static func green(_ destination: UnsafeMutableRawPointer, at: Int, first: SIMD16<UInt8>, last: SIMD16<UInt8>) {
        // Unsafe: loads from `at - 1` to `at + 16`, a store of `at` to `at + 15`. Safe: the caller's bounds.
        let here = unsafe destination.loadUnaligned(fromByteOffset: at, as: SIMD16<UInt8>.self)
        let next = unsafe destination.loadUnaligned(fromByteOffset: at &+ 1, as: SIMD16<UInt8>.self)
        let previous = unsafe destination.loadUnaligned(fromByteOffset: at &- 1, as: SIMD16<UInt8>.self)
        unsafe destination.storeBytes(of: here &+ (next & first) &+ (previous & last), toByteOffset: at, as: SIMD16<UInt8>.self)
    }
}
