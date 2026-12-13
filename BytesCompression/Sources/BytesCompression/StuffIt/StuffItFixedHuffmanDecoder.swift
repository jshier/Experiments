public import Bytes

// StuffIt's method 6 ("Fixed Huffman", classic StuffIt 1.x's): PackBits, then a Huffman code fixed in the program,
// its codes given to the block's byte values in order of frequency. No other decoder reads it (XADMaster 1.10.8 lists
// the method, commented out); the format here was worked out from StuffIt-Go's `v1-fhf-faster.sit` against the same
// forks stored (`v1-nocompression.sit`): every byte of its three forks (two blocks of codes, one stored) decodes.
//
// A fork is a run of blocks, each holding the PackBits stream (Apple's `PackBits`: a byte 0–127 is a header for that
// many plus 1 literal bytes, 129–255 for the next byte repeated 257 minus it times, 128 does nothing) of at most 32,767
// of the fork's bytes. A block starts with its size as a big-endian 32-bit signed integer, the block's whole length
// with these 4 bytes:
//
// - Negative: the block is stored, its PackBits bytes following (minus the size, less 4).
// - Positive: the PackBits stream's length in bytes (32 bits, big-endian), the number of distinct byte values n (16
//   bits, 1–256), the n values most frequent first, then the stream's bytes as codes, most significant bit first: the
//   k-th value's code is the fixed code of rank k. The codes end within the block; whatever follows them up to its size
//   is filler (StuffIt writes leftover buffer contents there) and skipped.
//
// The fixed code, by rank: 0 is `000`; 1 `0010`; 2–5 the 5-bit codes 6–9; 6–17 the 6-bit 20–31; 18–49 the 7-bit 64–95;
// 50–65 the 8-bit 192–207; 66–114 the 9-bit 416–464; 115–116 the 10-bit 930–931; 117–118 the 9-bit 466–467; 119–158
// the 10-bit 936–975; 159–253 the 11-bit 1952–2046; 254–255 the 13-bit 8188–8189. The 13-bit 8190 and 8191 are no
// code (the tree has two leaves unused).

/// StuffIt's method 6 decoder ("Fixed Huffman"), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``.
/// The stream ends at the stated size, with or without `.finish`; with a size of `Int.max` (none stated), at `.finish`
/// between blocks (input padded after the last block fails: 1–3 bytes `.insufficientData`, 4 or more `.invalidValue`;
/// StuffIt states every fork's size). A PackBits run may carry from one block into the next. After a call throws, every
/// call throws ``BytesError/invalidValue`` until a reset.
///
/// **Input kept back.** A call consumes whole codes and whole block headers: bytes holding a header or a code it
/// couldn't finish are left unconsumed, to be passed again with more (at most ``maximumUnitByteCount``: a header with
/// 256 byte values).
///
/// **Errors.** A block size that can't hold its header, a byte-value count of 0 or over 256, a code of a rank past the
/// block's values or no code at all, and codes running past their block throw ``BytesError/invalidValue``.
///
/// Made once and reused: its memory (16 KiB, a 13-bit lookup) is allocated at creation, and decoding allocates nothing.
public struct StuffItFixedHuffmanDecoder: ~Copyable {
    /// The longest code, and the lookup's width: every code decodes with one load.
    static var lookupBits: Int { 13 }
    /// Bytes before a block's byte values: its size, the PackBits length, and the count of values.
    static var blockHeaderSize: Int { 10 }

    enum Layout {
        /// The block's lookup: per 13-bit prefix, the byte its code stands for in bits 0–7 and the code's length in
        /// bits 8–11, 0 for no code.
        static let lookup = 0
        static let size = 2 << StuffItFixedHuffmanDecoder.lookupBits
    }

    /// Where in its block the stream is.
    enum Phase {
        /// At a block's start: its header next.
        case header
        /// In a block's codes.
        case codes
        /// In a block's filler after its codes.
        case filler
        /// In a stored block's PackBits bytes.
        case stored
    }

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: false)
    var decodedSize = 0
    var produced = 0
    var phase = Phase.header
    /// The current block's bytes after those consumed.
    var blockRemaining = 0
    /// The current block's codes still to decode.
    var codesLeft = 0
    /// Bits of the first byte not yet consumed that were read (the caller passes that byte again).
    var bitOffset = 0
    var unpacking = PackBitsState()
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false
    /// A call threw: later ones throw too, until a reset (the lookup may hold a later block's codes).
    var failed = false

    /// Creates a decoder, allocating its memory.
    public init() {}

    /// Starts a new stream (a fork) of `decodedSize` bytes.
    ///
    /// - Parameter decodedSize: The fork's size, as its header states it.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int) {
        precondition(decodedSize >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        produced = 0
        phase = .header
        blockRemaining = 0
        codesLeft = 0
        bitOffset = 0
        unpacking = PackBitsState()
        isFinished = decodedSize == 0
        failed = false
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size.
    /// - Throws: ``BytesError/invalidValue`` for a malformed block (see the type's errors), and for every call after one
    ///   that threw, until a reset.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !failed else { throw .invalidValue }
        do throws(BytesError) {
            return try decompressUnlatched(input, into: &output)
        } catch {
            failed = true
            throw error
        }
    }

    /// ``decompress(_:into:)`` without the failure latch.
    mutating func decompressUnlatched(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if isFinished { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        let lookup = unsafe workspace.pointer(Layout.lookup, as: UInt16.self)
        let wanted = decodedSize &- produced
        var phase = phase
        var blockRemaining = blockRemaining
        var codesLeft = codesLeft
        var bitOffset = bitOffset
        var state = unpacking
        // Leaves the stream's state in the locals even when it throws (the stream is then over: only a reset follows).
        let (consumed, written) = try unsafe LZBuffers.with(input, &output, byteCount: min(wanted, output.freeCapacity)) {
            input, count, output, capacity throws(BytesError) -> ((Int, Int), Int) in
            var position = 0
            var op = 0
            while true {
                if state.runRemaining > 0 {
                    // Unsafe: output stores. Safe: below `capacity`.
                    op = unsafe Self.emitRun(&state, output, op, capacity)
                    if state.runRemaining > 0 { break }
                }
                let available = count &- position
                // Without room, a block's end is still consumed: only its codes, PackBits bytes, and the next header
                // wait.
                switch phase {
                case .header:
                    guard op < capacity, available >= 4 else { return ((position, op), op) }
                    // Unsafe: header loads. Safe: below `count`, checked before each.
                    let size = Int(Int32(bigEndian: unsafe input.loadUnaligned(fromByteOffset: position, as: Int32.self)))
                    if size < 0 {
                        guard size <= -4 else { throw .invalidValue }
                        blockRemaining = -size &- 4
                        position &+= 4
                        phase = .stored
                        continue
                    }
                    let headerSize = Self.blockHeaderSize
                    guard size > headerSize else { throw .invalidValue }
                    guard available >= headerSize else { return ((position, op), op) }
                    let length = Int(UInt32(bigEndian: unsafe input.loadUnaligned(fromByteOffset: position &+ 4, as: UInt32.self)))
                    let valueCount = Int(UInt16(bigEndian: unsafe input.loadUnaligned(fromByteOffset: position &+ 8, as: UInt16.self)))
                    guard (1...256).contains(valueCount), size >= headerSize &+ valueCount else { throw .invalidValue }
                    guard available >= headerSize &+ valueCount else { return ((position, op), op) }
                    // Unsafe: value loads and lookup stores. Safe: `valueCount` bytes are below `count`; the lookup
                    // has 2^13 entries.
                    unsafe Self.buildLookup(input + (position &+ headerSize), valueCount, lookup)
                    blockRemaining = size &- headerSize &- valueCount
                    codesLeft = length
                    bitOffset = 0
                    position &+= headerSize &+ valueCount
                    phase = .codes
                case .codes:
                    if codesLeft == 0 {
                        // The last code's partly read byte is the block's.
                        if bitOffset != 0 {
                            position &+= 1
                            blockRemaining &-= 1
                            bitOffset = 0
                        }
                        phase = .filler
                        continue
                    }
                    guard op < capacity else { return ((position, op), op) }
                    let reach = min(available, blockRemaining)
                    let before = op
                    let left = codesLeft
                    // Unsafe: input loads, lookup loads, output stores. Safe: `reach` bytes are below `count`; the
                    // lookup's indexes are 13 bits; stores below `capacity`.
                    let end = try unsafe Self.decode(
                        input + position, reach, from: bitOffset, blockEnds: reach == blockRemaining, output, &op, capacity, lookup,
                        &state, &codesLeft
                    )
                    position &+= end &>> 3
                    blockRemaining &-= end &>> 3
                    bitOffset = end & 7
                    if codesLeft == left && op == before { return ((position, op), op) }
                case .filler:
                    let skipped = min(available, blockRemaining)
                    position &+= skipped
                    blockRemaining &-= skipped
                    guard blockRemaining == 0 else { return ((position, op), op) }
                    phase = .header
                case .stored:
                    if blockRemaining == 0 {
                        phase = .header
                        continue
                    }
                    let reach = min(available, blockRemaining)
                    guard op < capacity, reach > 0 else { return ((position, op), op) }
                    // Unsafe: input loads and output stores. Safe: `reach` bytes are below `count`; stores below
                    // `capacity`.
                    let used = unsafe Self.unpack(input + position, reach, output, &op, capacity, &state)
                    position &+= used
                    blockRemaining &-= used
                }
            }
            return ((position, op), op)
        }
        produced &+= written
        let status: TransformStatus
        var consumedBytes = consumed
        if produced == decodedSize {
            isFinished = true
            status = .finished
            // The last code's partly read byte is the stream's too.
            if phase == .codes && bitOffset != 0 {
                consumedBytes &+= 1
                bitOffset = 0
            }
        } else {
            status = output.freeCapacity == 0 ? .needsOutput : .needsInput
        }
        self.phase = phase
        self.blockRemaining = blockRemaining
        self.codesLeft = codesLeft
        self.bitOffset = bitOffset
        unpacking = state
        return TransformProgress(consumed: consumedBytes, produced: written, status: status)
    }

    /// The fixed code of `rank` (0–255): its length in bits and its value.
    @inline(__always)
    static func code(rank: Int) -> (length: Int, value: Int) {
        switch rank {
        case 0: (3, 0)
        case 1: (4, 2)
        case 2...5: (5, rank &+ 4)
        case 6...17: (6, rank &+ 14)
        case 18...49: (7, rank &+ 46)
        case 50...65: (8, rank &+ 142)
        case 66...114: (9, rank &+ 350)
        case 115...116: (10, rank &+ 815)
        case 117...118: (9, rank &+ 349)
        case 119...158: (10, rank &+ 817)
        case 159...253: (11, rank &+ 1793)
        default: (13, rank &+ 7934)
        }
    }

    /// Fills the lookup for a block's `valueCount` byte values at `values`, most frequent first.
    @unsafe
    static func buildLookup(_ values: UnsafeRawPointer, _ valueCount: Int, _ lookup: UnsafeMutablePointer<UInt16>) {
        // Unsafe: value loads and lookup stores. Safe: ranks below `valueCount`; each code's prefixes are within the
        // 2^13 entries (the codes are a prefix code whose 13-bit range ends at 8189).
        unsafe lookup.update(repeating: 0, count: 1 << lookupBits)
        for rank in 0..<valueCount {
            let (length, value) = code(rank: rank)
            let shift = lookupBits &- length
            let entry = UInt16(unsafe values.load(fromByteOffset: rank, as: UInt8.self)) | UInt16(truncatingIfNeeded: length) &<< 8
            unsafe (lookup + value &<< shift).update(repeating: entry, count: 1 &<< shift)
        }
    }

    /// Writes as much of a run owed as fits below `capacity`.
    @unsafe @inline(__always)
    static func emitRun(_ state: inout PackBitsState, _ output: UnsafeMutableRawPointer, _ op: Int, _ capacity: Int) -> Int {
        let count = min(state.runRemaining, capacity &- op)
        // Unsafe: output stores. Safe: `count` bytes from `op` end at or below `capacity`.
        unsafe (output + op).initializeMemory(as: UInt8.self, repeating: state.runByte, count: count)
        state.runRemaining &-= count
        return op &+ count
    }

    /// Decodes codes from bit `start` of the `count` bytes at `input` (a block's, `blockEnds` when they're the rest of
    /// it), unpacking them into `output` from `op` until `capacity` or the block's last code.
    ///
    /// - Returns: The bit position after the last whole code.
    /// - Throws: ``BytesError/invalidValue`` for a bit pattern that's no code of the block's, or codes past its end.
    @unsafe @inline(never)
    static func decode(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, blockEnds: Bool, _ output: UnsafeMutableRawPointer, _ op: inout Int,
        _ capacity: Int, _ lookup: UnsafePointer<UInt16>, _ state: inout PackBitsState, _ codesLeft: inout Int
    ) throws(BytesError) -> Int {
        // Unsafe: input loads, lookup loads, output stores. Safe: refills read below `count` (zeros past it); lookup
        // indexes are 13 bits; stores below `capacity` (the loop runs while `out < capacity`, a run fills at most to it).
        let end = count &<< 3
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        var out = op
        var left = codesLeft
        var literal = state.literal
        var repeatCount = state.repeatCount
        while left > 0 && out < capacity {
            if bits.bitCount < lookupBits { unsafe bits.refill(from: input, byteCount: count) }
            let entry = unsafe lookup[Int(truncatingIfNeeded: bits.peek(bitCount: lookupBits))]
            let length = Int(truncatingIfNeeded: entry &>> 8)
            if unlikely(length == 0 || bits.bitPosition &+ length > end) {
                // No code, or one read partly from the zeros past the input: an error once the block's bits are all
                // here (no code: once 13 bits are), else more input.
                if blockEnds || (length == 0 && bits.bitPosition &+ lookupBits <= end) { throw .invalidValue }
                break
            }
            bits.consume(bitCount: length)
            let byte = UInt8(truncatingIfNeeded: entry)
            left &-= 1
            if literal > 0 {
                unsafe output.storeBytes(of: byte, toByteOffset: out, as: UInt8.self)
                out &+= 1
                literal &-= 1
            } else if repeatCount > 0 {
                state.runByte = byte
                state.runRemaining = repeatCount
                repeatCount = 0
                out = unsafe emitRun(&state, output, out, capacity)
                if state.runRemaining > 0 { break }
            } else if byte < 0x80 {
                literal = Int(byte) &+ 1
            } else if byte > 0x80 {
                repeatCount = 257 &- Int(byte)
            }
        }
        state.literal = literal
        state.repeatCount = repeatCount
        codesLeft = left
        op = out
        return bits.bitPosition
    }

    /// Unpacks the `count` PackBits bytes at `input` (a stored block's) into `output` from `op` until `capacity`.
    ///
    /// - Returns: The bytes consumed.
    @unsafe
    static func unpack(
        _ input: UnsafeRawPointer, _ count: Int, _ output: UnsafeMutableRawPointer, _ op: inout Int, _ capacity: Int,
        _ state: inout PackBitsState
    ) -> Int {
        // Unsafe: input loads, output stores. Safe: loads below `count`; stores below `capacity` (copies and runs are
        // cut to the room left).
        var position = 0
        var out = op
        while position < count && out < capacity && state.runRemaining == 0 {
            if state.literal > 0 {
                let length = min(state.literal, count &- position, capacity &- out)
                unsafe (output + out).copyMemory(from: input + position, byteCount: length)
                position &+= length
                out &+= length
                state.literal &-= length
                continue
            }
            let byte = unsafe input.load(fromByteOffset: position, as: UInt8.self)
            position &+= 1
            if state.repeatCount > 0 {
                state.runByte = byte
                state.runRemaining = state.repeatCount
                state.repeatCount = 0
                out = unsafe emitRun(&state, output, out, capacity)
            } else if byte < 0x80 {
                state.literal = Int(byte) &+ 1
            } else if byte > 0x80 {
                state.repeatCount = 257 &- Int(byte)
            }
        }
        op = out
        return position
    }
}

/// Where a PackBits stream is between bytes.
struct PackBitsState {
    /// Literal bytes still to come.
    var literal = 0
    /// A run's length whose byte is next (0: none).
    var repeatCount = 0
    /// A run's bytes owed to the output.
    var runRemaining = 0
    var runByte: UInt8 = 0

    /// Between PackBits operations: nothing owed or awaited.
    var isIdle: Bool { literal == 0 && repeatCount == 0 && runRemaining == 0 }
}

extension StuffItFixedHuffmanDecoder: @unchecked Sendable {}

extension StuffItFixedHuffmanDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream.
    public typealias Failure = BytesError

    /// 266: the most a call keeps back unconsumed, a block's header with 256 byte values.
    public static var maximumUnitByteCount: Int { 266 }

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
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        guard flush == .finish && progress.status != .finished else { return progress }
        // Without a stated size, input ending between blocks ends the stream.
        if decodedSize == .max && phase == .header && progress.consumed == input.byteCount && unpacking.isIdle {
            isFinished = true
            return TransformProgress(consumed: progress.consumed, produced: progress.produced, status: .finished)
        }
        if progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension StuffItFixedHuffmanDecoder: ResettableByteTransform {}
