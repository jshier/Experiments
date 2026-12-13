public import Bytes

// StuffIt's method 13 ("LZ+Huffman", StuffIt 3's default and classic StuffIt's most used method; StuffIt 5's too):
// LZ77 over a 64 KiB window with three canonical Huffman codes, read least significant bit first.
//
// The stream: one byte, then the codes' bits. The byte's high nibble picks the codes: 0, codes stored in the stream
// (bit 3: the second code is the first's; bits 0–2: the offset code has 10 more symbols); 1–5, one of five fixed sets.
// Stored codes' lengths are read with a fixed meta code (37 symbols: set a length, step it up or down, clear it, or
// repeat it), 321 lengths per literal code and the offset code's.
//
// Then symbols, from the first code after a literal (and at the start), the second after a match: below 256 a
// literal; 256–317 a match of 3–64 bytes; 318 one of 65 + 10 bits; 319 one of 65 + 15 bits; 320 the end. A match's
// offset follows from the offset code: a bit count b, giving 1 (b = 0), 2 (b = 1), or 2^(b-1) + (b-1 bits) + 1.
// Codes are canonical by length then symbol, the first bit read being the code's most significant (as DEFLATE's).
//
// Written from the format as XADMaster 1.10.8's `XADStuffIt13Handle.m` reads it (format knowledge; the code is this
// module's own), checked against `unar` and the archives' CRC-16s.

/// StuffIt's method 13 decoder ("LZ+Huffman"), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``,
/// the last with `.finish`:
///
/// ```swift
/// var decoder = StuffIt13Decoder()
/// decoder.reset(decodedSize: fork.size)
/// var progress = TransformProgress(consumed: 0, produced: 0, status: .needsInput)
/// repeat {
///     progress = try decoder.transform(packed[offset...], into: &room, flush: .finish)
///     offset += progress.consumed
///     // Write `progress.produced` bytes of `room`, then clear it.
/// } while progress.status != .finished
/// ```
///
/// **The stated size.** With a size, output stops there, as StuffIt's readers stop (the stream's end code may follow
/// or not); a stream whose end code comes first finishes short, for the container's size and CRC checks to judge.
/// Without one, the end code ends the stream.
///
/// **Leniency, as the reference reader's.** A match reaching before the stream's start copies zeros; a run of code
/// lengths past the alphabet's end is cut there; an incomplete code fails only when its missing codes are read.
/// Codes longer than 24 bits (which XADMaster accepts up to 32, and no archive seen uses) throw
/// ``BytesError/unsupported``.
///
/// Made once and reused: its memory (about 340 KiB: a 256 KiB window, 64 KiB of staged input, the codes) is allocated at creation, and decoding allocates nothing.
public struct StuffIt13Decoder: ~Copyable {
    // MARK: Layout

    /// Symbols of the literal codes: 256 literals, 64 match lengths, the end.
    static var literalSymbols: Int { 321 }
    /// The end code.
    static var endSymbol: Int { 320 }
    /// The most offset symbols: 10 + 7, for a stored code.
    static var maximumOffsetSymbols: Int { 17 }
    /// The longest code this decoder reads (`CanonicalCode`'s limit).
    static var maximumCodeLength: Int { 24 }
    /// The longest match: 65 + 15 bits.
    static var maximumMatch: Int { 65 + 0x7FFF }
    /// The format's window: 64 KiB of history.
    static var history: Int { 1 << 16 }
    /// The window as a linear buffer: 256 KiB, so decoding runs ahead of delivery; when the next match may not fit, the
    /// last 64 KiB slide back to its start. Matches copy forward with `LZCopy` (16-byte moves), never wrapping.
    static var windowCapacity: Int { 1 << 18 }
    /// Input staged at once, and the slack past it the bit reader may load.
    static var stagingCapacity: Int { 1 << 16 }
    static var stagingSlack: Int { 64 }
    /// The most input the stored codes take: 659 meta symbols of at most 12 + 6 bits.
    static var tablesInput: Int { 1536 }
    /// The most input one symbol takes: two codes and two extras, 2 × (24 + 15) bits.
    static var symbolInput: Int { 16 }
    static var literalPrimaryBits: Int { 10 }
    static var offsetPrimaryBits: Int { 8 }
    static var metaBits: Int { 12 }

    typealias Code = HuffmanTable.CanonicalCode<UInt32>

    enum Layout {
        static let staging = 0
        static let window = (StuffIt13Decoder.stagingCapacity + StuffIt13Decoder.stagingSlack + 63) & ~63
        static let first = window + StuffIt13Decoder.windowCapacity
        static let firstPrimary = first + Code.byteCount(symbolCount: StuffIt13Decoder.literalSymbols)
        static let second = firstPrimary + 4 << StuffIt13Decoder.literalPrimaryBits
        static let secondPrimary = second + Code.byteCount(symbolCount: StuffIt13Decoder.literalSymbols)
        static let offset = secondPrimary + 4 << StuffIt13Decoder.literalPrimaryBits
        static let offsetPrimary = offset + Code.byteCount(symbolCount: StuffIt13Decoder.maximumOffsetSymbols)
        static let meta = offsetPrimary + 4 << StuffIt13Decoder.offsetPrimaryBits
        static let lengths = meta + 2 << StuffIt13Decoder.metaBits
        static let size = lengths + 2 * StuffIt13Decoder.literalSymbols + StuffIt13Decoder.maximumOffsetSymbols
    }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: true)
    /// Input: `stagingData` bytes at the start of the staging area, the reader in it.
    var stagingData = 0
    var bits = BitRegister<LeastSignificantFirst>()
    /// The codes are read (the stream's first byte and any stored codes).
    var codesRead = false
    /// The second code is the first's.
    var sharedSecond = false
    var offsetSymbols = 0
    /// The last symbol was a match: the next comes from the second code.
    var afterMatch = false
    /// Where the next byte is decoded to in the window, and where delivery continues from; the stream position of the
    /// window's start.
    var cursor = 0
    var delivered = 0
    var base = 0
    /// The end code was read, or the stated size reached.
    var ended = false
    var decodedSize: Int?
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// Creates a decoder, allocating its memory and building the meta code.
    public init() {
        // Unsafe: the meta lookup's region. Safe: `1 << metaBits` entries at its offset in the layout.
        let meta = unsafe workspace.pointer(Layout.meta, as: UInt16.self)
        for symbol in 0..<Self.metaLengths.count {
            let length = Int(Self.metaLengths[symbol])
            let code = Int(Self.metaCodes[symbol])
            // Every index whose first `length` bits are the code: (symbol << 4) | length; 0 is no code.
            for high in 0..<(1 << (Self.metaBits - length)) {
                unsafe meta[code | high << length] = UInt16(symbol << 4 | length)
            }
        }
    }

    /// Starts a new stream (a fork) of `decodedSize` bytes, or of unknown size (ended by its end code).
    ///
    /// - Parameter decodedSize: The fork's size, as its header states it; `nil` if unknown.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int?) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        stagingData = 0
        bits = BitRegister()
        codesRead = false
        afterMatch = false
        cursor = 0
        delivered = 0
        base = 0
        ended = decodedSize == 0
        isFinished = false
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the fork's next compressed bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// A call given input or room makes progress unless it returns ``TransformStatus/needsInput`` with all of `input`
    /// consumed: the input is staged, and its last symbols are decoded one at a time, each only once all of it is staged.
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for a malformed stream; ``BytesError/unsupported`` for a code longer than
    ///   24 bits.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: false, into: &output)
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// ``decompress(_:into:)`` with `input` ending the fork's compressed data: ``transform(_:into:flush:)``'s
    /// `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        let (consumed, status) = try decode(input, inputEnded: true, into: &output)
        guard status != .needsInput else { throw .insufficientData }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Decodes until the input or the output runs out or the stream ends.
    ///
    /// - Returns: The bytes of `input` consumed, and why it returned (`.needsInput` only when not `inputEnded`).
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> (Int, TransformStatus) {
        var consumed = 0
        while true {
            if delivered < deliverable {
                deliver(into: &output)
                if delivered < deliverable { return (consumed, .needsOutput) }
            }
            // A stated size reached ends the stream, though the last match ran past it (and the cursor past where a
            // slide may happen): what's past it is never delivered.
            if let decodedSize, base &+ cursor >= decodedSize { ended = true }
            if ended {
                isFinished = true
                return (consumed, .finished)
            }
            consumed &+= stage(input.extracting(droppingFirst: consumed))
            // The stream ends where the staged bytes do only once all of `input` is staged (staging holds 64 KiB): until
            // then, decoding keeps its margins and stages more.
            let allStaged = inputEnded && consumed == input.byteCount
            let available = stagingData &- bits.bitPosition &>> 3
            if !codesRead {
                if !allStaged && available < Self.tablesInput {
                    if consumed < input.byteCount { continue }
                    // Less input than the codes may take: try them from what's staged (a short stream ends itself without
                    // `.finish`), and wait for more if they read past it.
                    if !readCodesFromTail() { return (consumed, .needsInput) }
                    continue
                }
                try readCodes()
                if allStaged { try checkInput() }
                continue
            }
            if cursor &+ Self.maximumMatch &+ LZCopy.overrun > Self.windowCapacity { slide() }
            if !allStaged && available < Self.symbolInput {
                if consumed < input.byteCount { continue }
                // The stream's last symbols (it ends itself, without `.finish`): one at a time, each only if all of it is
                // staged.
                let before = cursor
                try decodeTail()
                if ended || cursor != before { continue }
                return (consumed, .needsInput)
            }
            try decodeSymbols(inputEnded: allStaged)
        }
    }

    /// Where the decoded bytes the caller gets end in the window: at the cursor, or the stated size.
    var deliverable: Int {
        guard let decodedSize else { return cursor }
        return min(cursor, decodedSize &- base)
    }

    /// Moves the last 64 KiB (the history matches reach) to the window's start, everything before them delivered.
    mutating func slide() {
        assert(delivered == cursor, "sliding undelivered bytes")
        let keep = min(cursor, Self.history)
        let window = unsafe workspace.pointer(Layout.window)
        // Unsafe: a move within the window. Safe: `cursor - keep ..< cursor` is within it.
        unsafe window.copyMemory(from: window + (cursor &- keep), byteCount: keep)
        base &+= cursor &- keep
        cursor = keep
        delivered = keep
    }

    /// Copies decoded bytes from the window to `output`.
    mutating func deliver(into output: inout OutputRawSpan) {
        let count = min(deliverable &- delivered, output.freeCapacity)
        // Unsafe: a view of the window's bytes. Safe: `delivered + count` is at most the cursor, within the window.
        let bytes = unsafe RawSpan(_unsafeStart: workspace.pointer(Layout.window) + delivered, byteCount: count)
        output.append(copying: bytes)
        delivered &+= count
    }

    /// Moves what's left of the staging area to its start once half is read, then stages as much of `input` as fits.
    ///
    /// - Returns: The bytes of `input` staged.
    mutating func stage(_ input: RawSpan) -> Int {
        let staging = unsafe workspace.pointer(Layout.staging)
        let first = bits.bitPosition &>> 3
        if first >= Self.stagingCapacity / 2 || (input.byteCount > 0 && first > 0 && stagingData == Self.stagingCapacity) {
            // Unsafe: a move within the staging area. Safe: `first..<stagingData` is staged; the register's loaded
            // bits don't move (`nextByte` does, by the same amount).
            unsafe staging.copyMemory(from: staging + first, byteCount: stagingData &- first)
            stagingData &-= first
            bits.nextByte &-= first
            // Unsafe: zeroing the slack past the data. Safe: within the slack. With no input to stage below, loads past
            // the data must still read zeros, not the bytes just moved.
            unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        }
        let count = min(input.byteCount, Self.stagingCapacity &- stagingData)
        guard count > 0 else { return 0 }
        input.extracting(first: count).withUnsafeBytes { bytes in
            // Unsafe: copying into the staging area. Safe: `count` bytes fit before its capacity.
            unsafe (staging + stagingData).copyMemory(from: bytes.baseAddress!, byteCount: count)
        }
        let end = stagingData
        stagingData &+= count
        // Unsafe: zeroing the slack past the data. Safe: within the slack. Loads past the data read zeros, not old input.
        unsafe (staging + stagingData).initializeMemory(as: UInt8.self, repeating: 0, count: Self.stagingSlack)
        // The register loaded zeros past the old end (decoding at the stream's tail reads up to the data's end, not a
        // margin short of it): reload it from its position, so they become the new input.
        if bits.nextByte > end {
            // Unsafe: a reload from the staging area. Safe: the position is within the data, slack past it.
            unsafe bits.seek(toBitPosition: bits.bitPosition, from: staging)
        }
        return count
    }

    /// At the input's end, a reader past the staged data read zeros that aren't the stream's: the stream was cut short.
    func checkInput() throws(BytesError) {
        if bits.bitPosition > stagingData &<< 3 { throw .insufficientData }
    }

    // MARK: Codes

    /// Reads the stream's first byte and its codes: stored, or a fixed set.
    mutating func readCodes() throws(BytesError) {
        let staging = unsafe workspace.pointer(Layout.staging)
        var bits = bits
        unsafe bits.refill(from: staging)
        let selector = Int(bits.read(bitCount: 8))
        let set = selector &>> 4
        // Unsafe: the lengths' region. Safe: 2 × 321 + 17 entries at its offset.
        let lengths = unsafe workspace.pointer(Layout.lengths, as: UInt8.self)
        if set == 0 {
            sharedSecond = selector & 8 != 0
            offsetSymbols = (selector & 7) &+ 10
            try unsafe Self.readLengths(count: Self.literalSymbols, into: lengths, &bits, staging, workspace)
            if !sharedSecond {
                try unsafe Self.readLengths(count: Self.literalSymbols, into: lengths + Self.literalSymbols, &bits, staging, workspace)
            }
            try unsafe Self.readLengths(count: offsetSymbols, into: lengths + 2 &* Self.literalSymbols, &bits, staging, workspace)
        } else if set <= 5 {
            sharedSecond = false
            var start = 0
            for earlier in 0..<(set &- 1) {
                start &+= 2 &* Self.literalSymbols &+ Self.fixedOffsetCounts[earlier]
            }
            offsetSymbols = Self.fixedOffsetCounts[set &- 1]
            for index in 0..<(2 &* Self.literalSymbols &+ offsetSymbols) {
                unsafe lengths[index] = Self.fixedLengths[start &+ index]
            }
        } else {
            throw .invalidValue
        }
        self.bits = bits
        let entry: (Int) -> UInt32 = { UInt32(truncatingIfNeeded: $0) &<< 8 }
        let withLength: (UInt32, Int) -> UInt32 = { $0 | UInt32(truncatingIfNeeded: $1) }
        // Unsafe: the codes' regions and their primaries. Safe: each sized for its symbols and primary width.
        unsafe Code(workspace.pointer(Layout.first), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
            .build(
                lengths: lengths, primary: workspace.pointer(Layout.firstPrimary, as: UInt32.self),
                primaryBits: Self.literalPrimaryBits, long: 0, entry: entry, withLength: withLength
            )
        if !sharedSecond {
            unsafe Code(workspace.pointer(Layout.second), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
                .build(
                    lengths: lengths + Self.literalSymbols, primary: workspace.pointer(Layout.secondPrimary, as: UInt32.self),
                    primaryBits: Self.literalPrimaryBits, long: 0, entry: entry, withLength: withLength
                )
        }
        unsafe Code(workspace.pointer(Layout.offset), symbolCount: offsetSymbols, maximumLength: Self.maximumCodeLength)
            .build(
                lengths: lengths + 2 &* Self.literalSymbols, primary: workspace.pointer(Layout.offsetPrimary, as: UInt32.self),
                primaryBits: Self.offsetPrimaryBits, long: 0, entry: entry, withLength: withLength
            )
        codesRead = true
    }

    /// Reads `count` code lengths with the meta code.
    ///
    /// Each meta symbol sets the current length (0–30: that plus 1; 31: none), steps it (32 up, 33 down), or repeats
    /// it (34: once if a bit is set; 35: 2–9 times; 36: 10–73 times), then gives it to one more symbol. A length of 0
    /// or less is no code.
    @unsafe
    static func readLengths(
        count: Int, into lengths: UnsafeMutablePointer<UInt8>, _ bits: inout BitRegister<LeastSignificantFirst>,
        _ staging: UnsafeRawPointer, _ workspace: borrowing CodecWorkspace
    ) throws(BytesError) {
        let meta = unsafe workspace.pointer(Layout.meta, as: UInt16.self)
        var length = 0
        var index = 0
        while index < count {
            // 12 bits of code and 6 of a repeat: a refill when fewer than 18 are left.
            if bits.bitCount < 18 { unsafe bits.refill(from: staging) }
            let entry = Int(unsafe meta[Int(bits.peek(bitCount: Self.metaBits))])
            guard entry != 0 else { throw .invalidValue }
            bits.consume(bitCount: entry & 15)
            var repeats = 0
            switch entry &>> 4 {
            case 31: length = -1
            case 32: length &+= 1
            case 33: length &-= 1
            case 34: repeats = Int(bits.read(bitCount: 1))
            case 35: repeats = Int(bits.read(bitCount: 3)) &+ 2
            case 36: repeats = Int(bits.read(bitCount: 6)) &+ 10
            case let value: length = value &+ 1
            }
            if length > Self.maximumCodeLength { throw length > 32 ? .invalidValue : .unsupported }
            let value = UInt8(truncatingIfNeeded: max(length, 0))
            let end = min(count, index &+ repeats &+ 1)
            while index < end {
                unsafe lengths[index] = value
                index &+= 1
            }
        }
    }

    // MARK: Symbols

    /// Decodes symbols until the window has no room for another match, the stream ends, the stated size is reached, or (input not ended) the
    /// staged input runs low.
    mutating func decodeSymbols(inputEnded: Bool) throws(BytesError) {
        let staging = unsafe workspace.pointer(Layout.staging)
        let window = unsafe workspace.pointer(Layout.window)
        // Unsafe: views of the codes' memory. Safe: built by `readCodes` for these counts.
        let first = unsafe Code(workspace.pointer(Layout.first), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
        let firstPrimary = unsafe workspace.pointer(Layout.firstPrimary, as: UInt32.self)
        let second = sharedSecond ? first
            : unsafe Code(workspace.pointer(Layout.second), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
        let secondPrimary = unsafe sharedSecond ? firstPrimary : workspace.pointer(Layout.secondPrimary, as: UInt32.self)
        let offsets = unsafe Code(workspace.pointer(Layout.offset), symbolCount: offsetSymbols, maximumLength: Self.maximumCodeLength)
        let offsetPrimary = unsafe workspace.pointer(Layout.offsetPrimary, as: UInt32.self)
        // The stated size as a window index, and the last cursor a match may start from (its overrun included).
        let limit = decodedSize.map { $0 &- base } ?? Int.max
        let room = Self.windowCapacity &- Self.maximumMatch &- LZCopy.overrun
        // In bits at the input's end; otherwise in bytes, as `decode` measures what's available (a bit count here left it
        // calling again with nothing to do, forever, when the reader stood 1–7 bits past the margin).
        let inputLimit = inputEnded ? stagingData &<< 3 : stagingData &- Self.symbolInput
        var bits = bits
        var cursor = cursor
        var afterMatch = afterMatch
        defer {
            self.bits = bits
            self.cursor = cursor
            self.afterMatch = afterMatch
        }
        while cursor <= room {
            // The input first: at its end, a symbol read partly from the zeros past it (the stream cut short) is an error,
            // even one that reached the stated size.
            if (inputEnded ? bits.bitPosition : bits.bitPosition &>> 3) > inputLimit {
                if inputEnded { throw .insufficientData }
                return
            }
            if cursor >= limit {
                ended = true
                return
            }
            unsafe bits.refill(from: staging)
            let symbol = afterMatch
                ? try unsafe Self.symbol(second, secondPrimary, Self.literalPrimaryBits, &bits)
                : try unsafe Self.symbol(first, firstPrimary, Self.literalPrimaryBits, &bits)
            if symbol < 256 {
                // Unsafe: a window store. Safe: `cursor` is below `room`.
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: symbol), toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
                afterMatch = false
                continue
            }
            let length: Int
            switch symbol {
            case ..<318: length = symbol &- 253
            case 318: length = Int(bits.read(bitCount: 10)) &+ 65
            case 319: length = Int(bits.read(bitCount: 15)) &+ 65
            default:
                // The end code; at the input's end, only if it was all there.
                if inputEnded && bits.bitPosition > stagingData &<< 3 { throw .insufficientData }
                ended = true
                return
            }
            afterMatch = true
            unsafe bits.refill(from: staging)
            let width = try unsafe Self.symbol(offsets, offsetPrimary, Self.offsetPrimaryBits, &bits)
            let offset = width < 2 ? width &+ 1 : (1 &<< (width &- 1)) &+ Int(bits.read(bitCount: width &- 1)) &+ 1
            if likely(offset <= cursor) {
                // Unsafe: moves within the window. Safe: the source starts `offset` back within it; the match and the
                // copy's overrun end before its end (`cursor <= room`).
                unsafe LZCopy.match(window + cursor, offset: offset, count: length)
            } else {
                // Before the window's start: only before the stream's (the window keeps 64 KiB, which every offset
                // reaches within), so zeros there, as the reference's zeroed window gives. Rare: out of line.
                unsafe Self.copyBeforeStart(window, cursor: cursor, offset: offset, count: length)
            }
            cursor &+= length
        }
    }

    /// Reads the codes from less input than they may take (``tablesInput``), all of it staged and more to come: `false`,
    /// the reader where it was, when they read past it or fail (more input may make them valid: the error, if real, is
    /// thrown once the input ends), to try again with more.
    @inline(never)
    mutating func readCodesFromTail() -> Bool {
        let saved = bits
        do throws(BytesError) {
            try readCodes()
            if bits.bitPosition <= stagingData &<< 3 { return true }
        } catch {}
        bits = saved
        codesRead = false
        return false
    }

    /// Decodes the stream's last symbols, with fewer than ``symbolInput`` bytes staged and more to come: one at a time,
    /// each kept only if all its bits were staged; otherwise the reader goes back to its start, to try again with more
    /// (an invalid code there too: more input may change it, and the error, if real, is thrown once the input ends).
    /// Out of line: it runs at most once a call, at the stream's end.
    @inline(never)
    mutating func decodeTail() throws(BytesError) {
        let staging = unsafe workspace.pointer(Layout.staging)
        let window = unsafe workspace.pointer(Layout.window)
        // Unsafe: views of the codes' memory. Safe: built by `readCodes` for these counts.
        let first = unsafe Code(workspace.pointer(Layout.first), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
        let firstPrimary = unsafe workspace.pointer(Layout.firstPrimary, as: UInt32.self)
        let second = sharedSecond ? first
            : unsafe Code(workspace.pointer(Layout.second), symbolCount: Self.literalSymbols, maximumLength: Self.maximumCodeLength)
        let secondPrimary = unsafe sharedSecond ? firstPrimary : workspace.pointer(Layout.secondPrimary, as: UInt32.self)
        let offsets = unsafe Code(workspace.pointer(Layout.offset), symbolCount: offsetSymbols, maximumLength: Self.maximumCodeLength)
        let offsetPrimary = unsafe workspace.pointer(Layout.offsetPrimary, as: UInt32.self)
        let limit = decodedSize.map { $0 &- base } ?? Int.max
        let room = Self.windowCapacity &- Self.maximumMatch &- LZCopy.overrun
        let end = stagingData &<< 3
        while cursor <= room {
            if cursor >= limit {
                ended = true
                return
            }
            let saved = bits
            do throws(BytesError) {
                unsafe bits.refill(from: staging)
                let symbol = afterMatch
                    ? try unsafe Self.symbol(second, secondPrimary, Self.literalPrimaryBits, &bits)
                    : try unsafe Self.symbol(first, firstPrimary, Self.literalPrimaryBits, &bits)
                if symbol >= Self.endSymbol {
                    if bits.bitPosition <= end {
                        ended = true
                        return
                    }
                } else if symbol < 256 {
                    if bits.bitPosition <= end {
                        // Unsafe: a window store. Safe: `cursor` is below `room`.
                        unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: symbol), toByteOffset: cursor, as: UInt8.self)
                        cursor &+= 1
                        afterMatch = false
                        continue
                    }
                } else {
                    let length = symbol < 318 ? symbol &- 253 : Int(bits.read(bitCount: symbol == 318 ? 10 : 15)) &+ 65
                    unsafe bits.refill(from: staging)
                    let width = try unsafe Self.symbol(offsets, offsetPrimary, Self.offsetPrimaryBits, &bits)
                    let offset = width < 2 ? width &+ 1 : (1 &<< (width &- 1)) &+ Int(bits.read(bitCount: width &- 1)) &+ 1
                    if bits.bitPosition <= end {
                        afterMatch = true
                        if offset <= cursor {
                            // Unsafe: moves within the window. Safe: as in `decodeSymbols`.
                            unsafe LZCopy.match(window + cursor, offset: offset, count: length)
                        } else {
                            unsafe Self.copyBeforeStart(window, cursor: cursor, offset: offset, count: length)
                        }
                        cursor &+= length
                        continue
                    }
                }
            } catch {}
            bits = saved
            return
        }
    }

    /// A match reaching before the stream's start: zeros there, the window's bytes after.
    @unsafe @inline(never)
    static func copyBeforeStart(_ window: UnsafeMutableRawPointer, cursor: Int, offset: Int, count: Int) {
        for index in 0..<count {
            let from = cursor &+ index &- offset
            // Unsafe: window loads and stores. Safe: `from` is checked to be in the window; the store is before `room`.
            let byte = from < 0 ? 0 : unsafe window.load(fromByteOffset: from, as: UInt8.self)
            unsafe window.storeBytes(of: byte, toByteOffset: cursor &+ index, as: UInt8.self)
        }
    }

    /// Decodes one symbol of `code`: from the primary lookup, or for longer codes from the code's limits.
    @unsafe @inline(__always)
    static func symbol(
        _ code: Code, _ primary: UnsafePointer<UInt32>, _ primaryBits: Int, _ bits: inout BitRegister<LeastSignificantFirst>
    ) throws(BytesError) -> Int {
        // The next bits with the first at bit 63: the code's most significant bit first.
        let window = bits.bits.bitReversed
        let entry = unsafe primary[Int(truncatingIfNeeded: window &>> UInt64(truncatingIfNeeded: 64 &- primaryBits))]
        if entry & 31 != 0 {
            bits.consume(bitCount: Int(entry & 31))
            return Int(truncatingIfNeeded: entry &>> 8)
        }
        let (found, length, valid) = code.decode(window, from: primaryBits &+ 1, outOfRange: .invalid)
        guard valid else { throw .invalidValue }
        bits.consume(bitCount: length)
        return Int(truncatingIfNeeded: found &>> 8)
    }
}

extension StuffIt13Decoder: @unchecked Sendable {}

extension StuffIt13Decoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream.
    public typealias Failure = BytesError

    /// 1: the decoder stages its input itself (up to 64 KiB), so it never asks to be given more than it was.
    public static var maximumUnitByteCount: Int { 1 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the fork's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The fork's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the fork's compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    @inlinable
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        guard flush == .finish else { return try decompress(input, into: &output) }
        return try finish(input, into: &output)
    }
}

extension StuffIt13Decoder: ResettableByteTransform {}
