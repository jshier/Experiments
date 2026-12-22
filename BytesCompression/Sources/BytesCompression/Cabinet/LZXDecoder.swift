public import Bytes

// LZX, the "LZX" of Microsoft cabinets (and, with other framing, of .chm and WIM files): LZ77 over a window of 32 KiB to 2 MiB,
// Huffman codes of up to 16 bits, and calls in x86 code made absolute (E8 translation).
//
// The stream is 16-bit little-endian words read most significant bit first, cut every 32 KiB of output (a frame) at a word's
// boundary: each frame is one of the container's blocks. The first starts with a bit saying whether calls are translated, and
// the translation size. Blocks (another division: of any size, over any number of frames) are verbatim, aligned (the low 3
// bits of long offsets have a code of their own), or uncompressed (bytes as they are, after three repeated offsets). A main
// symbol is a literal, or a match's length (2–8, or more by the length code) and position slot (0–2 the last three offsets).
//
// Written from Microsoft's "LZX Data Compression Format" (Cabinet SDK) and [MS-PATCH], which describes the variant used in
// patches. Where they differ, 7-Zip and cabextract, run as black boxes on streams written for the question, agree with
// [MS-PATCH]: the aligned code comes before the main one; code lengths are the last ones less the difference, mod 17; calls in a
// frame's last 10 bytes aren't translated. An odd uncompressed block is padded by a byte, which can be the next frame's first.

typealias LZXCodeTable = PairedCodeTable<StrictCodeRules>

/// What an LZX stream needs to be known before it's decoded: its window.
package struct LZXParameters: Equatable, Sendable {
    /// The window's size, as a power of two: 15 (32 KiB) through 21 (2 MiB).
    package let windowBits: Int

    /// - Parameter windowBits: 15 through 21.
    /// - Throws: ``BytesError/invalidValue`` for another window.
    package init(windowBits: Int) throws(BytesError) {
        guard windowBits >= 15, windowBits <= 21 else { throw .invalidValue }
        self.windowBits = windowBits
    }

    /// The window's size in bytes.
    package var windowSize: Int { 1 << windowBits }

    /// Position slots: 30 for 32 KiB, two more each time the window doubles while a slot's extra bits grow (to 17), then one
    /// for each 128 KiB: 36, 38, 42, 50.
    var slotCount: Int { windowBits < 18 ? 2 * windowBits : 34 + 1 << (windowBits - 17) }
}

/// An LZX decoder for one stream (a cabinet's folder) at a time, a frame of up to 32 KiB at a time.
///
/// Start a stream with ``reset(_:)``, then give each of the container's blocks, whole and in order, to
/// ``decompress(_:byteCount:into:)``. A frame's packed bytes are bounded (``maximumPackedSize``) and the container says where they
/// end, so there's no streaming form and the loops have no state for input that stops mid-symbol.
///
/// Made once and reused: its tables (about 40 KiB) are allocated at creation, its window at the first stream (and for a
/// larger one); decoding allocates nothing.
@safe
package struct LZXDecoder: ~Copyable, @unchecked Sendable {
    /// The most bytes a frame decodes to.
    package static var maximumFrameSize: Int { FrameWindow.frameSize }
    /// The most packed bytes a frame takes: 6 KiB more than it decodes to.
    package static var maximumPackedSize: Int { 32768 + 6144 }

    static let mainBits = 11, lengthBits = 10, alignedBits = 7, pretreeBits = 8
    static let maximumMainSymbols = 256 + 8 * 50, lengthSymbols = 249

    enum Layout {
        static let main = 0
        static let length = main + LZXCodeTable.byteCount(bits: LZXDecoder.mainBits, symbolCount: LZXDecoder.maximumMainSymbols)
        static let aligned = length + LZXCodeTable.byteCount(bits: LZXDecoder.lengthBits, symbolCount: LZXDecoder.lengthSymbols)
        static let pretree = aligned + LZXCodeTable.byteCount(bits: LZXDecoder.alignedBits, symbolCount: 8)
        /// The main code's lengths, then the length code's: kept from block to block.
        static let mainLengths = pretree + LZXCodeTable.byteCount(bits: LZXDecoder.pretreeBits, symbolCount: 20)
        static let lengthLengths = mainLengths + 704
        /// A frame's packed bytes, swapped to read most significant bit first.
        static let staging = lengthLengths + 320
        static let size = staging + LZXDecoder.maximumPackedSize + FrameWindow.slack
    }

    enum BlockKind: Int { case verbatim = 1, aligned = 2, uncompressed = 3 }

    /// The largest window ``reset(_:)`` accepts.
    package let maximumWindowSize: Int

    private let workspace = CodecWorkspace(byteCount: Layout.size)
    private var window = FrameWindow()
    private var parameters: LZXParameters?
    /// The last three offsets that weren't repeats.
    private var recent = (1, 1, 1)
    /// The current block: its kind, and the bytes of it left to decode.
    private var kind = BlockKind.verbatim
    private var blockLeft = 0
    /// The current uncompressed block has a pad byte, owed once its bytes are decoded.
    private var isOdd = false
    private var owesPad = false
    private var frame = 0
    /// A frame shorter than 32 KiB came: the stream is over.
    private var isFinished = false
    /// E8 translation's size, if the stream has it.
    private var translationSize: Int32?
    /// Why the stream failed: every later frame fails the same way.
    private var failure: BytesError?

    /// Creates a decoder, allocating its tables.
    ///
    /// - Parameter maximumWindowSize: The largest window it accepts (2 MiB is the format's).
    /// - Precondition: `maximumWindowSize` isn't negative.
    package init(maximumWindowSize: Int = 1 << 21) {
        precondition(maximumWindowSize >= 0, "A negative window size")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a new stream.
    ///
    /// - Throws: ``BytesError/limitExceeded`` for a window past ``maximumWindowSize``, before allocating anything.
    package mutating func reset(_ parameters: LZXParameters) throws(BytesError) {
        guard parameters.windowSize <= maximumWindowSize else { throw .limitExceeded }
        self.parameters = parameters
        try reset()
    }

    /// Starts a new stream with the last one's parameters, allocating nothing.
    ///
    /// - Throws: ``BytesError/invalidValue`` before the first ``reset(_:)`` and after ``releaseMemory()``.
    package mutating func reset() throws(BytesError) {
        guard let parameters else { throw .invalidValue }
        window.reset(windowSize: parameters.windowSize)
        // Unsafe: zeroing the code lengths. Safe: the layout's region.
        unsafe workspace.pointer(Layout.mainLengths).initializeMemory(as: UInt8.self, repeating: 0, count: Layout.staging &- Layout.mainLengths)
        recent = (1, 1, 1)
        blockLeft = 0
        owesPad = false
        frame = 0
        isFinished = false
        translationSize = nil
        failure = nil
    }

    /// Frees the window. Decoding then throws ``BytesError/invalidValue`` until ``reset(_:)``.
    package mutating func releaseMemory() {
        window.free()
        parameters = nil
    }

    /// Decodes the stream's next frame.
    ///
    /// - Parameters:
    ///   - packed: All of the frame's packed bytes, at most ``maximumPackedSize``.
    ///   - byteCount: What the frame decodes to: 32,768 bytes, or fewer for a stream's last.
    ///   - output: Receives exactly `byteCount` bytes (none if it throws).
    /// - Throws: ``BytesError/invalidValue`` for data that isn't LZX (and for a stream not started, and sizes past the
    ///   format's); ``BytesError/insufficientData`` for packed bytes that end too soon; ``BytesError/insufficientCapacity`` if
    ///   `output` hasn't the room. After an error every call throws it again until the next reset.
    package mutating func decompress(_ packed: RawSpan, byteCount: Int, into output: inout OutputRawSpan) throws(BytesError) {
        guard let parameters else { throw .invalidValue }
        if let failure { throw failure }
        guard output.freeCapacity >= byteCount else { throw .insufficientCapacity }
        do throws(BytesError) {
            guard packed.byteCount <= Self.maximumPackedSize, byteCount >= 0, byteCount <= Self.maximumFrameSize, !isFinished else { throw .invalidValue }
            try decodeFrame(packed, byteCount, mainSymbols: 256 &+ 8 &* parameters.slotCount, windowBits: parameters.windowBits)
        } catch {
            failure = error
            throw error
        }
        isFinished = byteCount < Self.maximumFrameSize
        // Calls are absolute in the window, as later matches expect them, and made relative only in what's given out.
        let translation = frame < 32768 && byteCount > 10 ? translationSize : nil
        let place = Int32(truncatingIfNeeded: frame &* Self.maximumFrameSize)
        // Unsafe: the closure is given the frame's bytes in `output`. Safe: `byteCount` of them.
        unsafe window.deliver(byteCount, into: &output) { bytes in
            if let translation { unsafe Self.restoreCalls(bytes, count: byteCount, at: place, size: translation) }
        }
        frame &+= 1
    }

    /// Makes the targets of the calls in `data`, `place` bytes into the stream, relative again ([MS-PATCH] 2.2.2).
    @unsafe
    static func restoreCalls(_ data: UnsafeMutableRawPointer, count: Int, at place: Int32, size: Int32) {
        unsafe X86Calls.forEach(in: data, limit: count &- 10, jumps: false) { position in
            let here = place &+ Int32(truncatingIfNeeded: position)
            // Unsafe: the 4 address bytes. Safe: `position + 10 < count`.
            let value = Int32(littleEndian: unsafe data.loadUnaligned(fromByteOffset: position &+ 1, as: Int32.self))
            if value >= 0 &- here, value < size {
                let relative = value >= 0 ? value &- here : value &+ size
                unsafe data.storeBytes(of: relative.littleEndian, toByteOffset: position &+ 1, as: Int32.self)
            }
        }
    }

    // MARK: Frames

    /// Swaps the bytes of each 16-bit word of `packed` from `start` on into the staging area, at the same offsets, zeros after
    /// them: the bitstream as ``BitRegister`` reads it, whose refills give 56 bits (a register of 16-bit words would have 48, and
    /// a match can take 53).
    @unsafe
    static func swapWords(_ packed: UnsafeRawPointer, from start: Int, count: Int, into staging: UnsafeMutableRawPointer) {
        // Unsafe: loads of `packed`, stores to the staging area. Safe: whole vectors and words end by `count`; the last odd byte
        // (the low half of a word that isn't all there) and the zeros are within the staging area's slack.
        var at = start
        while at &+ 16 <= count {
            let words = unsafe packed.loadUnaligned(fromByteOffset: at, as: SIMD8<UInt16>.self)
            unsafe staging.storeBytes(of: words &<< SIMD8(repeating: 8) | words &>> SIMD8(repeating: 8), toByteOffset: at, as: SIMD8<UInt16>.self)
            at &+= 16
        }
        while at &+ 2 <= count {
            unsafe staging.storeBytes(of: packed.loadUnaligned(fromByteOffset: at, as: UInt16.self).byteSwapped, toByteOffset: at, as: UInt16.self)
            at &+= 2
        }
        unsafe (staging + at).initializeMemory(as: UInt8.self, repeating: 0, count: FrameWindow.slack)
        if at < count { unsafe staging.storeBytes(of: packed.load(fromByteOffset: at, as: UInt8.self), toByteOffset: at &+ 1, as: UInt8.self) }
    }

    private mutating func decodeFrame(_ packed: RawSpan, _ byteCount: Int, mainSymbols: Int, windowBits: Int) throws(BytesError) {
        try packed.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) throws(BytesError) in
            // Unsafe: the frame's bytes; an empty one's placeholder is never read (`count` is 0).
            let source = unsafe buffer.baseAddress ?? UnsafeRawPointer(workspace.base)
            unsafe try decodeFrame(source, count: buffer.count, byteCount, mainSymbols: mainSymbols, windowBits: windowBits)
        }
    }

    @unsafe
    private mutating func decodeFrame(_ source: UnsafeRawPointer, count: Int, _ byteCount: Int, mainSymbols: Int, windowBits: Int) throws(BytesError) {
        let staging = unsafe workspace.pointer(Layout.staging)
        var position = window.start
        let end = position &+ byteCount
        // Where the bitstream was last swapped from (words are counted from there), or -1; and the next raw byte.
        var words = -1
        var raw = 0
        var bits = BitRegister<MostSignificantFirst>()
        if owesPad, count > 0 {
            owesPad = false
            raw = 1
        }
        // Moves the bitstream to `raw`. A frame's uncompressed runs leave it at one parity, so its words are swapped at most
        // once more than its start is.
        func resume() {
            if words < 0 || (raw &- words) & 1 != 0 {
                words = raw
                unsafe Self.swapWords(source, from: raw, count: count, into: staging)
            }
            bits = BitRegister(byteOffset: raw)
        }
        // A frame inside an uncompressed run has no bitstream until the run ends.
        if !(kind == .uncompressed && blockLeft > 0) { resume() }
        if frame == 0, byteCount > 0 {
            unsafe bits.refill(from: staging)
            if bits.read(bitCount: 1) != 0 { translationSize = Int32(truncatingIfNeeded: bits.read(bitCount: 32)) }
        }
        while position < end {
            if blockLeft == 0 {
                unsafe bits.refill(from: staging)
                let next = BlockKind(rawValue: Int(bits.read(bitCount: 3)))
                blockLeft = Int(bits.read(bitCount: 24))
                guard bits.bitPosition <= 8 &* count else { throw .insufficientData }
                guard let next, blockLeft > 0 else { throw .invalidValue }
                kind = next
                if next == .uncompressed {
                    // 1 to 16 bits of padding to a word's boundary, then the offsets and bytes as they are.
                    raw = words &+ ((bits.bitPosition &- 8 &* words) &>> 4 &+ 1) &* 2
                    guard raw &+ 12 <= count else { throw .insufficientData }
                    // Unsafe: loads of the offsets. Safe: 12 bytes at `raw`.
                    recent.0 = Int(UInt32(littleEndian: unsafe source.loadUnaligned(fromByteOffset: raw, as: UInt32.self)))
                    recent.1 = Int(UInt32(littleEndian: unsafe source.loadUnaligned(fromByteOffset: raw &+ 4, as: UInt32.self)))
                    recent.2 = Int(UInt32(littleEndian: unsafe source.loadUnaligned(fromByteOffset: raw &+ 8, as: UInt32.self)))
                    raw &+= 12
                    // One no match may use fails where it's used, as 0 does: the loop checks offsets only against what's been decoded.
                    let farthest = 1 &<< windowBits
                    recent = (recent.0 > farthest ? 0 : recent.0, recent.1 > farthest ? 0 : recent.1, recent.2 > farthest ? 0 : recent.2)
                    isOdd = blockLeft & 1 != 0
                } else {
                    unsafe try readCodes(&bits, staging, count: count, mainSymbols: mainSymbols)
                }
            }
            let run = min(blockLeft, end &- position)
            if kind == .uncompressed {
                guard raw &+ run <= count else { throw .insufficientData }
                // Unsafe: a copy into the frame. Safe: `run` bytes are in both.
                unsafe (window.base + position).copyMemory(from: source + raw, byteCount: run)
                raw &+= run
                blockLeft &-= run
                position &+= run
                guard blockLeft == 0 else { break }
                if isOdd {
                    if raw < count { raw &+= 1 } else { owesPad = true }
                }
                if position < end { resume() }
            } else {
                let state = unsafe Self.decodeRun(
                    Run(bits: bits, position: position, recent0: recent.0, recent1: recent.1, recent2: recent.2),
                    to: position &+ run, isAligned: kind == .aligned, reach: window.reach &+ position &- window.start,
                    base: window.base, size: window.size, workspace: workspace.base, limit: count &+ 16
                )
                guard state.position == position &+ run else {
                    throw state.bits.bitPosition > 8 &* count ? .insufficientData : .invalidValue
                }
                guard state.bits.bitPosition <= 8 &* count else { throw .insufficientData }
                bits = state.bits
                recent = (state.recent0, state.recent1, state.recent2)
                position = state.position
                blockLeft &-= run
            }
        }
    }

    // MARK: Codes

    /// A compressed block's codes: the aligned one (in an aligned block), the main one in two parts, and the length one.
    @unsafe
    private mutating func readCodes(
        _ bits: inout BitRegister<MostSignificantFirst>, _ staging: UnsafeRawPointer, count: Int, mainSymbols: Int
    ) throws(BytesError) {
        // Unsafe: tables and lengths at the layout's places. Safe: each has the size its table's symbols need.
        let base = unsafe workspace.base
        if kind == .aligned {
            var lengths = InlineArray<8, UInt8>(repeating: 0)
            unsafe bits.refill(from: staging)
            for symbol in 0..<8 {
                lengths[symbol] = UInt8(truncatingIfNeeded: bits.read(bitCount: 3))
            }
            let table = unsafe LZXCodeTable(base + Layout.aligned, bits: Self.alignedBits, symbolCount: 8)
            let built = lengths.span.withUnsafeBufferPointer { lengths in
                unsafe table.buildChecked(lengths: lengths.baseAddress!) { CodeEntry(kind: .symbol, length: 0, payload: $0) }
            }
            guard built else { throw .invalidValue }
        }
        let main = unsafe (base + Layout.mainLengths).assumingMemoryBound(to: UInt8.self)
        let footers = unsafe (base + Layout.lengthLengths).assumingMemoryBound(to: UInt8.self)
        unsafe try Self.readLengths(main, 256, &bits, staging, base: base, limit: count &+ 16)
        unsafe try Self.readLengths(main + 256, mainSymbols &- 256, &bits, staging, base: base, limit: count &+ 16)
        unsafe try Self.readLengths(footers, Self.lengthSymbols, &bits, staging, base: base, limit: count &+ 16)
        let mainTable = unsafe LZXCodeTable(base + Layout.main, bits: Self.mainBits, symbolCount: mainSymbols)
        let lengthTable = unsafe LZXCodeTable(base + Layout.length, bits: Self.lengthBits, symbolCount: Self.lengthSymbols)
        guard unsafe mainTable.buildChecked(lengths: main, pairs: true, entry: Self.mainEntry),
              unsafe lengthTable.buildChecked(lengths: footers, entry: { CodeEntry(kind: .symbol, length: 0, payload: $0 &+ 9) })
        else { throw .invalidValue }
    }

    /// A main symbol's entry: a literal; or a match, its payload the length in the high byte (9: the length code gives it) and,
    /// in the low byte, the repeated offset's index (0–2) or the offset's bits above the extra ones.
    @inline(__always)
    static func mainEntry(_ symbol: Int) -> CodeEntry {
        guard symbol >= 256 else { return CodeEntry(kind: .symbol, length: 0, payload: symbol) }
        let slot = (symbol &- 256) &>> 3, length = (symbol & 7) &+ 2
        if slot < 3 { return CodeEntry(kind: .repeatDistance, length: 0, payload: length &<< 8 | slot) }
        let extra = slot < 4 ? 0 : min(slot &>> 1 &- 1, 17)
        let high = slot < 4 ? slot : slot < 36 ? 2 | slot & 1 : slot &- 34
        return CodeEntry(kind: .length, length: 0, extra: extra, payload: length &<< 8 | high)
    }

    /// Reads `size` code lengths, as differences from what `lengths` holds.
    @unsafe
    private static func readLengths(
        _ lengths: UnsafeMutablePointer<UInt8>, _ size: Int, _ register: inout BitRegister<MostSignificantFirst>, _ staging: UnsafeRawPointer,
        base: UnsafeMutableRawPointer, limit: Int
    ) throws(BytesError) {
        // Unsafe: refills from the staging area, stores to `lengths`. Safe: a refill loads 8 bytes less than 32 past the packed
        // ones (checked each symbol), within the slack; indices stay below `size`.
        var bits = register
        var pretree = InlineArray<20, UInt8>(repeating: 0)
        for symbol in 0..<20 {
            if symbol % 10 == 0 { unsafe bits.refill(from: staging) }
            pretree[symbol] = UInt8(truncatingIfNeeded: bits.read(bitCount: 4))
        }
        let table = unsafe LZXCodeTable(base + Layout.pretree, bits: pretreeBits, symbolCount: 20)
        let built = pretree.span.withUnsafeBufferPointer { lengths in
            unsafe table.buildChecked(lengths: lengths.baseAddress!) { CodeEntry(kind: .symbol, length: 0, payload: $0) }
        }
        guard built else { throw .invalidValue }
        func code() -> Int {
            var entry = CodeEntry(raw: unsafe table.primary[Int(bits.peek(bitCount: pretreeBits))])
            if entry.kindBits == CodeEntry.Kind.long.rawValue { entry = table.decodeLong(bits.bits) }
            bits.consume(bitCount: entry.bitCount)
            return entry.kindBits == CodeEntry.Kind.invalid.rawValue ? 99 : entry.payload
        }
        var index = 0
        while index < size {
            guard bits.nextByte <= limit else { throw .insufficientData }
            unsafe bits.refill(from: staging)
            let symbol = code()
            var run = 1, value: UInt8 = 0
            switch symbol {
            case 0...16:
                value = Self.length(unsafe lengths[index], less: symbol)
            case 17:
                run = 4 &+ Int(bits.read(bitCount: 4))
            case 18:
                run = 20 &+ Int(bits.read(bitCount: 5))
            case 19:
                run = 4 &+ Int(bits.read(bitCount: 1))
                let difference = code()
                guard difference <= 16 else { throw .invalidValue }
                value = Self.length(unsafe lengths[index], less: difference)
            default:
                throw .invalidValue
            }
            guard run <= size &- index else { throw .invalidValue }
            for _ in 0..<run {
                unsafe lengths[index] = value
                index &+= 1
            }
        }
        guard bits.bitPosition <= 8 &* (limit &- 16) else { throw .insufficientData }
        register = bits
    }

    /// The last length less `difference`, mod 17.
    @inline(__always)
    private static func length(_ last: UInt8, less difference: Int) -> UInt8 {
        let value = Int(last) &- difference
        return UInt8(truncatingIfNeeded: value < 0 ? value &+ 17 : value)
    }

    // MARK: The symbol loop

    /// The loop's state, in registers: passed and returned by value.
    struct Run {
        var bits: BitRegister<MostSignificantFirst>
        /// Where the next byte goes in the ring. A run that failed stops short of its end.
        var position: Int
        var recent0: Int, recent1: Int, recent2: Int
    }

    /// Decodes symbols of one block until `end` (the block's or the frame's, whichever is first).
    ///
    /// - Parameters:
    ///   - reach: The farthest back a match at the run's start can reach.
    ///   - limit: How far the register may load: 16 bytes past the packed ones, where zeros are.
    @unsafe @inline(never)
    static func decodeRun(
        _ run: Run, to end: Int, isAligned: Bool, reach: Int, base: UnsafeMutableRawPointer, size: Int, workspace: UnsafeMutableRawPointer,
        limit: Int
    ) -> Run {
        // Unsafe: the tables and staging area at the layout's places, and the ring. Safe: lookups are masked by their widths; a
        // refill loads 8 bytes at most 16 + 7 + 7 past the packed ones (checked each symbol), within the slack; each store
        // starts below `end`, and matches are checked against it and against what's been decoded.
        let floor = run.position &- reach
        // Room for three pairs of literals, stored without checks: then a literal at a time.
        var (run, isValid) = unsafe decodeSymbols(
            run, until: end &- 6, end: end, isTail: false, isAligned: isAligned, floor: floor, base: base, size: size, workspace: workspace, limit: limit
        )
        if isValid {
            (run, isValid) = unsafe decodeSymbols(
                run, until: end, end: end, isTail: true, isAligned: isAligned, floor: floor, base: base, size: size, workspace: workspace, limit: limit
            )
        }
        return run
    }

    /// ``decodeRun(_:to:isAligned:reach:base:size:workspace:limit:)``'s loop, while the ring's position is below `stop`: `end`
    /// less the room three pairs of literals take, or (`isTail`, a constant) `end` itself, a literal at a time.
    ///
    /// - Returns: The state, and whether it got there: `false` for invalid data or past the input.
    @unsafe @inline(__always)
    private static func decodeSymbols(
        _ run: Run, until stop: Int, end: Int, isTail: Bool, isAligned: Bool, floor: Int, base: UnsafeMutableRawPointer, size: Int,
        workspace: UnsafeMutableRawPointer, limit: Int
    ) -> (Run, isValid: Bool) {
        // Unsafe: as the caller says.
        var bits = run.bits, position = run.position
        guard position < stop, bits.nextByte <= limit else { return (run, isValid: position >= stop) }
        var recent0 = run.recent0, recent1 = run.recent1, recent2 = run.recent2
        let staging = unsafe UnsafeRawPointer(workspace + Layout.staging)
        let main = unsafe (workspace + Layout.main).assumingMemoryBound(to: UInt32.self)
        // The next entry is looked up as soon as the last symbol's bits are consumed, before the refill: a match takes at most
        // 53 bits (codes of 16 and 16, 14 extra bits, 7 aligned ones) and the lookup 11, and a refill leaves all 64 of the
        // register's bits the stream's.
        unsafe bits.refill(from: staging)
        var entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
        // Every `break` is a failure: a literal before a bad match can have passed `stop` already.
        while true {
            guard position < stop else {
                return (Run(bits: bits, position: position, recent0: recent0, recent1: recent1, recent2: recent2), isValid: true)
            }
            guard bits.nextByte <= limit else { break }
            unsafe bits.refill(from: staging)
            if entry.raw & 0xC0 == 0 {
                if !isTail {
                    // Up to three literals or pairs a refill, each of at most 11 bits.
                    unsafe base.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self)
                    position &+= 1 &+ Int(entry.kindBits)
                    bits.consume(bitCount: entry.bitCount)
                    entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
                    if entry.raw & 0xC0 == 0 {
                        unsafe base.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self)
                        position &+= 1 &+ Int(entry.kindBits)
                        bits.consume(bitCount: entry.bitCount)
                        entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
                        if entry.raw & 0xC0 == 0 {
                            unsafe base.storeBytes(of: UInt16(truncatingIfNeeded: entry.payload).littleEndian, toByteOffset: position, as: UInt16.self)
                            position &+= 1 &+ Int(entry.kindBits)
                            bits.consume(bitCount: entry.bitCount)
                            entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
                            continue
                        }
                    }
                    unsafe bits.refill(from: staging)
                } else {
                    // One literal: a pair's second can be past the end, or another block's.
                    unsafe base.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                    position &+= 1
                    bits.consume(bitCount: entry.kindBits == 0 ? entry.bitCount : entry.extra)
                    entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
                    continue
                }
            }
            if unlikely(entry.kindBits == CodeEntry.Kind.long.rawValue) {
                entry = unsafe LZXCodeTable(workspace + Layout.main, bits: mainBits, symbolCount: maximumMainSymbols).decodeLong(bits.bits)
                if entry.kindBits == CodeEntry.Kind.symbol.rawValue {
                    unsafe base.storeBytes(of: UInt8(truncatingIfNeeded: entry.payload), toByteOffset: position, as: UInt8.self)
                    position &+= 1
                    bits.consume(bitCount: entry.bitCount)
                    entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
                    continue
                }
                guard entry.kindBits != CodeEntry.Kind.invalid.rawValue else { break }
            }
            bits.consume(bitCount: entry.bitCount)
            var length = entry.payload &>> 8
            if length == 9 {
                let table = unsafe LZXCodeTable(workspace + Layout.length, bits: lengthBits, symbolCount: lengthSymbols)
                var footer = CodeEntry(raw: unsafe table.primary[Int(bits.peek(bitCount: lengthBits))])
                if footer.kindBits != 0 {
                    if footer.kindBits == CodeEntry.Kind.long.rawValue { footer = table.decodeLong(bits.bits) }
                    guard footer.kindBits == 0 else { break }
                }
                bits.consume(bitCount: footer.bitCount)
                length = footer.payload
            }
            var offset = entry.payload & 0xFF
            if entry.kindBits == CodeEntry.Kind.length.rawValue {
                let extra = entry.extra
                if isAligned, extra >= 3 {
                    offset = offset &<< (extra &- 3) | Int(bits.read(bitCount: extra &- 3))
                    let low = CodeEntry(raw: unsafe (workspace + Layout.aligned).assumingMemoryBound(to: UInt32.self)[Int(bits.peek(bitCount: alignedBits))])
                    guard low.kindBits == 0 else { break }
                    bits.consume(bitCount: low.bitCount)
                    offset = offset &<< 3 | low.payload
                } else {
                    offset = offset &<< extra | Int(bits.read(bitCount: extra))
                }
                offset &-= 2
                recent2 = recent1
                recent1 = recent0
                recent0 = offset
            } else if offset == 0 {
                offset = recent0
            } else {
                // The offset used trades places with the last.
                let last = recent0
                if offset == 1 {
                    offset = recent1
                    recent1 = last
                } else {
                    offset = recent2
                    recent2 = last
                }
                recent0 = offset
            }
            entry = CodeEntry(raw: unsafe main[Int(bits.peek(bitCount: mainBits))])
            // Unsafe: a fresh read of staged bytes, debug only. Safe: as `RAR5Decoder.streamBits` says.
            assert(
                unsafe RAR5Decoder.streamBits(staging, at: bits.bitPosition, count: mainBits) == bits.peek(bitCount: mainBits),
                "the lookahead past bitCount isn't the stream's"
            )
            guard UInt(bitPattern: offset &- 1) < UInt(bitPattern: position &- floor), length <= end &- position else { break }
            unsafe FrameWindow.copy(base, at: position, offset: offset, count: length, size: size)
            position &+= length
        }
        return (Run(bits: bits, position: position, recent0: recent0, recent1: recent1, recent2: recent2), isValid: false)
    }
}
